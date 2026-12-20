#!/usr/bin/env bash
# Install ingress-nginx from the official chart (release ingress-nginx).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

helm_require_cluster

chart="$(helm_chart_path "${INGRESS_NGINX_CHART_REPO}" ingress-nginx "${HELM_INGRESS_NGINX_CHART_VERSION}")"

log "Installing ingress-nginx chart ${HELM_INGRESS_NGINX_CHART_VERSION} (release ${INGRESS_RELEASE}, namespace ${INGRESS_NS})…"
helm_apply "${INGRESS_RELEASE}" "${INGRESS_NS}" "${chart}" \
  --values "${HELM_VALUES_DIR}/ingress-nginx.yaml" \
  --wait --timeout 5m

log "Waiting for the ingress-nginx controller…"
retry 30 5 kctl -n "${INGRESS_NS}" rollout status deployment/ingress-nginx-controller --timeout=10s

# The admission webhook must answer before any chart creates an Ingress.
retry 30 2 helm_service_ready "${INGRESS_NS}" ingress-nginx-controller-admission

helm_step_detail "ingress-nginx ready: $(helm_release_summary "${INGRESS_RELEASE}" "${INGRESS_NS}")"
