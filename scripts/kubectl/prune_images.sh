#!/usr/bin/env bash
# Remove container images no pod uses from the k3d nodes of eck-kubectl.
#
# Every upgrade pulls one more Elasticsearch and Kibana image onto the nodes,
# and all k3d nodes share the Docker disk. The kubelet removes unused images
# by itself, but only once the disk is 85 % full, which is also where
# Elasticsearch stops assigning replicas (the low disk watermark). This does
# the same clean-up earlier. It touches images only, never a Kubernetes object.
#
# The search-demo image is not in a registry, and it is unused on every node
# that does not run the app pod. It is imported again at the end so the pod
# can start on any node.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

kc_require_cluster

node_disk() {
  docker exec "$1" df -P / 2>/dev/null | awk 'NR == 2 {print $5}'
}

node_images() {
  docker exec "$1" crictl images -q 2>/dev/null | grep -c . || true
}

removed_total=0
before=""
after=""
for node in $(kctl get nodes -o jsonpath='{.items[*].metadata.name}'); do
  count_before="$(node_images "${node}")"
  before="${before:-$(node_disk "${node}")}"
  docker exec "${node}" crictl rmi --prune >/dev/null 2>&1 ||
    warn "Could not prune images on ${node}"
  count_after="$(node_images "${node}")"
  removed=$((count_before - count_after))
  removed_total=$((removed_total + removed))
  after="$(node_disk "${node}")"
  ok "${node}: ${removed} unused image(s) removed, ${count_after} left"
done

if docker image inspect "${APP_IMAGE}" >/dev/null 2>&1; then
  k3d image import "${APP_IMAGE}" -c "${CLUSTER_NAME}" >/dev/null
  after="$(node_disk "${node}")"
  ok "${APP_IMAGE} imported into every node again"
fi

kc_step_detail "Removed ${removed_total} unused image(s) from the nodes of ${CLUSTER_NAME}; node disk ${before:-?} → ${after:-?} full"
