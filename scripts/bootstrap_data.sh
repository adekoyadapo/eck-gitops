#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_stage seed-data

ES_NAME="${ES_NAME:-es01}"
STACK_NS="${STACK_NAMESPACE:-elastic-stack}"

wait_for_es "$ES_NAME" "$STACK_NS"

if [ -x scripts/app_setup.sh ]; then
  log "Calling app_setup.sh to seed deterministic data..."
  scripts/app_setup.sh
else
  warn "scripts/app_setup.sh not found or not executable. Skipping data bootstrap."
fi

RUN_ID="${RUN_ID:-$(date +%Y%m%d-%H%M%S)}"
runs_dir="${REPO_ROOT}/docs/runs/${RUN_ID}"
mkdir -p "$runs_dir"
echo '{"status": "bootstrapped via app_setup.sh"}' > "${runs_dir}/bootstrap-data-counts.json"
ok "Bootstrap data complete (RUN_ID=${RUN_ID})"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
