#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=scripts/evidence.sh disable=SC1091
source "${SCRIPT_DIR}/evidence.sh"

RUN_ID="$(scenario_resolve_run_id "${1:-}")"
export RUN_ID
RESTORE_NAME="${ROLLBACK_ES_NAME:-es01-rollback}"
STACK_NS="${STACK_NAMESPACE:-elastic-stack}"

evidence_init "$RUN_ID" "4" "Snapshot restore rollback"
evidence_write_meta "4" "restore-rollback"
evidence_install_traffic_trap peak

log "Scenario 4: pause traffic during restore drill"
evidence_traffic_pause
evidence_traffic_snapshot pre
evidence_capture_all

ROLLBACK_VER="${ES_VERSION_FROM:-}"
if [[ -z "$ROLLBACK_VER" && -f "${REPO_ROOT}/generated/last_upgrade_es01.env" ]]; then
  ROLLBACK_VER="$(awk -F= '$1 == "ES_VERSION_FROM" {print $2; exit}' "${REPO_ROOT}/generated/last_upgrade_es01.env" 2>/dev/null || true)"
fi
ROLLBACK_VER="${ROLLBACK_VER:-${STACK_VERSION_BASELINE:-$(catalog_baseline)}}"
log "Running restore_rollback.sh (fresh ${ROLLBACK_VER} CR + Gate 0 snapshot)"
if ! bash "${SCRIPT_DIR}/restore_rollback.sh" 2>&1 | tee "${EVIDENCE_DIR}/restore-rollback.log"; then
  evidence_capture_all
  die "restore_rollback.sh failed — see ${EVIDENCE_DIR}"
fi

evidence_capture_all

log "Teardown restore Elasticsearch CR ${RESTORE_NAME}"
kctl -n "$STACK_NS" delete elasticsearch "$RESTORE_NAME" --wait=true --timeout=300s \
  2>&1 | tee "${EVIDENCE_DIR}/restore-teardown.txt" || warn "teardown may already be gone"

evidence_traffic_snapshot post
evidence_traffic_report pre post
evidence_append_md $'- Result: PASS (restore validated; rollback CR removed)\n'
ok "Scenario 4 complete — evidence in ${EVIDENCE_DIR}"