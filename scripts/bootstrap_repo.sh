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

if [[ ! -f "${REPO_ROOT}/generated/gitea.env" ]]; then
  die "generated/gitea.env not found. Ensure Gitea is installed and repo is created."
fi

# shellcheck source=/dev/null
source "${REPO_ROOT}/generated/gitea.env"

# Guard required environment variables from gitea.env
: "${GITOPS_REPO_URL:?GITOPS_REPO_URL must be set in gitea.env}"
: "${GITEA_USER:?GITEA_USER must be set in gitea.env}"
: "${GITEA_PASSWORD:?GITEA_PASSWORD must be set in gitea.env}"

SECRET_NAME="${ARGOCD_REPO_SECRET_NAME:-repo-eck-gitops}"
ARGOCD_NAMESPACE="${ARGOCD_NAMESPACE:-argocd}"

log "Configuring Argo CD repository Secret '${SECRET_NAME}' in namespace '${ARGOCD_NAMESPACE}' for '${GITOPS_REPO_URL}'…"

# Apply directly via stdin — token is never written to disk or git repository
if type -t kctl >/dev/null 2>&1; then
  KUBECTL_CMD=(kctl)
else
  KUBECTL_CMD=(kubectl)
  if [[ -n "${KUBECONTEXT:-}" ]]; then
    KUBECTL_CMD+=(--context "${KUBECONTEXT}")
  elif [[ -n "${CLUSTER_NAME:-}" ]]; then
    KUBECTL_CMD+=(--context "k3d-${CLUSTER_NAME}")
  fi
fi

"${KUBECTL_CMD[@]}" create namespace "${ARGOCD_NAMESPACE}" --dry-run=client -o yaml | "${KUBECTL_CMD[@]}" apply -f -

cat <<YAML | "${KUBECTL_CMD[@]}" apply -f -
apiVersion: v1
kind: Secret
metadata:
  name: ${SECRET_NAME}
  namespace: ${ARGOCD_NAMESPACE}
  labels:
    argocd.argoproj.io/secret-type: repository
type: Opaque
stringData:
  type: git
  url: "${GITOPS_REPO_URL}"
  password: "${GITEA_PASSWORD}"
  username: "${GITEA_USER}"
YAML

ok "Argo CD repository Secret '${SECRET_NAME}' created/updated successfully (credentials never persisted to git)"
