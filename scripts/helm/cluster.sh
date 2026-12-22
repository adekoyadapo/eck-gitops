#!/usr/bin/env bash
# Create the k3d cluster eck-helm (idempotent) and wait until it can run workloads.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

K3D_CONFIG="${HELM_DIR}/k3d-cluster.yaml"

for other in "${GITOPS_CLUSTER_NAME}" eck-gitops; do
  if [[ "${other}" != "${CLUSTER_NAME}" ]] && k3d cluster get "${other}" >/dev/null 2>&1; then
    die "k3d cluster '${other}' (GitOps path) exists and holds host ports 80/443 — run 'make teardown' first"
  fi
done

if k3d cluster get eck-kubectl >/dev/null 2>&1; then
  die "k3d cluster 'eck-kubectl' (kubectl path) exists and holds host ports 80/443 — run 'make kubectl-teardown' first"
fi

created="already existed"
if helm_cluster_exists; then
  ok "k3d cluster '${CLUSTER_NAME}' already exists — skipping creation"
  running="$(k3d cluster list "${CLUSTER_NAME}" -o json 2>/dev/null | jq -r '.[0].serversRunning // 0')"
  if [[ "${running}" == "0" ]]; then
    log "Cluster '${CLUSTER_NAME}' is stopped — starting it…"
    k3d cluster start "${CLUSTER_NAME}"
    created="restarted"
  fi
else
  log "Creating k3d cluster '${CLUSTER_NAME}' (1 server, 3 agents)…"
  k3d cluster create --config "${K3D_CONFIG}"
  created="created"
  ok "k3d cluster '${CLUSTER_NAME}' created"
fi

# The context must exist in the default kubeconfig without becoming current.
if ! kubectl config get-contexts "${KUBECONTEXT}" >/dev/null 2>&1; then
  log "Adding context ${KUBECONTEXT} to the default kubeconfig (current context unchanged)…"
  k3d kubeconfig merge "${CLUSTER_NAME}" --kubeconfig-merge-default \
    --kubeconfig-switch-context=false >/dev/null
fi

nodes_ready() {
  local total
  total="$(kctl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  [[ "${total}" -ge 4 ]] &&
    kctl wait --for=condition=Ready nodes --all --timeout=10s >/dev/null 2>&1
}

log "Waiting for cluster nodes to be Ready…"
retry 30 5 nodes_ready
ok "All nodes Ready"

log "Waiting for CoreDNS and the local-path provisioner…"
for deploy in coredns local-path-provisioner; do
  retry 30 5 kctl -n kube-system rollout status "deployment/${deploy}" --timeout=10s >/dev/null
done
ok "Cluster services ready"

kctl get nodes
helm_step_detail "k3d cluster ${CLUSTER_NAME} ${created}: $(kctl get nodes --no-headers | wc -l | tr -d ' ') nodes Ready, context ${KUBECONTEXT}"
