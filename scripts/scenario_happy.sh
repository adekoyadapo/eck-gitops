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
export GATED_YES="${GATED_YES:-1}"

evidence_init "$RUN_ID" "1" "Happy-path minor upgrade"
evidence_write_meta "1" "happy-path"
evidence_install_traffic_trap peak

# Flow events (docs/flow/CONTRACT.md): scripts/upgrade.sh reports its steps into this run.
flow_run_open gitops scenario "Scenario 1: happy-path upgrade" scenario=happy \
  "to=${TARGET_VERSION:-${ES_VERSION_TO:-}}" "command=make scenario-happy" \
  "plan=$(flow_gitops_plan_scenario happy "${TARGET_VERSION:-${ES_VERSION_TO:-the target version}}")"
flow_run_guard
flow_step_start evidence-start ""
evidence_traffic_offpeak
evidence_traffic_snapshot pre
flow_step_end evidence-start ok

log "Scenario 1 (happy): gated upgrade via scripts/upgrade.sh"
bash "${SCRIPT_DIR}/upgrade.sh" upgrade-gated || {
  flow_step_start evidence ""
  evidence_capture_all
  evidence_traffic_snapshot post
  evidence_traffic_report pre post
  flow_step_end evidence ok
  die "Scenario 1 failed — see ${EVIDENCE_DIR}"
}

flow_step_start evidence ""
evidence_capture_all
evidence_traffic_snapshot post
evidence_traffic_report pre post
evidence_append_md $'- Result: PASS (upgrade-gated completed)\n'
flow_step_end evidence ok
ok "Scenario 1 complete — evidence in ${EVIDENCE_DIR}"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
