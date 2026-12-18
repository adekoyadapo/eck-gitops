#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

if command -v k9s &>/dev/null; then
  log "Launching k9s (context=${KUBECONTEXT})…"
  exec k9s --context "${KUBECONTEXT}"
fi

log "Watching pods, Elasticsearch, Kibana, and Argo CD Applications (context=${KUBECONTEXT})…"
exec kctl get pods,elasticsearch,kibana,applications.argoproj.io -A -w