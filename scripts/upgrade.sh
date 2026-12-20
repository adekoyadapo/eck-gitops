#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "$SCRIPT_DIR/lib/flow_events.sh"

TYPE="${1:-upgrade}"
shift || true

export RUN_ID="${RUN_ID:-$(date +%Y%m%d-%H%M%S)}"
RUN_DIR="${REPO_ROOT}/docs/runs/${RUN_ID}"
mkdir -p "${RUN_DIR}"

SUMMARY_FILE="${RUN_DIR}/verify-summary.txt"
: > "${SUMMARY_FILE}"

echo "Starting ${TYPE} run ${RUN_ID}" | tee -a "${SUMMARY_FILE}"

# Setup GATED_YES if gated
if [[ "${TYPE}" == *-gated ]]; then
  GATED_YES="${GATED_YES:-0}"
else
  GATED_YES=1
fi
export GATED_YES

prompt_gate() {
  local msg="$1"
  if [[ "${GATED_YES}" == "1" ]]; then
    log "GATE SKIP (GATED_YES=1): $msg"
    return 0
  fi
  echo -e "${YELLOW}GATE: $msg${RESET}"
  if declare -F flow_note >/dev/null 2>&1; then
    flow_note "" "Waiting for confirmation: $msg" actor=engineer
  fi
  read -r -p "Press ENTER or 'y' to continue, Ctrl+C to abort: " ans
  if [[ -n "$ans" && "$ans" != "y" && "$ans" != "Y" ]]; then
    die "Aborted at gate."
  fi
}
export -f prompt_gate

CLUSTER="$(normalize_cluster "${CLUSTER:-es01}")"
export CLUSTER
ES_NAME="$(cluster_es_name "$CLUSTER")"
export ES_NAME

# Derive current live version
CURRENT_VER="$(current_es_version "${CLUSTER}")"
if [[ -z "${CURRENT_VER}" || "${CURRENT_VER}" == "null" ]]; then
  die "Could not determine current Elasticsearch version for ${CLUSTER}"
fi
export ES_VERSION_FROM="${CURRENT_VER}"

# Determine upgrade mode & target version from catalog/variables
if [[ "${TYPE}" == patch* ]]; then
  CATALOG_MODE="patch"
  REQUESTED_TARGET="${TARGET_VERSION:-${PATCH_VERSION:-${ES_VERSION_TO:-}}}"
else
  CATALOG_MODE="upgrade"
  REQUESTED_TARGET="${TARGET_VERSION:-${ES_VERSION_TO:-}}"
fi

if [[ -n "${REQUESTED_TARGET}" ]]; then
  RESOLVED_TARGET="${REQUESTED_TARGET}"
else
  if ! RESOLVED_TARGET="$(catalog_default_target "${CURRENT_VER}" "${CATALOG_MODE}")"; then
    die "Unable to choose default ${CATALOG_MODE} target from ${CURRENT_VER}"
  fi
fi

# Enforce Elastic upgrade-path rules early before any snapshot/branch/sync
if ! UPGRADE_TYPE="$(catalog_validate "${CURRENT_VER}" "${RESOLVED_TARGET}" "${CATALOG_MODE}")"; then
  die "Invalid upgrade path: ${CURRENT_VER} -> ${RESOLVED_TARGET}"
fi

export TARGET_VERSION="${RESOLVED_TARGET}"
export ES_VERSION_TO="${RESOLVED_TARGET}"
export UPGRADE_TYPE

log "Upgrade plan (${CLUSTER}): ${CURRENT_VER} -> ${TARGET_VERSION} (${UPGRADE_TYPE})"
echo "Plan (${CLUSTER}): ${CURRENT_VER} -> ${TARGET_VERSION} (${UPGRADE_TYPE})" >> "${SUMMARY_FILE}"

# Flow events (docs/flow/CONTRACT.md): declare the run, or join the scenario's.
case "${TYPE}" in
  patch*) FLOW_KIND="patch" ;;
  *)      FLOW_KIND="upgrade" ;;
esac
flow_run_open gitops "${FLOW_KIND}" "Upgrade ${CLUSTER} from ${CURRENT_VER} to ${TARGET_VERSION}" \
  "from=${CURRENT_VER}" "to=${TARGET_VERSION}" "command=make ${TYPE}" \
  "plan=$(flow_gitops_plan_upgrade "${CLUSTER}" "${TARGET_VERSION}")"
