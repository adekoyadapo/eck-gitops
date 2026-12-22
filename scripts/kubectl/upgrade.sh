#!/usr/bin/env bash
# Upgrade Elasticsearch es01 and Kibana kb01 with `kubectl apply` of the stack
# manifests, with the new version in spec.version.
#
#   upgrade.sh run patch|upgrade    the whole sequence (make kubectl-patch, make kubectl-upgrade)
#   upgrade.sh step <name>          one step of it, by hand:
#
#     resolve     make kubectl-upgrade-plan       pick and validate the target, write the plan
#     images      make kubectl-upgrade-images     confirm the target images exist
#     preflight   make kubectl-upgrade-preflight  health, versions, deprecations
#     snapshot    make kubectl-upgrade-snapshot   document counts, then the pre-upgrade snapshot
#     apply       make kubectl-upgrade-apply      kubectl apply the manifests with the new version
#     verify      make kubectl-upgrade-verify     versions, health, document counts, smoke test
#     app-report  make kubectl-app-report         app error rate since the preflight
#     history     make kubectl-history            the applied manifests and the node table
#
# Between them: make kubectl-app-stop or kubectl-traffic-<mode>, make kubectl-stack-wait-es,
# make kubectl-stack-wait-kb, make kubectl-app-start. The sequence is the same whether
# `run` drives it or an engineer does; the steps share generated/kubectl/upgrade.env.
#
# Settings:
#   TARGET_VERSION        version to go to (default: the catalog's next step)
#   UPGRADE_MODE          patch | upgrade, for `step resolve` (default upgrade)
#   APP_DURING_UPGRADE    offpeak (default) | peak | pause | keep | stop
#   GATED=1               stop before each step and wait (GATED_YES=1 answers)
#   APP_MAX_FAIL_PCT      app error rate reported as too high (default 1)
# shellcheck disable=SC2034  # RUNNER_* and PLAN_* are read by runner.sh and plans.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"
# shellcheck source=scripts/kubectl/runner.sh disable=SC1091
source "${SCRIPT_DIR}/runner.sh"
# shellcheck source=scripts/kubectl/plans.sh disable=SC1091
source "${SCRIPT_DIR}/plans.sh"

ES_NODE_COUNT=$((ES_MASTER_COUNT + ES_DATA_COUNT))
ES_IMAGE_REPO="docker.elastic.co/elasticsearch/elasticsearch"
KB_IMAGE_REPO="docker.elastic.co/kibana/kibana"
SMOKE_INDEX="kubectl-upgrade-smoke"

state() { kc_state_get "${KUBECTL_UPGRADE_STATE}" "$1"; }
state_set() { kc_state_set "${KUBECTL_UPGRADE_STATE}" "$1" "$2"; }

# Load the plan written by `step resolve`.
load_plan() {
  FROM_VERSION="$(state FROM_VERSION)"
  TO_VERSION="$(state TO_VERSION)"
  UPGRADE_TYPE="$(state UPGRADE_TYPE)"
  [[ -n "${FROM_VERSION}" && -n "${TO_VERSION}" ]] ||
    die "No upgrade plan found in generated/kubectl/upgrade.env — run: make kubectl-upgrade-plan"
}

# current_version: the one version every joined node runs; fails when there is
# none or more than one.
current_version() {
  local versions count
  versions="$(kc_es_versions)"
  [[ -n "${versions}" ]] || die "Elasticsearch is not reachable at ${ES_URL} — see: make kubectl-status"
  count="$(printf '%s\n' "${versions}" | grep -c .)"
  if [[ "${count}" -ne 1 ]]; then
    die "The nodes run more than one version ($(printf '%s' "${versions}" | tr '\n' ' ')): an upgrade is under way or was interrupted — see: make kubectl-upgrade-status"
  fi
  printf '%s' "${versions}"
}

# pick_target <current> <mode>: the requested or default target version.
pick_target() {
  local current="$1" mode="$2" requested="${TARGET_VERSION:-}"
  if [[ "${mode}" == "patch" && -z "${requested}" ]]; then
    requested="${PATCH_VERSION:-}"
  fi
  if [[ -n "${requested}" ]]; then
    printf '%s' "${requested}"
    return 0
  fi
  catalog_default_target "${current}" "${mode}"
}

