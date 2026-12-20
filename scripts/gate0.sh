#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_GATE0_RUN_ID="${RUN_ID:-}"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"

if [[ -n "$_GATE0_RUN_ID" ]]; then
  RUN_ID="$_GATE0_RUN_ID"
elif [[ -z "${RUN_ID:-}" ]]; then
  RUN_ID="$(date +%Y%m%d-%H%M%S)"
fi
export RUN_ID
RUNS_DIR="${REPO_ROOT}/docs/runs/${RUN_ID}"
mkdir -p "$RUNS_DIR"

CLUSTER="$(normalize_cluster "${CLUSTER:-es01}")"
export CLUSTER
ES_NAME="$(cluster_es_name "$CLUSTER")"
STACK_NS="${STACK_NAMESPACE:-elastic-stack}"
overall_pass=true
traffic_paused=false

record_step() {
  local step="$1" file="$2" pass="$3" detail="${4:-}"
  jq -n \
    --arg step "$step" \
    --arg pass "$pass" \
    --arg detail "$detail" \
    --arg run_id "$RUN_ID" \
  '{run_id: $run_id, step: $step, pass: ($pass == "true"), detail: $detail}' \
    > "${RUNS_DIR}/${file}"
  if [[ "$pass" != "true" ]]; then
    overall_pass=false
  fi
}

resume_traffic() {
  if [[ "$traffic_paused" == true && -x "$SCRIPT_DIR/traffic.sh" ]]; then
    "$SCRIPT_DIR/traffic.sh" peak || true
  fi
}
trap resume_traffic EXIT

# Flow events (docs/flow/CONTRACT.md): a run of its own, or part of `make up`.
flow_run_open gitops snapshot "Gate 0 for ${CLUSTER}: snapshot and restore drill" \
  "command=make gate0" "plan=$(flow_gitops_plan_gate0 "${CLUSTER}")"
flow_run_guard

wait_for_traffic_pause() {
  [[ -x "$SCRIPT_DIR/traffic.sh" ]] || return 0

  "$SCRIPT_DIR/traffic.sh" pause
  traffic_paused=true

  local app_ns="${APP_NAMESPACE:-search-demo}"
  local app_service="${APP_SERVICE:-search-demo}"
  local mode_url="http://${app_service}.${app_ns}.svc.cluster.local:8080/mode"
  local mode_json i

  log "Waiting for search app traffic mode=pause…"
  for ((i = 1; i <= 24; i++)); do
    if mode_json=$(kctl -n "$app_ns" run "gate0-mode-$$-${i}" \
        --restart=Never --rm -i --quiet \
        --image=curlimages/curl:8.11.1 \
        --command -- curl -sf "$mode_url" 2>/dev/null) &&
      echo "$mode_json" | jq -e '.mode == "pause"' >/dev/null 2>&1; then
      ok "Search app reports traffic mode=pause"
      sleep "${GATE0_INFLIGHT_DRAIN_SECONDS:-10}"
      return 0
    fi
    sleep 5
  done

  die "Search app did not report traffic mode=pause"
}

refresh_and_flush_gate0_targets() {
  local logs_stream="${LOGS_STREAM:-logs-search-demo}"
  local orders_alias="${ORDERS_WRITE_ALIAS:-orders}"
  local response
  log "Refreshing and flushing Gate 0 targets before baseline/snapshot…"
  response=$(es_api POST "/${logs_stream},${orders_alias}/_refresh")
  if ! echo "$response" | jq -e '.error == null and ((._shards.failed // 0) == 0)' >/dev/null 2>&1; then
    die "Gate 0 target refresh failed: $(echo "$response" | jq -c '.')"
  fi
  response=$(es_api POST "/${logs_stream},${orders_alias}/_flush?force=true&wait_if_ongoing=true")
  if ! echo "$response" | jq -e '.error == null and ((._shards.failed // 0) == 0)' >/dev/null 2>&1; then
    die "Gate 0 target flush failed: $(echo "$response" | jq -c '.')"
  fi
  sleep "${GATE0_POST_FLUSH_SECONDS:-2}"
}

wait_for_es "$ES_NAME" "$STACK_NS"

