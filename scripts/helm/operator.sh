#!/usr/bin/env bash
# Install the ECK operator from the elastic/eck-operator chart (release elastic-operator).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

helm_require_cluster

chart="$(helm_chart_path "${ELASTIC_CHART_REPO}" eck-operator "${HELM_ECK_OPERATOR_CHART_VERSION}")"

log "Installing eck-operator chart ${HELM_ECK_OPERATOR_CHART_VERSION} (release ${OPERATOR_RELEASE}, namespace ${OPERATOR_NS})…"
helm_apply "${OPERATOR_RELEASE}" "${OPERATOR_NS}" "${chart}" \
  --values "${HELM_VALUES_DIR}/eck-operator.yaml" \
  --wait --timeout 5m

log "Waiting for the ECK CRDs to be Established…"
for crd in \
  elasticsearches.elasticsearch.k8s.elastic.co \
  kibanas.kibana.k8s.elastic.co; do
  retry 30 3 kctl wait --for=condition=Established "crd/${crd}" --timeout=10s >/dev/null
done
ok "CRDs established"

log "Waiting for the ECK operator…"
retry 60 5 kctl -n "${OPERATOR_NS}" rollout status statefulset/elastic-operator --timeout=10s

# Elasticsearch and Kibana resources are validated by the operator's webhook.
retry 30 2 helm_service_ready "${OPERATOR_NS}" elastic-operator-webhook

operator_image="$(kctl -n "${OPERATOR_NS}" get statefulset elastic-operator \
  -o jsonpath='{.spec.template.spec.containers[0].image}')"
helm_step_detail "ECK operator ready (${operator_image##*/}): $(helm_release_summary "${OPERATOR_RELEASE}" "${OPERATOR_NS}")"
