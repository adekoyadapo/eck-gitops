#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC2034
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

# RUN_ID from argument or env
RUN_ID="${1:-${RUN_ID:-}}"
: "${RUN_ID:?RUN_ID must be set (via env RUN_ID or first argument)}"
RUN_ID="${RUN_ID#scratch/}"

REVISION="scratch/${RUN_ID}"
APP_NAME="${ARGOCD_APP_NAME:-eck-gitops}"
ARGOCD_BIN="${ARGOCD_BIN:-argocd}"

if ! command -v "${ARGOCD_BIN}" >/dev/null 2>&1; then
  if [[ -x "${REPO_ROOT}/generated/bin/argocd" ]]; then
    ARGOCD_BIN="${REPO_ROOT}/generated/bin/argocd"
  else
    die "Argo CD CLI ('${ARGOCD_BIN}') not found in PATH. Install it or run via 'make tools-argocd'."
  fi
fi

bash "${SCRIPT_DIR}/argocd_login.sh"

log "Setting target revision for '${APP_NAME}' to '${REVISION}'…"
"${ARGOCD_BIN}" app set "${APP_NAME}" --revision "${REVISION}"
ok "Argo CD application '${APP_NAME}' revision set to '${REVISION}'"

log "Executing MANUAL sync with prune for '${APP_NAME}'…"
sync_args=(app sync "${APP_NAME}" --prune)
if [[ -n "${ARGOCD_SYNC_TIMEOUT:-}" ]]; then
  sync_args+=(--timeout "${ARGOCD_SYNC_TIMEOUT}")
fi
"${ARGOCD_BIN}" "${sync_args[@]}"
ok "Argo CD application '${APP_NAME}' sync triggered"

log "Waiting for '${APP_NAME}' to complete sync and reach healthy state…"
wait_args=(app wait "${APP_NAME}" --sync --health)
if [[ -n "${ARGOCD_WAIT_TIMEOUT:-}" ]]; then
  wait_args+=(--timeout "${ARGOCD_WAIT_TIMEOUT}")
fi
"${ARGOCD_BIN}" "${wait_args[@]}"
ok "Argo CD application '${APP_NAME}' sync completed successfully"
