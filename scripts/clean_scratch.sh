#!/usr/bin/env bash
# Delete disposable scratch branches locally and on the gitea remote.
#
#   clean_scratch.sh <RUN_ID>   delete scratch/<RUN_ID>
#   clean_scratch.sh --all      delete every scratch/* branch (used by teardown)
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

REMOTE="${SCRATCH_REMOTE:-gitea}"

# If HEAD is on the branch about to be deleted, move off it first.
switch_away_from() {
  local branch="$1" current
  current="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  [[ "${current}" == "${branch}" ]] || return 0
  log "Currently on '${branch}'. Switching away before deletion…"
  if git checkout main 2>/dev/null; then
    ok "Switched to 'main'"
  elif git checkout - 2>/dev/null; then
    ok "Switched to previous branch"
  elif git checkout --detach HEAD 2>/dev/null; then
    ok "Detached HEAD to allow branch deletion"
  else
    return 1
  fi
}

# ── --all: every scratch/* branch, local and remote ─────────────────────────
clean_all() {
  local failures=0 deleted=0 branch ref remote_branches="" remote_count=0

  log "Cleaning up all scratch branches…"

  # Remote first: the in-cluster Gitea disappears with the k3d cluster, so
  # this must run before teardown deletes it. Unreachable is not an error.
  if git remote get-url "${REMOTE}" >/dev/null 2>&1; then
    export GIT_TERMINAL_PROMPT=0
    if [[ -z "${GIT_ASKPASS:-}" && -x "${REPO_ROOT}/generated/gitea-git-askpass.sh" ]]; then
      export GIT_ASKPASS="${REPO_ROOT}/generated/gitea-git-askpass.sh"
    fi
    if remote_branches="$(git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=10 \
        ls-remote --heads "${REMOTE}" 'refs/heads/scratch/*' 2>/dev/null)"; then
      remote_branches="$(printf '%s\n' "${remote_branches}" | awk 'NF {sub("^refs/heads/", "", $2); print $2}')"
      if [[ -n "${remote_branches}" ]]; then
        remote_count="$(printf '%s\n' "${remote_branches}" | wc -l | tr -d ' ')"
        log "Deleting ${remote_count} scratch branch(es) on ${REMOTE}…"
        # shellcheck disable=SC2086
        if git push "${REMOTE}" --delete ${remote_branches}; then
          ok "Deleted ${remote_count} scratch branch(es) from ${REMOTE}"
        else
          warn "Could not delete some scratch branches on ${REMOTE}"
          failures=$((failures + 1))
        fi
      else
        log "No scratch branches on ${REMOTE}"
      fi
    else
      warn "Remote '${REMOTE}' is not reachable; skipping remote deletion"
    fi

    # Drop remote-tracking refs that still point at scratch branches.
    while IFS= read -r ref; do
      [[ -n "${ref}" ]] || continue
      git update-ref -d "${ref}" && deleted=$((deleted + 1))
    done < <(git for-each-ref --format='%(refname)' "refs/remotes/${REMOTE}/scratch/")
    [[ "${deleted}" -eq 0 ]] || ok "Removed ${deleted} stale ${REMOTE}/scratch/* tracking ref(s)"
  else
    warn "Remote '${REMOTE}' not configured; skipping remote branch deletion"
  fi

  deleted=0
  while IFS= read -r branch; do
    [[ -n "${branch}" ]] || continue
    if ! switch_away_from "${branch}"; then
      warn "Could not switch away from '${branch}' (uncommitted changes?); leaving it"
      failures=$((failures + 1))
      continue
    fi
    if git branch -D "${branch}" >/dev/null 2>&1; then
      deleted=$((deleted + 1))
    else
      warn "Could not delete local branch '${branch}' (checked out in another worktree?)"
      failures=$((failures + 1))
    fi
  done < <(git for-each-ref --format='%(refname:short)' refs/heads/scratch/)

  if [[ "${deleted}" -gt 0 ]]; then
    ok "Deleted ${deleted} local scratch branch(es)"
  else
    log "No local scratch branches deleted"
  fi

  [[ "${failures}" -eq 0 ]] || die "Scratch cleanup finished with ${failures} problem(s)"
  ok "Clean scratch complete (all scratch/* branches)"
}

if [[ "${1:-}" == "--all" ]]; then
  clean_all
  exit 0
fi

# ── Single RUN_ID ───────────────────────────────────────────────────────────

# Read RUN_ID from argument or env var
RUN_ID="${1:-${RUN_ID:-}}"
: "${RUN_ID:?RUN_ID must be set (via env RUN_ID or first argument), or pass --all}"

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

switch_away_from "${SCRATCH_BRANCH}" || die "Failed to switch away from '${SCRATCH_BRANCH}'"

# Delete local branch
if git show-ref --verify --quiet "refs/heads/${SCRATCH_BRANCH}"; then
  log "Deleting local branch '${SCRATCH_BRANCH}'…"
  git branch -D "${SCRATCH_BRANCH}"
  ok "Deleted local branch '${SCRATCH_BRANCH}'"
else
  warn "Local branch '${SCRATCH_BRANCH}' does not exist"
fi

# Delete remote branch without force
if git remote get-url "${REMOTE}" >/dev/null 2>&1; then
  log "Checking remote branch '${SCRATCH_BRANCH}' on ${REMOTE}…"
  if [[ -n "$(git ls-remote --heads "${REMOTE}" "${SCRATCH_BRANCH}" 2>/dev/null)" ]]; then
    log "Deleting remote branch '${SCRATCH_BRANCH}' on ${REMOTE}…"
    git push "${REMOTE}" --delete "${SCRATCH_BRANCH}"
    ok "Deleted remote branch '${SCRATCH_BRANCH}' from ${REMOTE}"
  else
    warn "Remote branch '${SCRATCH_BRANCH}' does not exist on ${REMOTE}"
  fi
else
  warn "Remote '${REMOTE}' not configured; skipping remote branch deletion"
fi

ok "Clean scratch complete for '${SCRATCH_BRANCH}'"
