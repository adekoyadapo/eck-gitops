#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"

CLUSTER="${CLUSTER_NAME:-eck-gitops}"

FORCE=0
for arg in "$@"; do
  if [[ "$arg" == "--force" || "$arg" == "-f" ]]; then
    FORCE=1
  fi
done

if [[ "$FORCE" -ne 1 && -t 0 ]]; then
  warn "This will destroy the k3d cluster '${CLUSTER}', delete all scratch/* branches, and clean up generated files."
  read -r -p "Continue? [y/N] " confirm
  [[ "${confirm:-N}" =~ ^[Yy]$ ]] || { log "Aborted."; exit 0; }
fi

# Flow events (docs/flow/CONTRACT.md).
flow_run_open gitops teardown "Tear down the ${CLUSTER} cluster" \
  "command=make teardown" "plan=$(flow_gitops_plan_teardown)"
flow_run_guard

# Scratch branches go first: the Gitea remote lives inside the cluster and its
# credentials live in generated/, and both are removed below.
if [[ "${KEEP_SCRATCH:-0}" == "1" ]]; then
  log "KEEP_SCRATCH=1 — leaving scratch branches in place"
else
  flow_step_start clean-scratch "" "command=bash scripts/clean_scratch.sh --all"
  if bash "${SCRIPT_DIR}/clean_scratch.sh" --all; then
    flow_step_end clean-scratch ok
  else
    warn "Scratch branch cleanup was incomplete — continuing teardown"
    flow_step_end clean-scratch failed "detail=scratch branch cleanup was incomplete"
  fi
fi

if k3d cluster get "$CLUSTER" >/dev/null 2>&1; then
  log "Deleting k3d cluster: ${CLUSTER}…"
  flow_step_start delete-cluster "" "command=k3d cluster delete ${CLUSTER}"
  k3d cluster delete "$CLUSTER" 2>/dev/null || true
  flow_step_end delete-cluster ok
  ok "Cluster '${CLUSTER}' deleted"
else
  log "Cluster '${CLUSTER}' does not exist — skipping delete"
  flow_step_end delete-cluster skipped "detail=cluster ${CLUSTER} does not exist"
fi

log "Cleaning generated files…"
# The event log lives in generated/, so the run is closed before it is removed.
flow_step_start clean-generated "" "command=rm -rf generated"
flow_step_end clean-generated ok "detail=removing generated/, including this event log"
flow_run_close ok
rm -rf "${REPO_ROOT}/generated"
ok "Teardown complete"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
