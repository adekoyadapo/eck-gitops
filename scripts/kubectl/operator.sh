#!/usr/bin/env bash
# Install the ECK operator with `kubectl apply` of Elastic's two manifests:
# crds.yaml (the resource types) and operator.yaml (the operator itself).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

kc_require_cluster
kc_gen_dirs

crds="$(kc_fetch_manifest "${ECK_MANIFEST_BASE_URL}/crds.yaml" "eck-${KUBECTL_ECK_VERSION}-crds.yaml")"
operator="$(kc_fetch_manifest "${ECK_MANIFEST_BASE_URL}/operator.yaml" "eck-${KUBECTL_ECK_VERSION}-operator.yaml")"

log "Installing ECK ${KUBECTL_ECK_VERSION}: custom resource definitions…"
# Server-side apply: the CRDs are large, and a client-side apply would have to
# store each one a second time in an annotation, which has a size limit.
kc_run apply --server-side --force-conflicts -f "${crds}" | sed 's/^/    /'

log "Waiting for the ECK CRDs to be Established…"
for crd in \
  elasticsearches.elasticsearch.k8s.elastic.co \
  kibanas.kibana.k8s.elastic.co; do
  retry 30 3 kctl wait --for=condition=Established "crd/${crd}" --timeout=10s >/dev/null
done
ok "CRDs established"

log "Installing ECK ${KUBECTL_ECK_VERSION}: operator (namespace ${OPERATOR_NS})…"
kc_run apply -f "${operator}" | sed 's/^/    /'

log "Waiting for the ECK operator…"
retry 60 5 kctl -n "${OPERATOR_NS}" rollout status statefulset/elastic-operator --timeout=10s

# Elasticsearch and Kibana resources are validated by the operator's webhook.
retry 30 2 kc_service_ready "${OPERATOR_NS}" "${OPERATOR_WEBHOOK_SERVICE}"

operator_image="$(kctl -n "${OPERATOR_NS}" get statefulset elastic-operator \
  -o jsonpath='{.spec.template.spec.containers[0].image}')"
kc_step_detail "ECK operator ready (${operator_image##*/}), applied from generated/kubectl/vendor/eck-${KUBECTL_ECK_VERSION}-{crds,operator}.yaml"
