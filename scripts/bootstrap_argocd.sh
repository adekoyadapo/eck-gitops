#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_stage argocd-app

if [[ ! -f "${REPO_ROOT}/generated/gitea.env" ]]; then
  die "generated/gitea.env not found. Ensure Gitea is installed and repo is created."
fi

# shellcheck source=/dev/null
source "${REPO_ROOT}/generated/gitea.env"

: "${GITOPS_REPO_URL:?GITOPS_REPO_URL must be set in gitea.env}"

export RUN_ID="${RUN_ID:-bootstrap}"
export ARGOCD_APP_NAME="${ARGOCD_APP_NAME:-eck-gitops}"
export TARGET_REVISION="${TARGET_REVISION:-main}"
export STACK_NAMESPACE="${STACK_NAMESPACE:-elastic-stack}"
export HOST_IP_DASHED="${HOST_IP_DASHED:-$(detect_host_ip)}"
HOST_IP_DASHED="${HOST_IP_DASHED//./-}"
export GITOPS_REPO_URL

ARGOCD_BIN="${ARGOCD_BIN:-argocd}"
GENERATED_APP="${REPO_ROOT}/generated/argocd-application.yaml"
TPL="${REPO_ROOT}/argocd/application.yaml.tpl"
PROJECT="${REPO_ROOT}/argocd/project.yaml"

sed_escape_replacement() {
  printf '%s' "$1" | sed 's/[&|\\]/\\&/g'
}

mkdir -p "${REPO_ROOT}/generated"

log "Applying Argo CD AppProject from ${PROJECT}…"
kctl apply -f "${PROJECT}"

log "Rendering Application manifest (GITOPS_REPO_URL, RUN_ID=${RUN_ID}, revision=${TARGET_REVISION})…"
ARGOCD_APP_NAME_ESC="$(sed_escape_replacement "$ARGOCD_APP_NAME")"
TARGET_REVISION_ESC="$(sed_escape_replacement "$TARGET_REVISION")"
STACK_NAMESPACE_ESC="$(sed_escape_replacement "$STACK_NAMESPACE")"
HOST_IP_DASHED_ESC="$(sed_escape_replacement "$HOST_IP_DASHED")"
if command -v envsubst &>/dev/null; then
  envsubst "\${GITOPS_REPO_URL}" < "${TPL}" | sed \
    -e "s|\${ARGOCD_APP_NAME:-eck-gitops}|${ARGOCD_APP_NAME_ESC}|g" \
    -e "s|\${TARGET_REVISION:-main}|${TARGET_REVISION_ESC}|g" \
    -e "s|\${STACK_NAMESPACE:-default}|${STACK_NAMESPACE_ESC}|g" \
    -e "s|\${HOST_IP_DASHED:-127-0-0-1}|${HOST_IP_DASHED_ESC}|g" \
    > "${GENERATED_APP}"
else
  GITOPS_REPO_URL_ESC="$(sed_escape_replacement "$GITOPS_REPO_URL")"
  sed \
    -e "s|\${GITOPS_REPO_URL}|${GITOPS_REPO_URL_ESC}|g" \
    -e "s|\${ARGOCD_APP_NAME:-eck-gitops}|${ARGOCD_APP_NAME_ESC}|g" \
    -e "s|\${TARGET_REVISION:-main}|${TARGET_REVISION_ESC}|g" \
    -e "s|\${STACK_NAMESPACE:-default}|${STACK_NAMESPACE_ESC}|g" \
    -e "s|\${HOST_IP_DASHED:-127-0-0-1}|${HOST_IP_DASHED_ESC}|g" \
    > "${GENERATED_APP}" < "${TPL}"
fi

if grep -q "\\\${" "${GENERATED_APP}"; then
  die "Rendered application still contains unresolved placeholders — check ${GENERATED_APP}"
fi

if grep -qE 'automated:|selfHeal:' "${GENERATED_APP}"; then
  die "Refusing to apply Application with automated syncPolicy"
fi

log "Applying Argo CD Application ${ARGOCD_APP_NAME}…"
kctl apply -f "${GENERATED_APP}"
ok "AppProject and Application applied (manual sync only)"

if ! command -v "${ARGOCD_BIN}" >/dev/null 2>&1; then
  if [[ -x "${REPO_ROOT}/generated/bin/argocd" ]]; then
    ARGOCD_BIN="${REPO_ROOT}/generated/bin/argocd"
  else
    warn "Argo CD CLI not on PATH — skipping manual sync. Run: make tools-argocd argocd-login, then: argocd app sync ${ARGOCD_APP_NAME}"
    exit 0
  fi
fi

export ARGOCD_BIN
bash "${SCRIPT_DIR}/argocd_login.sh"

log "Manual sync: ${ARGOCD_APP_NAME} @ ${TARGET_REVISION}…"
"${ARGOCD_BIN}" app sync "${ARGOCD_APP_NAME}" --revision "${TARGET_REVISION}"
"${ARGOCD_BIN}" app wait "${ARGOCD_APP_NAME}" --health
ok "Bootstrap sync completed for ${ARGOCD_APP_NAME} (${TARGET_REVISION})"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