# ── Steps ────────────────────────────────────────────────────────────────────

step_resolve() {
  local mode="${UPGRADE_MODE:-upgrade}" current target type spec_version err
  case "${mode}" in
    patch | upgrade) ;;
    *) die "UPGRADE_MODE must be patch or upgrade, not '${mode}'" ;;
  esac
  kc_require_cluster
  current="$(current_version)"
  spec_version="$(kc_live_es_version)"
  if [[ -n "${spec_version}" && "${spec_version}" != "${current}" ]]; then
    kc_die_detail "The Elasticsearch resource asks for ${spec_version} but the nodes run ${current}: an earlier change has not finished. See make kubectl-upgrade-status; make kubectl-rollback returns to the last good revision"
  fi

  err="$(mktemp -t kubectl-upgrade-err.XXXXXX)"
  if ! target="$(pick_target "${current}" "${mode}" 2>"${err}")"; then
    cat "${err}" >&2
    type="$(tr '\n' ' ' <"${err}")"
    rm -f "${err}"
    kc_die_detail "No ${mode} target from ${current}: ${type}"
  fi
  if [[ "${target}" == "${current}" && "${UPGRADE_ALLOW_SAME_VERSION:-0}" == "1" ]]; then
    type="same"
  elif ! type="$(catalog_validate "${current}" "${target}" "${mode}" 2>"${err}")"; then
    cat "${err}" >&2
    type="$(tr '\n' ' ' <"${err}")"
    rm -f "${err}"
    # The catalog names the GitOps target; on this path the restore is kubectl-rollback-restore.
    if [[ "$(kc_version_cmp "${current}" "${target}")" == "1" ]]; then
      type="${type}On the kubectl path the way back to an older version is: make kubectl-rollback-restore"
    fi
    kc_die_detail "Upgrade path ${current} → ${target} refused by config/versions.yaml: ${type}"
  fi
  rm -f "${err}"

  kc_gen_dirs
  rm -f "${KUBECTL_UPGRADE_STATE}"
  state_set RUN_ID "${RUN_ID:-manual}"
  state_set MODE "${mode}"
  state_set FROM_VERSION "${current}"
  state_set TO_VERSION "${target}"
  state_set UPGRADE_TYPE "${type}"
  state_set REVISION_FROM "$(kc_stack_revision)"
  state_set STARTED_AT "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  state_set STATUS planned
  if [[ -n "${UPGRADE_ES_IMAGE:-}" ]]; then
    state_set ES_IMAGE "${UPGRADE_ES_IMAGE}"
  fi
  if [[ -n "${UPGRADE_KB_IMAGE:-}" ]]; then
    state_set KB_IMAGE "${UPGRADE_KB_IMAGE}"
  fi

  log "Nodes now:"
  kc_es_nodes_table
  kc_step_detail "Plan: Elasticsearch and Kibana ${current} → ${target} (${type}), allowed by config/versions.yaml; the applied manifests are at revision $(kc_stack_revision)"
}

step_images() {
  local es_image kb_image image missing=""
  load_plan
  es_image="$(state ES_IMAGE)"
  kb_image="$(state KB_IMAGE)"
  es_image="${es_image:-${ES_IMAGE_REPO}:${TO_VERSION}}"
  kb_image="${kb_image:-${KB_IMAGE_REPO}:${TO_VERSION}}"
  for image in "${es_image}" "${kb_image}"; do
    log "Asking the registry for ${image}…"
    if docker manifest inspect "${image}" >/dev/null 2>&1; then
      ok "${image} — found"
    else
      warn "${image} — not found"
      missing="${missing}${missing:+, }${image}"
    fi
  done
  if [[ -n "${missing}" ]]; then
    kc_die_detail "Image not found in the registry: ${missing}"
  fi
  kc_step_detail "Both images exist: ${es_image#docker.elastic.co/}, ${kb_image#docker.elastic.co/}"
}

