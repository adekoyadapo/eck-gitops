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

TARGET_VER="${TARGET_VERSION:-${ES_VERSION_TO:-}}"
: "${TARGET_VER:?TARGET_VERSION or ES_VERSION_TO must be set (e.g. 8.19.26)}"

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

CLUSTER="$(normalize_cluster "${CLUSTER:-es01}")"
export CLUSTER

FROM_VER="${ES_VERSION_FROM:-$(values_version "${CLUSTER}")}"
log "Bumping ${CLUSTER} version in ${VALUES_FILE} (${FROM_VER} -> ${TARGET_VER}) on branch ${CURRENT_BRANCH}…"

python3 "${REPO_ROOT}/scripts/version_catalog.py" bump-values "${VALUES_FILE}" "${CLUSTER}" "${TARGET_VER}" --hook-target-cluster "${CLUSTER}" >/dev/null

if git diff --quiet "${VALUES_FILE}"; then
  ok "No changes detected in ${VALUES_FILE}; ${CLUSTER} already set to ${TARGET_VER}"
  exit 0
fi

RUN_ID="${RUN_ID:-}"
if [[ -z "${RUN_ID}" && "${CURRENT_BRANCH}" == scratch/* ]]; then
  RUN_ID="${CURRENT_BRANCH#scratch/}"
fi

COMMIT_MSG="upgrade(${CLUSTER}): ${FROM_VER} -> ${TARGET_VER}"
if [[ -n "${RUN_ID}" ]]; then
  COMMIT_MSG="${COMMIT_MSG} (run ${RUN_ID})"
fi

git add "${VALUES_FILE}"
git commit -m "${COMMIT_MSG}"
ok "Committed version bump to ${TARGET_VER}: '${COMMIT_MSG}'"

# Push scratch branch to gitea without force-push
if git remote get-url gitea >/dev/null 2>&1; then
  log "Pushing ${CURRENT_BRANCH} to gitea…"
  git push -u gitea "${CURRENT_BRANCH}"
  ok "Pushed ${CURRENT_BRANCH} to gitea"
else
  warn "Remote 'gitea' not configured; committed locally without remote push"
fi

ok "Upgrade push complete for ${CURRENT_BRANCH}"
