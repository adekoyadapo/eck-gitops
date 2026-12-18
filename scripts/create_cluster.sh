#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

CLUSTER="${CLUSTER_NAME:-eck-gitops}"

mkdir -p "${REPO_ROOT}/generated"
if command -v envsubst &>/dev/null; then
  # shellcheck disable=SC2016
  envsubst '${CLUSTER_NAME}' < "${REPO_ROOT}/manifests/k3d-sandbox.yaml.tpl" > "${REPO_ROOT}/generated/k3d-sandbox.yaml"
else
  sed "s/\${CLUSTER_NAME}/${CLUSTER}/g" "${REPO_ROOT}/manifests/k3d-sandbox.yaml.tpl" > "${REPO_ROOT}/generated/k3d-sandbox.yaml"
fi

if [[ "${1:-}" == "--render-only" ]]; then
  ok "Rendered generated/k3d-sandbox.yaml"
  exit 0
fi

cluster_list=$(k3d cluster list 2>/dev/null || true)
if echo "$cluster_list" | grep -E "^${CLUSTER}([[:space:]]|$)" >/dev/null; then
  ok "k3d cluster '${CLUSTER}' already exists — skipping creation"
else
  log "Creating k3d cluster: ${CLUSTER}…"
  k3d cluster create --config "${REPO_ROOT}/generated/k3d-sandbox.yaml"
  ok "k3d cluster '${CLUSTER}' created"
fi

log "Waiting for cluster nodes to be Ready…"
kctl wait --for=condition=Ready nodes --all --timeout=120s
ok "All nodes Ready"

log "Ensuring required namespaces exist (idempotent)…"
for ns in elastic-system elastic-stack argocd minio ingress-nginx; do
  kctl create namespace "$ns" --dry-run=client -o yaml | kctl apply -f -
done
ok "Namespaces verified: elastic-system, elastic-stack, argocd, minio, ingress-nginx"