step_preflight() {
  local failures=0 status cr health nodes_on_from node_count kb_status repo_nodes dep critical warning
  local replicas mode assistant disk_low disk_used
  load_plan
  kc_require_cluster
  pass() { ok "$*"; }
  fail() {
    echo -e "${RED}[$(date +%H:%M:%S)] ✗${RESET} $*" >&2
    failures=$((failures + 1))
  }

  # What the cluster holds must be what was applied last: a spec that asks
  # for another version means a change is still under way or was left behind.
  status="$(kc_live_es_version)"
  if [[ "${status}" == "${FROM_VERSION}" && "$(kc_live_kb_version)" == "${FROM_VERSION}" ]]; then
    pass "the Elasticsearch and Kibana resources ask for ${FROM_VERSION} (applied manifests: revision $(kc_stack_revision))"
  else
    fail "the resources ask for Elasticsearch '${status:-not found}' and Kibana '$(kc_live_kb_version)', expected ${FROM_VERSION} for both"
  fi

  cr="$(kctl -n "${STACK_NS}" get elasticsearch "${ES_NAME}" -o json 2>/dev/null |
    jq -r '"\(.status.phase) \(.status.health) \(.status.version)"' 2>/dev/null || true)"
  if [[ "${cr}" == "Ready green ${FROM_VERSION}" ]]; then
    pass "operator reports ${ES_NAME}: phase Ready, health green, version ${FROM_VERSION}"
  else
    fail "operator reports ${ES_NAME}: '${cr:-not found}', expected 'Ready green ${FROM_VERSION}'"
  fi

  health="$(es GET "/_cluster/health" 2>/dev/null |
    jq -r '"\(.status) \(.number_of_nodes) \(.relocating_shards) \(.initializing_shards) \(.unassigned_shards)"' 2>/dev/null || true)"
  if [[ "${health}" == "green ${ES_NODE_COUNT} 0 0 0" ]]; then
    pass "cluster health green: ${ES_NODE_COUNT} nodes, no shard relocating, initializing or unassigned"
  else
    fail "cluster health is '${health:-unknown}' (status, nodes, relocating, initializing, unassigned), expected 'green ${ES_NODE_COUNT} 0 0 0'"
  fi

  node_count="$(kc_es_nodes | grep -c . || true)"
  nodes_on_from="$(kc_es_nodes | awk -v v="${FROM_VERSION}" '$2 == v' | grep -c . || true)"
  if [[ "${nodes_on_from}" == "${ES_NODE_COUNT}" && "${node_count}" == "${ES_NODE_COUNT}" ]]; then
    pass "all ${ES_NODE_COUNT} nodes run ${FROM_VERSION}"
  else
    fail "${nodes_on_from} of ${node_count} nodes run ${FROM_VERSION}, expected ${ES_NODE_COUNT}"
  fi

  kb_status="$(kb GET "/api/status" 2>/dev/null | jq -r '"\(.status.overall.level) \(.version.number)"' 2>/dev/null || true)"
  if [[ "${kb_status}" == "available ${FROM_VERSION}" ]]; then
    pass "Kibana is available on ${FROM_VERSION}"
  else
    fail "Kibana status is '${kb_status:-unreachable}', expected 'available ${FROM_VERSION}'"
  fi

  repo_nodes="$(es POST "/_snapshot/${SNAPSHOT_REPO}/_verify" 2>/dev/null | jq -r '.nodes // {} | length' 2>/dev/null || echo 0)"
  if [[ "${repo_nodes}" == "${ES_NODE_COUNT}" ]]; then
    pass "snapshot repository ${SNAPSHOT_REPO} verified by all ${ES_NODE_COUNT} nodes"
  else
    fail "snapshot repository ${SNAPSHOT_REPO} verified by ${repo_nodes} of ${ES_NODE_COUNT} nodes — run: make kubectl-snapshot-setup"
  fi

  # Disk. Above the low watermark Elasticsearch assigns no replica to a node,
  # so a restarted node gets its shards back late or not at all and the roll
  # waits on a yellow cluster. On k3d every node shares the Docker disk, and
  # each upgrade pulls one more Elasticsearch and Kibana image onto it.
  disk_low="$(es GET "/_cluster/settings?include_defaults=true&flat_settings=true" 2>/dev/null |
    jq -r '[.transient, .persistent, .defaults] | map(.["cluster.routing.allocation.disk.watermark.low"] // empty) | first // ""' 2>/dev/null || true)"
  case "${disk_low}" in
    *%) disk_low="${disk_low%\%}" && disk_low="${disk_low%.*}" ;;
    *) disk_low=85 ;;
  esac
  disk_used="$(es GET "/_cat/allocation?format=json&h=node,disk.percent" 2>/dev/null |
    jq -r '[.[] | (.["disk.percent"] // "0" | tonumber? // 0)] | max // 0' 2>/dev/null || echo 0)"
  if [[ "${disk_used}" -ge "${disk_low}" ]]; then
    fail "data node disk is ${disk_used}% full, at or above the low watermark (${disk_low}%): replicas would stay unassigned after a restart — free space first: make kubectl-prune-images"
  elif [[ "${disk_used}" -ge $((disk_low - 5)) ]]; then
    warn "data node disk is ${disk_used}% full, close to the low watermark (${disk_low}%); the new images need room — consider: make kubectl-prune-images"
  else
    pass "data node disk ${disk_used}% full (low watermark ${disk_low}%)"
  fi

  # The deprecation API lists what blocks the NEXT major. It stops a major
  # upgrade; inside a major it is information.
  dep="$(es GET "/_migration/deprecations" 2>/dev/null || echo '{}')"
  printf '%s\n' "${dep}" >"$(kc_run_dir)/deprecations.json"
  critical="$(printf '%s' "${dep}" | jq '[.. | objects | select(.level? == "critical")] | length' 2>/dev/null || echo 0)"
  warning="$(printf '%s' "${dep}" | jq '[.. | objects | select(.level? == "warning")] | length' 2>/dev/null || echo 0)"
  if [[ "${critical}" -gt 0 && "${UPGRADE_TYPE}" == "major" ]]; then
    printf '%s' "${dep}" | jq -r '.. | objects | select(.level? == "critical") | "    critical: \(.message)"' >&2
    fail "${critical} critical deprecation(s) block the major upgrade to ${TO_VERSION}"
  elif [[ "${critical}" -gt 0 ]]; then
    warn "${critical} critical deprecation(s) for the next major; not blocking a ${UPGRADE_TYPE} upgrade"
  else
    pass "deprecation API: no critical issue (${warning} warning(s))"
  fi

  assistant=""
  if [[ "${UPGRADE_TYPE}" == "major" ]]; then
    assistant="$(kb GET "/api/upgrade_assistant/status" 2>/dev/null |
      jq -r 'if has("readyForUpgrade") then "Kibana Upgrade Assistant: readyForUpgrade=\(.readyForUpgrade) — \(.details // "")" else empty end' 2>/dev/null || true)"
    if [[ -n "${assistant}" ]]; then
      log "${assistant}"
    fi
  fi

  replicas="$(kc_app_replicas)"
  mode="$(kc_app_mode)"
  if [[ "${replicas:-0}" != "0" ]]; then
    log "search-demo: ${replicas} replica(s), traffic ${mode:-unknown}"
    bash "${SCRIPT_DIR}/app.sh" stats pre
  else
    rm -f "$(kc_run_dir)/app-stats-pre.json"
    log "search-demo is stopped (0 replicas)"
  fi

  if [[ "${failures}" -gt 0 ]]; then
    kc_die_detail "Preflight failed: ${failures} check(s) did not pass — nothing was changed"
  fi
  state_set STATUS preflight-passed
  kc_step_detail "Preflight passed: ${ES_NAME} green with ${ES_NODE_COUNT} nodes on ${FROM_VERSION}, Kibana available, snapshot repository verified, ${critical} critical and ${warning} warning deprecation(s)"
}

