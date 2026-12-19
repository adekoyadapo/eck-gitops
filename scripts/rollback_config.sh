#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

log "Starting rollback-config..."

CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
if [[ "${CURRENT_BRANCH}" == "main" ]]; then
  die "Cannot rollback config on 'main' branch. Must be on a scratch branch."
fi

if [[ "${CURRENT_BRANCH}" != scratch/* ]]; then
  warn "Current branch is '${CURRENT_BRANCH}', not matching 'scratch/*'. Proceeding cautiously."
fi

log "Reverting last commit on ${CURRENT_BRANCH}..."
git revert --no-edit HEAD || die "Failed to revert commit. Manual intervention required."

log "Pushing reverted commit to gitea..."
if git remote get-url gitea >/dev/null 2>&1; then
  git push gitea "${CURRENT_BRANCH}" || die "Failed to push rollback to gitea"
  ok "Pushed rollback to gitea"
else
  warn "Remote 'gitea' not configured; committed locally without remote push"
fi

RUN_ID="${CURRENT_BRANCH#scratch/}"
log "Triggering Argo CD manual sync for rollback..."
bash "${SCRIPT_DIR}/upgrade_sync.sh" "${RUN_ID}" || die "Failed to sync rollback"

ok "Config rollback complete!"
