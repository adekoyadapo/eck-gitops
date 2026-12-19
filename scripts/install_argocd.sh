#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

ARGOCD_NAMESPACE="${ARGOCD_NAMESPACE:-argocd}"
ARGOCD_VERSION="${ARGOCD_VERSION:-v2.14.2}"
MANIFEST_URL="https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

if ! kctl get namespace "${ARGOCD_NAMESPACE}" &>/dev/null; then
  log "Creating namespace ${ARGOCD_NAMESPACE}…"
  kctl create namespace "${ARGOCD_NAMESPACE}"
fi

if kctl -n "${ARGOCD_NAMESPACE}" get deployment argocd-server &>/dev/null; then
  ok "Argo CD already installed in namespace ${ARGOCD_NAMESPACE} — skipping manifest apply"
else
  log "Installing Argo CD ${ARGOCD_VERSION} from official manifest…"
  # Upstream install.yaml omits metadata.namespace on namespaced kinds; target namespace explicitly.
  curl -fsSL "${MANIFEST_URL}" | kctl apply -n "${ARGOCD_NAMESPACE}" -f -
  ok "Argo CD manifest applied"
fi

log "Waiting for Argo CD core workloads to become available…"
for deploy in argocd-server argocd-repo-server argocd-applicationset-controller argocd-redis; do
  if kctl -n "${ARGOCD_NAMESPACE}" get deployment "${deploy}" &>/dev/null; then
    retry 60 5 kctl -n "${ARGOCD_NAMESPACE}" rollout status "deployment/${deploy}" --timeout=10s
  fi
done

if kctl -n "${ARGOCD_NAMESPACE}" get statefulset argocd-application-controller &>/dev/null; then
  retry 60 5 kctl -n "${ARGOCD_NAMESPACE}" rollout status statefulset/argocd-application-controller --timeout=10s
fi

ok "Argo CD ${ARGOCD_VERSION} is ready (manual sync only — no automated syncPolicy configured by this repo)"