step_snapshot() {
  local name counts file keep replicas mode baseline_mode="at-least"
  load_plan
  kc_require_cluster
  name="${SNAPSHOT_NAME:-pre-upgrade-${FROM_VERSION}-to-${TO_VERSION}-$(date -u +%Y%m%dt%H%M%Sz)}"

  # The counts are the baseline the upgrade is verified against, and what a
  # restore of this snapshot must bring back.
  counts="$(kc_user_doc_counts)"
  [[ -n "${counts}" && "${counts}" != "[]" ]] || kc_die_detail "No workload indices found — run: make kubectl-seed"
  file="$(kc_run_dir)/docs-before.json"
  printf '%s\n' "${counts}" >"${file}"
  mkdir -p "${KUBECTL_GEN_DIR}/snapshots"
  keep="${KUBECTL_GEN_DIR}/snapshots/${name}.docs.json"
  cp "${file}" "${keep}"

  # With the app stopped nothing writes, so a restore or upgrade verify must match exactly.
  replicas="$(kc_app_replicas)"
  mode="$(kc_app_mode)"
  if [[ "${replicas:-0}" == "0" ]]; then
    baseline_mode="exact"
  fi
  log "Documents before the upgrade: $(kc_doc_totals "${counts}") (app: ${replicas:-0} replica(s), traffic ${mode:-none})"

  SNAPSHOT_NAME="${name}" bash "${SCRIPT_DIR}/snapshot.sh" take

  state_set SNAPSHOT "${name}"
  state_set DOCS_BASELINE "${keep}"
  state_set DOCS_BASELINE_MODE "${baseline_mode}"
  state_set STATUS snapshot-taken
  kc_step_detail "Snapshot ${name} SUCCESS on ${FROM_VERSION}; documents before the upgrade: $(kc_doc_totals "${counts}")"
}

