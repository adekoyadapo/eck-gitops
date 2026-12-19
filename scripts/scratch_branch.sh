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

# Ensure we are inside the git repository
cd "${REPO_ROOT}"
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "Not in a git repository"

# Default RUN_ID to current timestamp if not provided
RUN_ID="${1:-${RUN_ID:-$(date +%Y%m%d-%H%M%S)}}"
: "${RUN_ID:?RUN_ID must be set}"

# Safety check: RUN_ID must never be main
if [[ "${RUN_ID}" == "main" || "${RUN_ID}" == *"main"* ]]; then
  die "RUN_ID cannot be 'main' (refusing to touch main as scratch branch)"
fi

SCRATCH_BRANCH="scratch/${RUN_ID}"

log "Creating scratch branch '${SCRATCH_BRANCH}'…"

# Determine base reference (explicit current desired revision, local main,
# gitea/main, or HEAD as fallback).
if [[ -n "${SCRATCH_BASE_REF:-}" ]]; then
  git rev-parse --verify "${SCRATCH_BASE_REF}^{commit}" >/dev/null 2>&1 ||
    die "Scratch base ref does not exist: ${SCRATCH_BASE_REF}"
  BASE_REF="${SCRATCH_BASE_REF}"
elif git show-ref --verify --quiet refs/heads/main; then
  BASE_REF="main"
elif git show-ref --verify --quiet refs/remotes/gitea/main; then
  BASE_REF="gitea/main"
else
  BASE_REF="HEAD"
fi

log "Using scratch base ref '${BASE_REF}'"

if git show-ref --verify --quiet "refs/heads/${SCRATCH_BRANCH}"; then
  log "Branch '${SCRATCH_BRANCH}' already exists locally; checking it out…"
  git checkout "${SCRATCH_BRANCH}"
else
  git checkout -b "${SCRATCH_BRANCH}" "${BASE_REF}"
fi

ok "Checked out '${SCRATCH_BRANCH}'"

# Push scratch branch to remote without force-push
if git remote get-url gitea >/dev/null 2>&1; then
  log "Pushing '${SCRATCH_BRANCH}' to gitea…"
  git push -u gitea "${SCRATCH_BRANCH}"
  ok "Pushed '${SCRATCH_BRANCH}' to gitea"
else
  warn "Remote 'gitea' not configured; skipping remote push"
fi

ok "Scratch branch ready: ${SCRATCH_BRANCH}"
echo "${SCRATCH_BRANCH}"