flow_run_guard
flow_note "" "Upgrading ${CLUSTER} from ${CURRENT_VER} to ${TARGET_VERSION} (${UPGRADE_TYPE})"

# Validate registry image tags exist before touching Git/Argo
flow_step_start validate-images "" "command=bash scripts/validate_version.sh ${TARGET_VERSION}"
if cluster_has_kibana "${CLUSTER}"; then
  bash "${SCRIPT_DIR}/validate_version.sh" "${TARGET_VERSION}" || die "Version image validation failed"
else
  bash "${SCRIPT_DIR}/validate_version.sh" --es-only "${TARGET_VERSION}" || die "Version image validation failed"
fi
flow_step_end validate-images ok

# Record pre-upgrade version so restore_rollback.sh knows what to restore to
mkdir -p "${REPO_ROOT}/generated"
cat > "${REPO_ROOT}/generated/last_upgrade_${CLUSTER}.env" <<EOF
CLUSTER=${CLUSTER}
ES_VERSION_FROM=${CURRENT_VER}
ES_VERSION_TO=${TARGET_VERSION}
UPGRADE_TYPE=${UPGRADE_TYPE}
RUN_ID=${RUN_ID}
EOF
jq -n \
  --arg run_id "${RUN_ID}" \
  --arg cluster "${CLUSTER}" \
  --arg from "${CURRENT_VER}" \
  --arg to "${TARGET_VERSION}" \
  --arg type "${UPGRADE_TYPE}" \
  --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{run_id: $run_id, cluster: $cluster, from_version: $from, to_version: $to, upgrade_type: $type, started_at: $ts}' \
  > "${RUN_DIR}/upgrade-meta.json"

# Print URLs
host="${HOST_IP_DASHED:-127-0-0-1}"
log "Cluster:   ${CLUSTER} ($(cluster_es_url "${CLUSTER}"))"
log "Gitea URL: ${GITEA_URL:-http://gitea.${host}.sslip.io}"
log "Argo URL:  https://localhost:${ARGOCD_LOCAL_PORT:-8080}"
if cluster_has_kibana "${CLUSTER}"; then
  log "Kibana:    ${KB_URL:-https://kb01.${host}.sslip.io}"
fi
log "Hint: Run 'make watch' in another terminal."

# 1. Preflight
prompt_gate "Run preflight checks (deprecations, baseline docs)?"
flow_step_start preflight "" "command=bash scripts/upgrade_preflight.sh"
bash "${SCRIPT_DIR}/upgrade_preflight.sh" || die "Preflight failed"
flow_step_end preflight ok

# 2. Snapshot
prompt_gate "Take a fresh snapshot?"
flow_step_start snapshot "" "command=bash scripts/upgrade_snapshot.sh"
bash "${SCRIPT_DIR}/upgrade_snapshot.sh" || die "Snapshot failed"
flow_step_end snapshot ok

# 3. Scratch branch (base off current Argo CD targetRevision to preserve prior upgrades)
BASE_REF="$(argo_current_revision)"
prompt_gate "Create scratch branch for RUN_ID ${RUN_ID} (base=${BASE_REF})?"
flow_step_start scratch-branch "" "command=bash scripts/scratch_branch.sh ${RUN_ID}"
SCRATCH_BASE_REF="${BASE_REF}" bash "${SCRIPT_DIR}/scratch_branch.sh" "${RUN_ID}" || die "Scratch branch failed"
flow_step_end scratch-branch ok "detail=scratch/${RUN_ID} from ${BASE_REF}"

# 4. Version bump
prompt_gate "Bump version ${CURRENT_VER} -> ${TARGET_VERSION} (${UPGRADE_TYPE}) and push?"
flow_step_start git-push "" "command=bash scripts/upgrade_push.sh"
bash "${SCRIPT_DIR}/upgrade_push.sh" || die "Push failed"
flow_step_end git-push ok "detail=${CURRENT_VER} -> ${TARGET_VERSION} on scratch/${RUN_ID}"

