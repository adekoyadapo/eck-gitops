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

# Guard: ES_VERSION_TO must be set
: "${ES_VERSION_TO:?ES_VERSION_TO must be set (e.g. 9.6.0)}"

CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"

# Safety guard: refuse to run on main
if [[ "${CURRENT_BRANCH}" == "main" ]]; then
  die "Refusing to push upgrade directly to 'main'! You must be on a scratch branch (e.g. scratch/<RUN_ID>)."
fi

if [[ "${CURRENT_BRANCH}" != scratch/* ]]; then
  warn "Current branch is '${CURRENT_BRANCH}', not matching 'scratch/*'. Proceeding because it is not 'main'."
fi

VALUES_FILE="${REPO_ROOT}/charts/eck-stack/values.yaml"
if [[ ! -f "${VALUES_FILE}" ]]; then
  die "Values file not found at ${VALUES_FILE}"
fi

log "Bumping version in ${VALUES_FILE} to ${ES_VERSION_TO} on branch ${CURRENT_BRANCH}…"

ES_VERSION_FROM="${ES_VERSION_FROM:-}"
if [[ -n "${ES_VERSION_FROM}" ]]; then
  sed -i.bak "s/${ES_VERSION_FROM}/${ES_VERSION_TO}/g" "${VALUES_FILE}"
else
  # Update version fields (quoted or unquoted)
  sed -i.bak -E "s/(version:[[:space:]]*[\"']?)[0-9]+\.[0-9]+\.[0-9]+(-[^\"'[:space:]]*)?([\"']?)/\1${ES_VERSION_TO}\3/g" "${VALUES_FILE}"
fi
rm -f "${VALUES_FILE}.bak"

if git diff --quiet "${VALUES_FILE}"; then
  warn "No changes detected in ${VALUES_FILE} (already set to ${ES_VERSION_TO}?)"
fi

RUN_ID="${RUN_ID:-}"
if [[ -z "${RUN_ID}" && "${CURRENT_BRANCH}" == scratch/* ]]; then
  RUN_ID="${CURRENT_BRANCH#scratch/}"
fi

COMMIT_MSG="upgrade: stack ${ES_VERSION_FROM:-9.5.3} -> ${ES_VERSION_TO}"
if [[ -n "${RUN_ID}" ]]; then
  COMMIT_MSG="${COMMIT_MSG} (run ${RUN_ID})"
fi

git add "${VALUES_FILE}"
git commit -m "${COMMIT_MSG}"
ok "Committed version bump to ${ES_VERSION_TO}: '${COMMIT_MSG}'"

# Push scratch branch to origin without force-push
if git remote get-url origin >/dev/null 2>&1; then
  log "Pushing ${CURRENT_BRANCH} to origin…"
  git push -u origin "${CURRENT_BRANCH}"
  ok "Pushed ${CURRENT_BRANCH} to origin"
else
  warn "Remote 'origin' not configured; committed locally without remote push"
fi

ok "Upgrade push complete for ${CURRENT_BRANCH}"