step_apply() {
  local rev_before rev_after es_image kb_image
  load_plan
  kc_require_cluster
  rev_before="$(kc_stack_revision)"
  es_image="$(state ES_IMAGE)"
  kb_image="$(state KB_IMAGE)"
  kc_es_nodes_table >"$(kc_run_dir)/nodes-before.txt" 2>/dev/null || true

  # Elasticsearch first, Kibana after it (step_apply_kibana). The operator
  # only holds Kibana back across minor versions: within a minor it would start
  # Kibana ${TO_VERSION} at once, Kibana would migrate its saved objects, and
  # the old Kibana could no longer start if this upgrade had to be rolled back.
  KUBECTL_ES_VERSION="${TO_VERSION}" KUBECTL_KB_VERSION="${FROM_VERSION}" \
    KUBECTL_ES_IMAGE="${es_image}" \
    KUBECTL_STACK_DESCRIPTION="$(state MODE) ${FROM_VERSION} → ${TO_VERSION}: Elasticsearch" \
    KUBECTL_STEP_DETAIL_FILE="" bash "${SCRIPT_DIR}/stack.sh" apply

  rev_after="$(kc_stack_revision)"
  state_set REVISION_FROM "${rev_before}"
  state_set REVISION_TO "${rev_after}"
  state_set STATUS applied
  kc_step_detail "kubectl apply returned: revision ${rev_before} → ${rev_after}, Elasticsearch spec.version ${FROM_VERSION} → ${TO_VERSION}${es_image:+, image ${es_image}}; Kibana stays on ${FROM_VERSION} for now; the operator now rolls the nodes"
}

step_apply_kibana() {
  local rev_before rev_after es_image kb_image nodes behind
  load_plan
  kc_require_cluster
  es_image="$(state ES_IMAGE)"
  kb_image="$(state KB_IMAGE)"

  [[ "$(kc_live_es_version)" == "${TO_VERSION}" ]] ||
    kc_die_detail "The Elasticsearch resource asks for $(kc_live_es_version), not ${TO_VERSION}: apply Elasticsearch first (make kubectl-upgrade-apply)"
  nodes="$(kc_es_nodes)"
  behind="$(printf '%s\n' "${nodes}" | awk -v v="${TO_VERSION}" 'NF && $2 != v {printf "%s%s %s", sep, $1, $2; sep = ", "}')"
  [[ -n "${nodes}" && -z "${behind}" ]] ||
    kc_die_detail "Kibana ${TO_VERSION} is applied only once every Elasticsearch node runs ${TO_VERSION}; not there yet: ${behind:-no node answers} (make kubectl-stack-wait-es)"

  rev_before="$(kc_stack_revision)"
  # KUBECTL_STACK_ROLLBACK_POINT=0: the revision in between (new Elasticsearch,
  # old Kibana) is half an upgrade, not a state to return to.
  KUBECTL_ES_VERSION="${TO_VERSION}" KUBECTL_KB_VERSION="${TO_VERSION}" \
    KUBECTL_ES_IMAGE="${es_image}" KUBECTL_KB_IMAGE="${kb_image}" \
    KUBECTL_STACK_ROLLBACK_POINT=0 \
    KUBECTL_STACK_DESCRIPTION="$(state MODE) ${FROM_VERSION} → ${TO_VERSION}: Kibana" \
    KUBECTL_STEP_DETAIL_FILE="" bash "${SCRIPT_DIR}/stack.sh" apply

  rev_after="$(kc_stack_revision)"
  state_set REVISION_TO "${rev_after}"
  state_set STATUS kibana-applied
  kc_step_detail "kubectl apply returned: revision ${rev_before} → ${rev_after}, Kibana spec.version ${FROM_VERSION} → ${TO_VERSION}${kb_image:+, image ${kb_image}}; the Elasticsearch manifest is unchanged; the operator now replaces the Kibana pod"
}

