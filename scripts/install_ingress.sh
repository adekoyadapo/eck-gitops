#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_stage ingress

VER="${INGRESS_NGINX_VERSION:-1.12.0}"
MANIFEST="https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v${VER}/deploy/static/provider/cloud/deploy.yaml"

log "Installing ingress-nginx v${VER}…"
curl -sSL "$MANIFEST" | kctl apply -f -

log "Waiting for ingress-nginx controller Deployment…"
retry 60 5 bash -c \
  "kubectl --context \"k3d-${CLUSTER_NAME:-eck-gitops}\" -n ingress-nginx \
   rollout status deployment/ingress-nginx-controller --timeout=10s"
ok "ingress-nginx ready"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