log "Gate 0 (${ES_NAME}, RUN_ID=${RUN_ID}) → ${RUNS_DIR}"

if [[ "$CLUSTER" == "es02" ]]; then
  # Secondary cluster (no search app, no Kibana): register repo, SLM policy, take & verify baseline snapshot
  flow_step_start es02-snapshot-repo "" "command=bash scripts/slm_setup.sh"
  if RUN_ID="$RUN_ID" CLUSTER="es02" bash "$SCRIPT_DIR/slm_setup.sh"; then
    record_step "G0.1-es02" "gate0-es02-repo.status.json" true "es02 minio-s3 repository verified"
    record_step "G0.2-es02" "gate0-es02-slm.status.json" true "es02 SLM policy configured"
    flow_step_end es02-snapshot-repo ok
  else
    record_step "G0.1-es02" "gate0-es02-repo.status.json" false "es02 slm_setup failed"
    record_step "G0.2-es02" "gate0-es02-slm.status.json" false "es02 slm_setup failed"
    flow_step_end es02-snapshot-repo failed "detail=es02 slm_setup failed"
  fi
  flow_step_start es02-snapshot "" "command=bash scripts/snapshot_take.sh"
  if g03_es02=$(CLUSTER="es02" bash "$SCRIPT_DIR/snapshot_take.sh" 2>&1); then
    echo "$g03_es02" > "${RUNS_DIR}/gate0-es02-snapshot.json"
    if g03v_es02=$(CLUSTER="es02" bash "$SCRIPT_DIR/snapshot_verify.sh" 2>&1); then
      echo "$g03v_es02" > "${RUNS_DIR}/gate0-es02-verify.json"
      record_step "G0.3-es02" "gate0-es02-snapshot.status.json" true "es02 snapshot SUCCESS"
      flow_step_end es02-snapshot ok "detail=es02 snapshot SUCCESS"
    else
      record_step "G0.3-es02" "gate0-es02-snapshot.status.json" false "${g03v_es02}"
      flow_step_end es02-snapshot failed "detail=es02 snapshot verification failed"
    fi
  else
    record_step "G0.3-es02" "gate0-es02-snapshot.status.json" false "${g03_es02}"
    flow_step_end es02-snapshot failed "detail=es02 snapshot failed"
  fi
  if [[ "$overall_pass" == true ]]; then
    ok "Gate 0 PASS for es02 (evidence in ${RUNS_DIR})"
    exit 0
  else
    die "Gate 0 FAIL for es02 (evidence in ${RUNS_DIR})"
  fi
fi

# G0.1 + G0.2 — repository + SLM policy
flow_step_start snapshot-repo "" "command=bash scripts/slm_setup.sh"
if RUN_ID="$RUN_ID" bash "$SCRIPT_DIR/slm_setup.sh"; then
  record_step "G0.1" "gate0-g01-repo.status.json" true "minio-s3 repository verified"
  record_step "G0.2" "gate0-g02-slm.status.json" true "SLM policy eck-gitops-critical"
  flow_step_end snapshot-repo ok "detail=minio-s3 repository verified"
else
  slm_err="slm_setup failed"
  record_step "G0.1" "gate0-g01-repo.status.json" false "$slm_err"
  record_step "G0.2" "gate0-g02-slm.status.json" false "$slm_err"
  flow_step_end snapshot-repo failed "detail=${slm_err}"
fi

flow_step_start app-stop "" "command=bash scripts/traffic.sh pause"
wait_for_traffic_pause
refresh_and_flush_gate0_targets
flow_step_end app-stop ok "detail=traffic paused, indices refreshed and flushed"