step_verify() {
  local failures=0 nodes on_target health kb_status baseline counts after mode compare_ok=1
  local doc hits orders_hits logs_hits
  load_plan
  kc_require_cluster
  pass() { ok "$*"; }
  fail() {
    echo -e "${RED}[$(date +%H:%M:%S)] ✗${RESET} $*" >&2
    failures=$((failures + 1))
  }

  nodes="$(kc_es_nodes)"
  kc_es_nodes_table | tee "$(kc_run_dir)/nodes-after.txt"
  on_target="$(printf '%s\n' "${nodes}" | awk -v v="${TO_VERSION}" '$2 == v' | grep -c . || true)"
  if [[ "${on_target}" == "${ES_NODE_COUNT}" && "$(printf '%s\n' "${nodes}" | grep -c .)" == "${ES_NODE_COUNT}" ]]; then
    pass "all ${ES_NODE_COUNT} nodes run ${TO_VERSION}"
  else
    fail "${on_target} of $(printf '%s\n' "${nodes}" | grep -c .) nodes run ${TO_VERSION}, expected ${ES_NODE_COUNT}"
  fi

  health="$(es GET "/_cluster/health?wait_for_status=green&timeout=60s" 2>/dev/null | jq -r '"\(.status) \(.number_of_nodes)"' 2>/dev/null || true)"
  if [[ "${health}" == "green ${ES_NODE_COUNT}" ]]; then
    pass "cluster health green with ${ES_NODE_COUNT} nodes"
  else
    fail "cluster health is '${health:-unknown}', expected 'green ${ES_NODE_COUNT}'"
  fi

  kb_status="$(kb GET "/api/status" 2>/dev/null | jq -r '"\(.status.overall.level) \(.version.number)"' 2>/dev/null || true)"
  if [[ "${kb_status}" == "available ${TO_VERSION}" ]]; then
    pass "Kibana is available on ${TO_VERSION}"
  else
    fail "Kibana status is '${kb_status:-unreachable}', expected 'available ${TO_VERSION}'"
  fi

  # Document counts against the counts recorded before the snapshot.
  baseline="$(state DOCS_BASELINE)"
  counts="$(kc_user_doc_counts)"
  after="$(kc_run_dir)/docs-after.json"
  printf '%s\n' "${counts}" >"${after}"
  if [[ -n "${baseline}" && -s "${baseline}" ]]; then
    mode="at-least"
    if [[ "$(state DOCS_BASELINE_MODE)" == "exact" && "$(kc_app_replicas)" == "0" ]]; then
      mode="exact"
    fi
    kc_compare_doc_counts "${baseline}" "${after}" "${mode}" | sed 's/^/    /' || compare_ok=0
    if [[ "${compare_ok}" -eq 1 ]] && ! grep -q -E '^(MISSING|LOST|DIFF) ' "${after}.compare"; then
      pass "document counts (${mode}): before $(kc_doc_totals "$(cat "${baseline}")"); after $(kc_doc_totals "${counts}")"
    else
      fail "document counts (${mode}): before $(kc_doc_totals "$(cat "${baseline}")"); after $(kc_doc_totals "${counts}")"
    fi
  else
    warn "No pre-upgrade document counts recorded (make kubectl-upgrade-snapshot was not run) — counts now: $(kc_doc_totals "${counts}")"
  fi

  # Smoke test: index a document, find it by search, clean up; then search the workload data.
  es DELETE "/${SMOKE_INDEX}" >/dev/null 2>&1 || true
  doc="$(jq -nc --arg run "${RUN_ID:-manual}" --arg v "${TO_VERSION}" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{run: $run, version: $v, "@timestamp": $ts, note: "kubectl upgrade smoke test"}')"
  if es PUT "/${SMOKE_INDEX}/_doc/1?refresh=true" "${doc}" 2>/dev/null | jq -e '.result == "created"' >/dev/null 2>&1; then
    hits="$(es GET "/${SMOKE_INDEX}/_search?q=version:%22${TO_VERSION}%22" 2>/dev/null | jq -r '.hits.total.value // 0' 2>/dev/null || echo 0)"
    if [[ "${hits}" == "1" ]]; then
      pass "smoke test: indexed a document into ${SMOKE_INDEX} and found it by search"
    else
      fail "smoke test: the document indexed into ${SMOKE_INDEX} was not found by search (hits ${hits})"
    fi
  else
    fail "smoke test: could not index a document into ${SMOKE_INDEX}"
  fi
  es DELETE "/${SMOKE_INDEX}" >/dev/null 2>&1 || true
  orders_hits="$(es GET "/${APP_ORDERS_ALIAS}/_search?size=1&track_total_hits=true" 2>/dev/null | jq -r '.hits.total.value // 0' 2>/dev/null || echo 0)"
  logs_hits="$(es GET "/${APP_LOGS_DATA_STREAM}/_search?size=1&track_total_hits=true" 2>/dev/null | jq -r '.hits.total.value // 0' 2>/dev/null || echo 0)"
  if [[ "${orders_hits}" -gt 0 && "${logs_hits}" -gt 0 ]]; then
    pass "smoke test: search on ${APP_ORDERS_ALIAS} returns ${orders_hits} hits, on ${APP_LOGS_DATA_STREAM} ${logs_hits} hits"
  else
    fail "smoke test: search on ${APP_ORDERS_ALIAS} returned ${orders_hits} hits, on ${APP_LOGS_DATA_STREAM} ${logs_hits} hits"
  fi

  log "General verification through ingress (make kubectl-verify)…"
  if ! KUBECTL_STEP_DETAIL_FILE="" bash "${SCRIPT_DIR}/verify.sh"; then
    fail "make kubectl-verify did not pass"
  fi

  if [[ "${failures}" -gt 0 ]]; then
    state_set STATUS verify-failed
    kc_die_detail "Verification failed: ${failures} check(s) did not pass on ${TO_VERSION}"
  fi
  state_set STATUS verified
  state_set VERIFIED_AT "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  kc_record_rollback_point
  kc_step_detail "Verified on ${TO_VERSION}: ${ES_NODE_COUNT} nodes, green, Kibana available; documents before $(kc_doc_totals "$(cat "${baseline:-/dev/null}" 2>/dev/null || echo '[]')"), after $(kc_doc_totals "${counts}"); index and search smoke test passed"
}

