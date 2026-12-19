#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=scripts/evidence.sh disable=SC1091
source "${SCRIPT_DIR}/evidence.sh"

RUN_ID="$(scenario_resolve_run_id "${1:-}")"
export RUN_ID
export ES_VERSION_TO="${ES_VERSION_TO:-9.6.0}"
export ES_VERSION_FROM="${ES_VERSION_FROM:-9.5.3}"
FALLBACK_RESTORE="${SCENARIO3_FALLBACK_RESTORE:-1}"

evidence_init "$RUN_ID" "3" "Mid-upgrade verification failure"
evidence_write_meta "3" "mid-upgrade-fail"
evidence_install_traffic_trap peak
evidence_traffic_offpeak
evidence_traffic_snapshot pre

VALUES_FILE="${REPO_ROOT}/charts/eck-stack/values.yaml"

log "Scenario 3: upgrade with CPU throttle values toggle (mid-roll chaos)"
bash "${SCRIPT_DIR}/upgrade_preflight.sh"
bash "${SCRIPT_DIR}/upgrade_snapshot.sh"
bash "${SCRIPT_DIR}/scratch_branch.sh" "${RUN_ID}"
cd "${REPO_ROOT}"

log "Bump to ${ES_VERSION_TO} and throttle elasticsearch CPU limits in one commit"
sed -i.bak -E "s#^([[:space:]]*version:[[:space:]]*[\"']?)[0-9]+\.[0-9]+\.[0-9]+(-[^\"'[:space:]]*)?([\"']?[[:space:]]*)\$#\1${ES_VERSION_TO}\3#" "${VALUES_FILE}"
sed -i.bak -E '/^elasticsearch:/,/^kibana:/ s/^([[:space:]]*cpu:[[:space:]]*).*/\110m/' "${VALUES_FILE}"
rm -f "${VALUES_FILE}.bak"

git add "${VALUES_FILE}"
git commit -m "scenario: upgrade ${ES_VERSION_FROM} -> ${ES_VERSION_TO} with CPU throttle (run ${RUN_ID})"
if git remote get-url gitea >/dev/null 2>&1; then
  git push -u gitea "scratch/${RUN_ID}"
fi

ARGOCD_BIN="$(resolve_argocd_bin)"
bash "${SCRIPT_DIR}/argocd_login.sh"
APP="${ARGOCD_APP_NAME:-eck-gitops}"
REV="scratch/${RUN_ID}"

"${ARGOCD_BIN}" app set "$APP" --revision "$REV"
log "Sync with throttle (expect PostSync / health timeout)"
set +e
"${ARGOCD_BIN}" app sync "$APP" --prune 2>&1 | tee "${EVIDENCE_DIR}/argocd-sync-throttle.txt"
"${ARGOCD_BIN}" app wait "$APP" --sync --health --timeout 600 2>&1 | tee -a "${EVIDENCE_DIR}/argocd-sync-throttle.txt"
WAIT_RC=$?
set -e
evidence_capture_all

if [[ "$WAIT_RC" -ne 0 ]]; then
  log "Sync/verify failed as expected (rc=${WAIT_RC}); terminating operation and rolling back config"
  set +e
  "${ARGOCD_BIN}" app terminate-op "$APP" 2>&1 | tee "${EVIDENCE_DIR}/argocd-terminate.txt"
  set -e
else
  warn "Sync reached healthy unexpectedly; still running config rollback for drill"
fi

bash "${SCRIPT_DIR}/rollback_config.sh" || die "Config rollback failed"

set +e
bash "${SCRIPT_DIR}/upgrade_sync.sh" "${RUN_ID}"
RECOVER_RC=$?
set -e
evidence_capture_all

if [[ "$RECOVER_RC" -ne 0 ]]; then
  warn "Re-sync after revert did not reach healthy (rc=${RECOVER_RC})"
  if [[ "$FALLBACK_RESTORE" == "1" ]]; then
    log "Falling back to restore rollback path (scenario 4)"
    evidence_append_md $'- Fallback: invoking restore_rollback.sh\n'
    bash "${SCRIPT_DIR}/restore_rollback.sh" || die "Restore rollback fallback failed"
  else
    die "Cluster unsafe and SCENARIO3_FALLBACK_RESTORE=0"
  fi
else
  HEALTH="$(es_api GET "/_cluster/health" | jq -r '.status // unknown')"
  ok "Cluster health after config rollback: ${HEALTH}"
fi

evidence_traffic_snapshot post
evidence_traffic_report pre post
evidence_append_md $'- Result: PASS (mid-upgrade failure handled via terminate + config revert)\n'
ok "Scenario 3 complete — evidence in ${EVIDENCE_DIR}"