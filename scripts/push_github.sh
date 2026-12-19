#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

cd "${REPO_ROOT}"
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "Not in a git repository"

REMOTE="${GITHUB_REMOTE:-github}"
if ! git remote get-url "${REMOTE}" >/dev/null 2>&1; then
  if [[ -n "${GITHUB_REPO_URL:-}" ]]; then
    log "Adding GitHub remote '${REMOTE}' from GITHUB_REPO_URL."
    git remote add "${REMOTE}" "${GITHUB_REPO_URL}"
  else
    die "GitHub remote '${REMOTE}' is not configured; set GITHUB_REPO_URL or add the remote first"
  fi
fi

CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
if [[ "${CURRENT_BRANCH}" != "main" ]]; then
  die "Refusing to mirror from '${CURRENT_BRANCH}'; checkout main before running push-github"
fi

if ! git diff --quiet || ! git diff --cached --quiet; then
  die "Working tree has uncommitted changes; commit or stash before mirroring"
fi

log "Mirroring main to GitHub remote '${REMOTE}' without force-push."
git push "${REMOTE}" main
ok "Pushed main to '${REMOTE}'."

if [[ -d docs/samples ]]; then
  ok "Committed docs/samples content is included in the main push."
else
  warn "docs/samples does not exist yet; no curated samples to mirror."
fi
