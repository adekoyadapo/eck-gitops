#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=scripts/evidence.sh disable=SC1091
source "${SCRIPT_DIR}/evidence.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"

RUN_ID="$(scenario_resolve_run_id "${1:-}")"
export RUN_ID
RESTORE_NAME="${ROLLBACK_ES_NAME:-es01-rollback}"
STACK_NS="${STACK_NAMESPACE:-elastic-stack}"

evidence_init "$RUN_ID" "4" "Snapshot restore rollback"
evidence_write_meta "4" "restore-rollback"
evidence_install_traffic_trap peak

# Flow events (docs/flow/CONTRACT.md).
flow_run_open gitops scenario "Scenario 4: roll back by restoring a snapshot" scenario=restore-rollback \
  "command=make scenario-restore-rollback" "plan=$(flow_gitops_plan_scenario restore-rollback)"
flow_run_guard

log "Scenario 4: pause traffic during restore drill"
flow_step_start evidence-start ""
evidence_traffic_pause
evidence_traffic_snapshot pre
evidence_capture_all
flow_step_end evidence-start ok

ROLLBACK_VER="${ES_VERSION_FROM:-}"
if [[ -z "$ROLLBACK_VER" && -f "${REPO_ROOT}/generated/last_upgrade_es01.env" ]]; then
  ROLLBACK_VER="$(awk -F= '$1 == "ES_VERSION_FROM" {print $2; exit}' "${REPO_ROOT}/generated/last_upgrade_es01.env" 2>/dev/null || true)"
fi
ROLLBACK_VER="${ROLLBACK_VER:-${STACK_VERSION_BASELINE:-$(catalog_baseline)}}"
log "Running restore_rollback.sh (fresh ${ROLLBACK_VER} CR + Gate 0 snapshot)"
flow_step_start restore-rollback "" "target=${RESTORE_NAME}" "command=bash scripts/restore_rollback.sh"
if ! bash "${SCRIPT_DIR}/restore_rollback.sh" 2>&1 | tee "${EVIDENCE_DIR}/restore-rollback.log"; then
  flow_step_end restore-rollback failed "detail=restore_rollback.sh failed"
  evidence_capture_all
  die "restore_rollback.sh failed — see ${EVIDENCE_DIR}"
fi
flow_step_end restore-rollback ok "detail=${RESTORE_NAME} restored on ${ROLLBACK_VER}"

evidence_capture_all

log "Teardown restore Elasticsearch CR ${RESTORE_NAME}"
flow_step_start remove-restore "" "target=${RESTORE_NAME}"
kctl -n "$STACK_NS" delete elasticsearch "$RESTORE_NAME" --wait=true --timeout=300s \
  2>&1 | tee "${EVIDENCE_DIR}/restore-teardown.txt" || warn "teardown may already be gone"
flow_step_end remove-restore ok

flow_step_start evidence ""
evidence_traffic_snapshot post
evidence_traffic_report pre post
evidence_append_md $'- Result: PASS (restore validated; rollback CR removed)\n'
flow_step_end evidence ok
flow_run_result rolled-back
ok "Scenario 4 complete — evidence in ${EVIDENCE_DIR}"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