# 5. Argo CD Sync
export TRAFFIC_DURING_UPGRADE="${TRAFFIC_DURING_UPGRADE:-offpeak}"
if cluster_has_app "${CLUSTER}" && [ -x "$SCRIPT_DIR/traffic.sh" ]; then
  flow_step_start traffic "" "command=bash scripts/traffic.sh ${TRAFFIC_DURING_UPGRADE}"
  RUN_ID="$RUN_ID" "$SCRIPT_DIR/traffic.sh" snapshot pre || true
  RUN_ID="$RUN_ID" "$SCRIPT_DIR/traffic.sh" "$TRAFFIC_DURING_UPGRADE" || true
  flow_step_end traffic ok "detail=traffic mode ${TRAFFIC_DURING_UPGRADE}"
fi

SYNC_MSG="Trigger Argo CD manual sync for branch scratch/${RUN_ID} (cluster=${CLUSTER})?"
if [[ "${TYPE}" == *-gated ]] && cluster_has_app "${CLUSTER}"; then
  SYNC_MSG="Traffic mode switched to '${TRAFFIC_DURING_UPGRADE}' (resilience test). Trigger Argo CD manual sync for branch scratch/${RUN_ID}?"
fi
prompt_gate "${SYNC_MSG}"
flow_step_start argocd-sync "" "command=bash scripts/upgrade_sync.sh ${RUN_ID}"
if cluster_has_kibana "${CLUSTER}"; then
  flow_gitops_roll_watch_start "${ES_NAME}" "${TARGET_VERSION}" "${KB_NAME:-kb01}"
else
  flow_gitops_roll_watch_start "${ES_NAME}" "${TARGET_VERSION}"
fi
sync_rc=0
bash "${SCRIPT_DIR}/upgrade_sync.sh" "${RUN_ID}" || sync_rc=$?
if [[ "${sync_rc}" -ne 0 ]]; then
  flow_gitops_roll_watch_stop failed
  die "Sync failed"
fi
flow_gitops_roll_watch_stop ok
flow_step_end argocd-sync ok "detail=synced to scratch/${RUN_ID}"

# 6. Verify
prompt_gate "Verify upgrade for ${CLUSTER} (health, versions, docs)?"
flow_step_start verify "" "command=bash scripts/verify_gates.sh"
bash "${SCRIPT_DIR}/verify_gates.sh" || {
  flow_step_end verify failed "detail=verification gates failed"
  echo "FAIL: Verification failed" >> "${SUMMARY_FILE}"

  if cluster_has_app "${CLUSTER}" && [ -x "$SCRIPT_DIR/traffic.sh" ]; then
    RUN_ID="$RUN_ID" "$SCRIPT_DIR/traffic.sh" snapshot post || true
    echo "--- Traffic Report (Failed Upgrade) ---" | tee -a "${SUMMARY_FILE}"
    RUN_ID="$RUN_ID" "$SCRIPT_DIR/traffic.sh" report pre post | tee -a "${SUMMARY_FILE}" || true
  fi

  if [[ "${TYPE}" == *-gated ]]; then
    echo ""
    echo -e "${RED}Verification failed during gated run.${RESET}"
    echo "Rollback options:"
    echo "  Config-only failure -> 'make rollback-config'"
    echo "  Version/data failure -> 'make rollback-restore'"
  fi
  die "Verification failed. Summary at ${SUMMARY_FILE}"
}

flow_step_end verify ok "detail=${CLUSTER} on ${TARGET_VERSION}"
echo "PASS: Upgrade verification successful (${CLUSTER}: ${CURRENT_VER} -> ${TARGET_VERSION}, ${UPGRADE_TYPE})" >> "${SUMMARY_FILE}"

if cluster_has_app "${CLUSTER}" && [ -x "$SCRIPT_DIR/traffic.sh" ]; then
  flow_step_start app-start "" "command=bash scripts/traffic.sh peak"
  RUN_ID="$RUN_ID" "$SCRIPT_DIR/traffic.sh" snapshot post || true
  echo "--- Traffic Report (Successful Upgrade) ---" | tee -a "${SUMMARY_FILE}"
  RUN_ID="$RUN_ID" "$SCRIPT_DIR/traffic.sh" report pre post | tee -a "${SUMMARY_FILE}" || true
  RUN_ID="$RUN_ID" "$SCRIPT_DIR/traffic.sh" peak || true
  flow_step_end app-start ok
fi

ok "Upgrade complete (${CLUSTER}: ${CURRENT_VER} -> ${TARGET_VERSION}, ${UPGRADE_TYPE})! See ${RUN_DIR} for logs."

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