step_app_report() {
  if [[ "$(kc_app_replicas)" == "0" ]]; then
    kc_step_detail "search-demo is stopped — no traffic to report"
    return 0
  fi
  bash "${SCRIPT_DIR}/app.sh" stats post
  bash "${SCRIPT_DIR}/app.sh" report pre post
}

step_history() {
  local file revision version
  kc_require_cluster
  file="$(kc_run_dir)/applied-history.txt"
  log "Applied manifests (generated/kubectl/applied.tsv):"
  kc_stack_history 12 | tee "${file}"
  echo ""
  kc_es_nodes_table | tee "$(kc_run_dir)/nodes-final.txt"
  revision="$(kc_stack_revision)"
  version="$(kc_live_es_version)"
  if [[ "$(state STATUS)" == "verified" ]]; then
    state_set STATUS complete
  fi
  kc_step_detail "Revision ${revision} is applied and asks for Elasticsearch ${version}; nodes run $(kc_es_versions | tr '\n' ' ' | sed 's/ $//'); history saved to ${file#"${REPO_ROOT}"/}"
}

# ── The whole sequence ───────────────────────────────────────────────────────

upgrade_run() {
  local mode="$1" kind current target type label app_during keys=() err
  case "${mode}" in
    patch) kind="patch" ;;
    upgrade) kind="upgrade" ;;
    *) die "Usage: $0 run <patch|upgrade>" ;;
  esac
  kc_require_cluster
  label="make kubectl-${mode}"
  if [[ "${RUNNER_GATED}" == "1" ]]; then
    label="${label}-gated"
  fi

  # The title and the plan texts need the versions; the `resolve` step decides
  # and validates them for real, so a refusal is part of the recorded run.
  current="$(kc_es_versions | head -n 1)"
  err="$(mktemp -t kubectl-upgrade-err.XXXXXX)"
  target="$(pick_target "${current:-0.0.0}" "${mode}" 2>"${err}" || true)"
  type="$(catalog_validate "${current:-0.0.0}" "${target:-0.0.0}" "${mode}" 2>/dev/null || true)"
  rm -f "${err}"

  PLAN_FROM="${current:-unknown}"
  PLAN_TO="${target:-no target}"
  PLAN_TYPE="${type:-${mode}}"
  plan_app_state
  app_during="${APP_DURING_UPGRADE:-offpeak}"
  keys=(resolve images preflight)
  if [[ "${PLAN_APP_REPLICAS}" != "0" ]]; then
    case "${app_during}" in
      stop) keys+=(app-stop) ;;
      keep)
        PLAN_APP_MODE="${PLAN_APP_MODE_AFTER}"
        keys+=(traffic)
        ;;
      peak | offpeak | pause)
        PLAN_APP_MODE="${app_during}"
        keys+=(traffic)
        ;;
      *) die "APP_DURING_UPGRADE must be offpeak, peak, pause, keep or stop, not '${app_during}'" ;;
    esac
  fi
  keys+=(snapshot kubectl-apply roll-elasticsearch kubectl-apply-kibana roll-kibana verify)
  if [[ "${PLAN_APP_REPLICAS}" != "0" ]]; then
    if [[ "${app_during}" == "stop" ]]; then
      keys+=(app-start)
    else
      keys+=(traffic-report)
      if [[ "${PLAN_APP_MODE}" != "${PLAN_APP_MODE_AFTER}" ]]; then
        keys+=(traffic-restore)
      fi
    fi
  fi
  keys+=(history)

  RUNNER_PLAN="$(plan_build "${keys[@]}")"
  RUNNER_LABEL="${label}"
  RUNNER_FAIL_HINT="  Where it stands:                make kubectl-upgrade-status
  No node on the new version yet: make kubectl-rollback
  Nodes already on the new one:   make kubectl-rollback-restore
  The app was left as the run set it; put it back with make kubectl-traffic-${PLAN_APP_MODE_AFTER} or make kubectl-app-start"
  export UPGRADE_MODE="${mode}"

  runner_start "${kind}" "$(if [[ "${mode}" == "patch" ]]; then echo "Patch"; else echo "Upgrade"; fi) ${ES_NAME} ${PLAN_FROM} → ${PLAN_TO}${type:+ (${type})}" \
    "from=${PLAN_FROM}" "to=${PLAN_TO}" "command=${label}"
  runner_run_all
  runner_finish ok "${label}: ${ES_NAME} and ${KB_NAME} are on $(state TO_VERSION) (from $(state FROM_VERSION), $(state UPGRADE_TYPE)) in $(runner_elapsed)"
}

case "${1:-}" in
  run) upgrade_run "${2:-upgrade}" ;;
  step)
    case "${2:-}" in
      resolve) step_resolve ;;
      images) step_images ;;
      preflight) step_preflight ;;
      snapshot) step_snapshot ;;
      apply) step_apply ;;
      apply-kibana) step_apply_kibana ;;
      verify) step_verify ;;
      app-report) step_app_report ;;
      history) step_history ;;
      *) die "Usage: $0 step <resolve|images|preflight|snapshot|apply|apply-kibana|verify|app-report|history>" ;;
    esac
    ;;
  *) die "Usage: $0 run <patch|upgrade> | step <name>" ;;
esac