# G0.4 — baseline doc counts (before snapshot so restore can match snapshot contents)
flow_step_start baseline ""
cluster_uuid=$(es_api GET "/" | jq -r '.cluster_uuid // empty')
logs_stream="${LOGS_STREAM:-logs-search-demo}"
orders_alias="${ORDERS_WRITE_ALIAS:-orders}"
doc_logs=$(es_api GET "/${logs_stream}/_count" | jq -r '.count // 0')
doc_orders=$(es_api GET "/${orders_alias}/_count" | jq -r '.count // 0')
indices_raw=$(es_api GET "/_cat/indices/orders-*,.ds-${logs_stream}-*?format=json" | jq '[.[] | select(.index | startswith("restored-") | not)]')
baseline=$(jq -n \
  --arg uuid "$cluster_uuid" \
  --argjson indices "$indices_raw" \
  --arg logs "$doc_logs" \
  --arg orders "$doc_orders" \
  --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{timestamp: $ts, cluster_uuid: $uuid, doc_counts: {logs: ($logs | tonumber), orders: ($orders | tonumber)}, indices: $indices}')
echo "$baseline" > "${RUNS_DIR}/gate0-g04-baseline.json"
record_step "G0.4" "gate0-g04-baseline.status.json" true "baseline captured"
flow_step_end baseline ok "detail=logs ${doc_logs}, orders ${doc_orders} documents"

# G0.3 — snapshot (immediately after baseline while traffic stays paused)
flow_step_start snapshot "" "command=bash scripts/snapshot_take.sh"
if g03=$(bash "$SCRIPT_DIR/snapshot_take.sh" 2>&1); then
  echo "$g03" > "${RUNS_DIR}/gate0-g03-snapshot.json"
  if g03v=$(bash "$SCRIPT_DIR/snapshot_verify.sh" 2>&1); then
    echo "$g03v" > "${RUNS_DIR}/gate0-g03-verify.json"
    record_step "G0.3" "gate0-g03-snapshot.status.json" true "snapshot SUCCESS"
    flow_step_end snapshot ok "detail=snapshot SUCCESS"
  else
    record_step "G0.3" "gate0-g03-snapshot.status.json" false "${g03v}"
    flow_step_end snapshot failed "detail=snapshot verification failed"
  fi
else
  record_step "G0.3" "gate0-g03-snapshot.status.json" false "${g03}"
  flow_step_end snapshot failed "detail=snapshot failed"
fi

# G0.5 + G0.6 — restore drill (includes cleanup)
flow_step_start restore "" "command=bash scripts/restore_drill.sh"
if g05=$(RUN_ID="$RUN_ID" GATE0_BASELINE_FILE="${RUNS_DIR}/gate0-g04-baseline.json" \
  SKIP_RESTORE_CLEANUP=0 bash "$SCRIPT_DIR/restore_drill.sh" 2>&1); then
  echo "$g05" > "${RUNS_DIR}/gate0-g05-restore.json"
  record_step "G0.5" "gate0-g05-restore.status.json" true "restore doc counts match"
  record_step "G0.6" "gate0-g06-cleanup.status.json" true "restore-test indices removed"
  flow_step_end restore ok "detail=restored document counts match the baseline"
else
  record_step "G0.5" "gate0-g05-restore.status.json" false "${g05}"
  record_step "G0.6" "gate0-g06-cleanup.status.json" false "restore drill failed before cleanup"
  flow_step_end restore failed "detail=restore drill failed"
fi

if [[ "$overall_pass" == true ]] && kctl -n "$STACK_NS" get elasticsearch es02 >/dev/null 2>&1; then
  log "Configuring Gate 0 snapshot repository & baseline snapshot for secondary cluster es02…"
  if ! RUN_ID="$RUN_ID" CLUSTER="es02" bash "$SCRIPT_DIR/gate0.sh"; then
    overall_pass=false
  fi
fi

jq -n \
  --arg run_id "$RUN_ID" \
  --arg result "$( [[ "$overall_pass" == true ]] && echo PASS || echo FAIL )" \
  --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{run_id: $run_id, timestamp: $ts, result: $result}' \
  > "${RUNS_DIR}/gate0-summary.json"

flow_step_start app-start "" "command=bash scripts/traffic.sh peak"
if [[ "$overall_pass" == true ]]; then
  resume_traffic
  traffic_paused=false
  flow_step_end app-start ok
  ok "Gate 0 PASS (evidence in ${RUNS_DIR})"
else
  resume_traffic
  traffic_paused=false
  flow_step_end app-start ok
  die "Gate 0 FAIL (evidence in ${RUNS_DIR})"
fi

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
