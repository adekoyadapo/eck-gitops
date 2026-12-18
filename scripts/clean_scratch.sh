#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ -f "${SCRIPT_DIR}/common.sh" ]]; then
  # shellcheck source=/dev/null
  source "${SCRIPT_DIR}/common.sh"
else
  log()  { echo "[$(date +%H:%M:%S)] $*"; }
  ok()   { echo "[$(date +%H:%M:%S)] ✓ $*"; }
  warn() { echo "[$(date +%H:%M:%S)] ⚠ $*" >&2; }
  die()  { echo "[$(date +%H:%M:%S)] ✗ $*" >&2; exit 1; }
fi

cd "${REPO_ROOT}"
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "Not in a git repository"

# Read RUN_ID from argument or env var
RUN_ID="${1:-${RUN_ID:-}}"
: "${RUN_ID:?RUN_ID must be set (via env RUN_ID or first argument)}"

# Strip optional "scratch/" prefix if provided
RUN_ID="${RUN_ID#scratch/}"

# Guard: Refuse to touch main for destructive operations
if [[ -z "${RUN_ID}" || "${RUN_ID}" == "main" || "${RUN_ID}" == *"main"* ]]; then
  die "Refusing destructive operation: RUN_ID cannot be empty or 'main'!"
fi

SCRATCH_BRANCH="scratch/${RUN_ID}"

if [[ "${SCRATCH_BRANCH}" == "main" || "${SCRATCH_BRANCH}" == "scratch/" ]]; then
  die "Refusing destructive operation on invalid branch '${SCRATCH_BRANCH}'!"
fi

log "Cleaning up scratch branch '${SCRATCH_BRANCH}'…"

# If currently checked out on the scratch branch to delete, switch away before deletion
CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
if [[ "${CURRENT_BRANCH}" == "${SCRATCH_BRANCH}" ]]; then
  log "Currently on '${SCRATCH_BRANCH}'. Switching away before deletion…"
  if git checkout main 2>/dev/null; then
    ok "Switched to 'main'"
  elif git checkout - 2>/dev/null; then
    ok "Switched to previous branch"
  else
    git checkout --detach HEAD 2>/dev/null || die "Failed to switch away from '${SCRATCH_BRANCH}'"
    ok "Detached HEAD to allow branch deletion"
  fi
fi

# Delete local branch
if git show-ref --verify --quiet "refs/heads/${SCRATCH_BRANCH}"; then
  log "Deleting local branch '${SCRATCH_BRANCH}'…"
  git branch -D "${SCRATCH_BRANCH}"
  ok "Deleted local branch '${SCRATCH_BRANCH}'"
else
  warn "Local branch '${SCRATCH_BRANCH}' does not exist"
fi

# Delete remote branch without force
if git remote get-url origin >/dev/null 2>&1; then
  log "Checking remote branch '${SCRATCH_BRANCH}' on origin…"
  if [[ -n "$(git ls-remote --heads origin "${SCRATCH_BRANCH}" 2>/dev/null)" ]]; then
    log "Deleting remote branch '${SCRATCH_BRANCH}' on origin…"
    git push origin --delete "${SCRATCH_BRANCH}"
    ok "Deleted remote branch '${SCRATCH_BRANCH}' from origin"
  else
    warn "Remote branch '${SCRATCH_BRANCH}' does not exist on origin"
  fi
else
  warn "Remote 'origin' not configured; skipping remote branch deletion"
fi

ok "Clean scratch complete for '${SCRATCH_BRANCH}'"
