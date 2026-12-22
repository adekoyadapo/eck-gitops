#!/usr/bin/env bash
# Show the state of the kubectl path: workloads, the applied manifests,
# Elasticsearch and Kibana health, node versions and roles, pods and snapshots.
# Read-only.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

if ! kc_cluster_exists; then
  warn "k3d cluster '${CLUSTER_NAME}' does not exist — run: make kubectl-up"
  exit 0
fi
if ! kctl get --raw /readyz >/dev/null 2>&1; then
  warn "Kubernetes API for context '${KUBECONTEXT}' is not reachable (cluster stopped?) — run: make kubectl-cluster"
  exit 0
fi

section() { echo -e "\n${CYAN}── $* ──${RESET}"; }

section "Workloads (context ${KUBECONTEXT})"
kctl get deployments,statefulsets --all-namespaces --field-selector metadata.namespace!=kube-system 2>/dev/null || true

section "Applied stack manifests (make kubectl-upgrade-status shows where an upgrade stands)"
kc_stack_history 6

section "Elasticsearch and Kibana resources"
kctl -n "${STACK_NS}" get elasticsearch,kibana 2>/dev/null || warn "No Elasticsearch or Kibana resources yet"

section "Pods"
kctl -n "${STACK_NS}" get pods -o wide 2>/dev/null || true

if [[ -n "$(kc_es_password)" ]]; then
  section "Elasticsearch ${ES_URL}"
  es GET "/" 2>/dev/null | jq -r '"cluster \(.cluster_name)  version \(.version.number)"' 2>/dev/null ||
    warn "Elasticsearch is not reachable through ingress"
  es GET "/_cluster/health" 2>/dev/null |
    jq -r '"health \(.status)  nodes \(.number_of_nodes)  data nodes \(.number_of_data_nodes)  active shards \(.active_shards) (\(.active_shards_percent_as_number)%)  unassigned \(.unassigned_shards)"' 2>/dev/null || true

  section "Elasticsearch nodes (version and roles)"
  es GET "/_cat/nodes?v&h=name,node.role,master,version,heap.percent,ram.percent&s=name" 2>/dev/null || true

  section "Kibana ${KB_URL}"
  kb GET "/api/status" 2>/dev/null |
    jq -r '"status \(.status.overall.level)  version \(.version.number)"' 2>/dev/null ||
    warn "Kibana is not reachable through ingress"

  section "Snapshots (${SNAPSHOT_REPO})"
  es GET "/_cat/snapshots/${SNAPSHOT_REPO}?v&h=id,status,start_time,duration,indices,failed_shards&s=start_epoch" 2>/dev/null |
    tail -n 6 || true
else
  warn "Secret ${STACK_NS}/${ES_NAME}-es-elastic-user not found — the stack is not installed yet"
fi

section "search-demo ${APP_URL}"
if mode_json="$(curl -s --connect-timeout 5 --max-time 10 "${APP_URL}/mode" 2>/dev/null)" &&
  printf '%s' "${mode_json}" | jq -e '.mode' >/dev/null 2>&1; then
  printf '%s' "${mode_json}" | jq -r '"traffic mode \(.mode)"'
  kctl -n "${APP_NS}" get deploy search-demo 2>/dev/null || true
else
  warn "search-demo is not reachable through ingress"
fi
echo ""
