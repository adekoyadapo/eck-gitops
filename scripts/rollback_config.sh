#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"

log "Starting rollback-config..."

CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
if [[ "${CURRENT_BRANCH}" == "main" ]]; then
  die "Cannot rollback config on 'main' branch. Must be on a scratch branch."
fi

if [[ "${CURRENT_BRANCH}" != scratch/* ]]; then
  warn "Current branch is '${CURRENT_BRANCH}', not matching 'scratch/*'. Proceeding cautiously."
fi

# Flow events (docs/flow/CONTRACT.md): a run of its own, or part of a scenario.
flow_run_open gitops rollback "Roll back configuration on ${CURRENT_BRANCH}" \
  "command=make rollback-config" "plan=$(flow_gitops_plan_rollback_config)"
flow_run_guard
flow_step_start git-revert "" "command=git revert --no-edit HEAD"

log "Reverting last commit on ${CURRENT_BRANCH}..."
git revert --no-edit HEAD || die "Failed to revert commit. Manual intervention required."

log "Pushing reverted commit to gitea..."
if git remote get-url gitea >/dev/null 2>&1; then
  git push gitea "${CURRENT_BRANCH}" || die "Failed to push rollback to gitea"
  ok "Pushed rollback to gitea"
else
  warn "Remote 'gitea' not configured; committed locally without remote push"
fi
flow_step_end git-revert ok "detail=reverted the last commit on ${CURRENT_BRANCH}"

RUN_ID="${CURRENT_BRANCH#scratch/}"
log "Triggering Argo CD manual sync for rollback..."
flow_step_start rollback-sync "" "command=bash scripts/upgrade_sync.sh ${RUN_ID}"
bash "${SCRIPT_DIR}/upgrade_sync.sh" "${RUN_ID}" || die "Failed to sync rollback"
flow_step_end rollback-sync ok

ok "Config rollback complete!"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
