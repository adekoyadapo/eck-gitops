#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_stage argocd

ARGOCD_NAMESPACE="${ARGOCD_NAMESPACE:-argocd}"
ARGOCD_VERSION="${ARGOCD_VERSION:-v2.14.2}"
MANIFEST_URL="https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"
HOST_IP_DASHED="${HOST_IP_DASHED:-$(detect_host_ip)}"
HOST_IP_DASHED="${HOST_IP_DASHED//./-}"
ARGOCD_HOST="${ARGOCD_HOST:-argocd.${HOST_IP_DASHED}.sslip.io}"
ARGOCD_INGRESS="${REPO_ROOT}/generated/argocd-ingress.yaml"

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

mkdir -p "${REPO_ROOT}/generated"
if command -v envsubst >/dev/null 2>&1; then
  export ARGOCD_NAMESPACE ARGOCD_HOST
  # shellcheck disable=SC2016
  envsubst '${ARGOCD_NAMESPACE} ${ARGOCD_HOST}' \
    <"${REPO_ROOT}/manifests/argocd/ingress.yaml.tpl" >"${ARGOCD_INGRESS}"
else
  sed \
    -e "s|\${ARGOCD_NAMESPACE}|${ARGOCD_NAMESPACE}|g" \
    -e "s|\${ARGOCD_HOST}|${ARGOCD_HOST}|g" \
    "${REPO_ROOT}/manifests/argocd/ingress.yaml.tpl" >"${ARGOCD_INGRESS}"
fi
kctl apply -f "${ARGOCD_INGRESS}"

ok "Argo CD ${ARGOCD_VERSION} is ready at https://${ARGOCD_HOST} (manual sync only)"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
