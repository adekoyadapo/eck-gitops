#!/usr/bin/env bash
# Install ingress-nginx with `kubectl apply` of the upstream static manifest.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

kc_require_cluster
kc_gen_dirs

# The "cloud" variant creates the controller Service as a LoadBalancer: k3s'
# service load balancer publishes it on every node, and the k3d load balancer
# maps host ports 80/443 to it.
manifest="$(kc_fetch_manifest "${INGRESS_NGINX_MANIFEST_URL}" "ingress-nginx-${KUBECTL_INGRESS_NGINX_VERSION}.yaml")"

log "Installing ingress-nginx controller ${KUBECTL_INGRESS_NGINX_VERSION} (namespace ${INGRESS_NS})…"
kc_run apply -f "${manifest}" | sed 's/^/    /'

log "Waiting for the ingress-nginx controller…"
retry 60 5 kctl -n "${INGRESS_NS}" rollout status deployment/ingress-nginx-controller --timeout=10s

# The admission webhook must answer before any manifest creates an Ingress.
retry 30 2 kc_service_ready "${INGRESS_NS}" ingress-nginx-controller-admission

controller_image="$(kctl -n "${INGRESS_NS}" get deployment ingress-nginx-controller \
  -o jsonpath='{.spec.template.spec.containers[0].image}')"
controller_image="${controller_image%%@*}"
kc_step_detail "ingress-nginx ready (${controller_image##*/}), applied from ${manifest#"${REPO_ROOT}"/}"
