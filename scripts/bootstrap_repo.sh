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

# Guard required environment variables
: "${GITHUB_TOKEN:?GITHUB_TOKEN must be set to configure Argo CD repository credentials}"
: "${REPO_URL:?REPO_URL or GITHUB_REPO_URL must be set (e.g. https://github.com/org/eck-gitops)}"

SECRET_NAME="${ARGOCD_REPO_SECRET_NAME:-repo-eck-gitops}"
ARGOCD_NAMESPACE="${ARGOCD_NAMESPACE:-argocd}"
GITHUB_USER="${GITHUB_USER:-git}"

if [[ "$GITHUB_TOKEN" == replace-with-* ]]; then
  die "GITHUB_TOKEN still contains the .env.example placeholder"
fi

log "Configuring Argo CD repository Secret '${SECRET_NAME}' in namespace '${ARGOCD_NAMESPACE}' for '${REPO_URL}'…"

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

cat <<EOF | "${KUBECTL_CMD[@]}" apply -f -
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
  url: "${REPO_URL}"
  password: "${GITHUB_TOKEN}"
  username: "${GITHUB_USER}"
EOF

ok "Argo CD repository Secret '${SECRET_NAME}' created/updated successfully (token never persisted to disk)"
