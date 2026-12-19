#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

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
  read -r -p "Press ENTER or 'y' to continue, Ctrl+C to abort: " ans
  if [[ -n "$ans" && "$ans" != "y" && "$ans" != "Y" ]]; then
    die "Aborted at gate."
  fi
}
export -f prompt_gate

# Determine Target Version
if [[ "${TYPE}" == patch* ]]; then
  if [[ -n "${PATCH_VERSION:-}" ]]; then
    export ES_VERSION_TO="${PATCH_VERSION}"
  else
    log "Querying ES for current version to compute next patch..."
    if ! ES_RES=$(es_api GET "/"); then
      die "Failed to query Elasticsearch"
    fi
    CURRENT_VER=$(echo "$ES_RES" | jq -r '.version.number')
    if [[ -z "$CURRENT_VER" || "$CURRENT_VER" == "null" ]]; then
      die "Could not determine current ES version"
    fi
    MAJOR=$(echo "$CURRENT_VER" | cut -d. -f1)
    MINOR=$(echo "$CURRENT_VER" | cut -d. -f2)
    PATCH=$(echo "$CURRENT_VER" | cut -d. -f3)
    NEXT_PATCH=$((PATCH + 1))
    export ES_VERSION_TO="${MAJOR}.${MINOR}.${NEXT_PATCH}"
    export ES_VERSION_FROM="${CURRENT_VER}"
  fi
  log "Patch target version: ${ES_VERSION_TO}"
  bash "${SCRIPT_DIR}/validate_version.sh" "${ES_VERSION_TO}" || die "Version validation failed"
else
  # upgrade
  if [[ -z "${ES_VERSION_TO:-}" ]]; then
    die "ES_VERSION_TO must be set for minor upgrade"
  fi
fi

# Print URLs
host="${HOST_IP_DASHED:-127-0-0-1}"
log "Gitea URL: ${GITEA_URL:-http://gitea.${host}.sslip.io}"
log "Argo URL:  https://localhost:${ARGOCD_LOCAL_PORT:-8080}"
log "Kibana:    ${KB_URL:-https://kb01.${host}.sslip.io}"
log "Hint: Run 'make watch' in another terminal."

# 1. Preflight
prompt_gate "Run preflight checks (deprecations, baseline docs)?"
bash "${SCRIPT_DIR}/upgrade_preflight.sh" || die "Preflight failed"

# 2. Snapshot
prompt_gate "Take a fresh snapshot?"
bash "${SCRIPT_DIR}/upgrade_snapshot.sh" || die "Snapshot failed"

# 3. Scratch branch
prompt_gate "Create scratch branch for RUN_ID ${RUN_ID}?"
bash "${SCRIPT_DIR}/scratch_branch.sh" "${RUN_ID}" || die "Scratch branch failed"

# 4. Version bump
prompt_gate "Bump version to ${ES_VERSION_TO} and push?"
bash "${SCRIPT_DIR}/upgrade_push.sh" || die "Push failed"

# 5. Argo CD Sync
export TRAFFIC_DURING_UPGRADE="${TRAFFIC_DURING_UPGRADE:-offpeak}"
if [ -x "$SCRIPT_DIR/traffic.sh" ]; then
  RUN_ID="$RUN_ID" "$SCRIPT_DIR/traffic.sh" snapshot pre > "${RUN_DIR}/traffic-snapshot-pre.json" 2>&1 || true
  RUN_ID="$RUN_ID" "$SCRIPT_DIR/traffic.sh" "$TRAFFIC_DURING_UPGRADE" || true
fi

SYNC_MSG="Trigger Argo CD manual sync for branch scratch/${RUN_ID}?"
if [[ "${TYPE}" == *-gated ]]; then
  SYNC_MSG="Traffic mode switched to '${TRAFFIC_DURING_UPGRADE}' (resilience test). Trigger Argo CD manual sync for branch scratch/${RUN_ID}?"
fi
prompt_gate "${SYNC_MSG}"
bash "${SCRIPT_DIR}/upgrade_sync.sh" "${RUN_ID}" || die "Sync failed"

# 6. Verify
prompt_gate "Verify upgrade (health, versions, docs, kibana)?"
bash "${SCRIPT_DIR}/verify_gates.sh" || {
  echo "FAIL: Verification failed" >> "${SUMMARY_FILE}"
  
  if [ -x "$SCRIPT_DIR/traffic.sh" ]; then
    RUN_ID="$RUN_ID" "$SCRIPT_DIR/traffic.sh" snapshot post > "${RUN_DIR}/traffic-snapshot-post-fail.json" 2>&1 || true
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

echo "PASS: Upgrade verification successful" >> "${SUMMARY_FILE}"

if [ -x "$SCRIPT_DIR/traffic.sh" ]; then
  RUN_ID="$RUN_ID" "$SCRIPT_DIR/traffic.sh" snapshot post > "${RUN_DIR}/traffic-snapshot-post.json" 2>&1 || true
  echo "--- Traffic Report (Successful Upgrade) ---" | tee -a "${SUMMARY_FILE}"
  RUN_ID="$RUN_ID" "$SCRIPT_DIR/traffic.sh" report pre post | tee -a "${SUMMARY_FILE}" || true
  RUN_ID="$RUN_ID" "$SCRIPT_DIR/traffic.sh" peak || true
fi

ok "Upgrade complete! See ${RUN_DIR} for logs."
