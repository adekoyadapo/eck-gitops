#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

export RUN_ID="${RUN_ID:-$(date +%Y%m%d-%H%M%S)}"
RUNS_DIR="${REPO_ROOT}/docs/runs/${RUN_ID}"
mkdir -p "$RUNS_DIR"

ES_NAME="${ES_NAME:-es01}"
STACK_NS="${STACK_NAMESPACE:-elastic-stack}"
overall_pass=true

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

wait_for_es "$ES_NAME" "$STACK_NS"

log "Gate 0 (RUN_ID=${RUN_ID}) → ${RUNS_DIR}"

# G0.1 + G0.2 — repository + SLM policy
if RUN_ID="$RUN_ID" bash "$SCRIPT_DIR/slm_setup.sh"; then
  record_step "G0.1" "gate0-g01-repo.status.json" true "minio-s3 repository verified"
  record_step "G0.2" "gate0-g02-slm.status.json" true "SLM policy eck-gitops-critical"
else
  slm_err="slm_setup failed"
  record_step "G0.1" "gate0-g01-repo.status.json" false "$slm_err"
  record_step "G0.2" "gate0-g02-slm.status.json" false "$slm_err"
fi

if [ -x "$SCRIPT_DIR/traffic.sh" ]; then
  "$SCRIPT_DIR/traffic.sh" pause
  sleep "${GATE0_QUIESCE_SECONDS:-30}"
fi

# G0.4 — baseline doc counts (before snapshot so restore can match snapshot contents)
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

# G0.3 — snapshot (immediately after baseline while traffic stays paused)
if g03=$(bash "$SCRIPT_DIR/snapshot_take.sh" 2>&1); then
  echo "$g03" > "${RUNS_DIR}/gate0-g03-snapshot.json"
  if g03v=$(bash "$SCRIPT_DIR/snapshot_verify.sh" 2>&1); then
    echo "$g03v" > "${RUNS_DIR}/gate0-g03-verify.json"
    record_step "G0.3" "gate0-g03-snapshot.status.json" true "snapshot SUCCESS"
  else
    record_step "G0.3" "gate0-g03-snapshot.status.json" false "${g03v}"
  fi
else
  record_step "G0.3" "gate0-g03-snapshot.status.json" false "${g03}"
fi

# G0.5 + G0.6 — restore drill (includes cleanup)
if g05=$(RUN_ID="$RUN_ID" GATE0_BASELINE_FILE="${RUNS_DIR}/gate0-g04-baseline.json" \
  bash "$SCRIPT_DIR/restore_drill.sh" 2>&1); then
  echo "$g05" > "${RUNS_DIR}/gate0-g05-restore.json"
  record_step "G0.5" "gate0-g05-restore.status.json" true "restore doc counts match"
  record_step "G0.6" "gate0-g06-cleanup.status.json" true "restore-test indices removed"
else
  record_step "G0.5" "gate0-g05-restore.status.json" false "${g05}"
  record_step "G0.6" "gate0-g06-cleanup.status.json" false "restore drill failed before cleanup"
fi

jq -n \
  --arg run_id "$RUN_ID" \
  --arg result "$( [[ "$overall_pass" == true ]] && echo PASS || echo FAIL )" \
  --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{run_id: $run_id, timestamp: $ts, result: $result}' \
  > "${RUNS_DIR}/gate0-summary.json"

if [[ "$overall_pass" == true ]]; then
  if [ -x "$SCRIPT_DIR/traffic.sh" ]; then
    "$SCRIPT_DIR/traffic.sh" peak
  fi
  ok "Gate 0 PASS (evidence in ${RUNS_DIR})"
else
  if [ -x "$SCRIPT_DIR/traffic.sh" ]; then
    "$SCRIPT_DIR/traffic.sh" peak
  fi
  die "Gate 0 FAIL (evidence in ${RUNS_DIR})"
fi