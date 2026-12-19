#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=scripts/evidence.sh disable=SC1091
source "${SCRIPT_DIR}/evidence.sh"

RUN_ID="$(scenario_resolve_run_id "${1:-}")"
export RUN_ID
export GATED_YES="${GATED_YES:-1}"

evidence_init "$RUN_ID" "1" "Happy-path minor upgrade"
evidence_write_meta "1" "happy-path"
evidence_install_traffic_trap peak
evidence_traffic_offpeak
evidence_traffic_snapshot pre

log "Scenario 1 (happy): gated upgrade via scripts/upgrade.sh"
bash "${SCRIPT_DIR}/upgrade.sh" upgrade-gated || {
  evidence_capture_all
  evidence_traffic_snapshot post
  evidence_traffic_report pre post
  die "Scenario 1 failed — see ${EVIDENCE_DIR}"
}

evidence_capture_all
evidence_traffic_snapshot post
evidence_traffic_report pre post
evidence_append_md $'- Result: PASS (upgrade-gated completed)\n'
ok "Scenario 1 complete — evidence in ${EVIDENCE_DIR}"