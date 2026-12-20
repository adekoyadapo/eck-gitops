#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_stage eck-operator

VER="${ECK_VERSION:-3.5.0}"
BASE="https://download.elastic.co/downloads/eck/${VER}"
CRD_FILE="${REPO_ROOT}/generated/eck-${VER}-crds.yaml"
OP_FILE="${REPO_ROOT}/generated/eck-${VER}-operator.yaml"

mkdir -p "${REPO_ROOT}/generated"

if [[ ! -f "$CRD_FILE" ]]; then
  log "Downloading ECK ${VER} CRDs…"
  curl -sSL "${BASE}/crds.yaml" -o "$CRD_FILE"
fi
if [[ ! -f "$OP_FILE" ]]; then
  log "Downloading ECK ${VER} operator…"
  curl -sSL "${BASE}/operator.yaml" -o "$OP_FILE"
fi

log "Applying CRDs…"
kctl apply -f "$CRD_FILE"

log "Waiting for CRDs to be Established…"
for crd in \
  elasticsearches.elasticsearch.k8s.elastic.co \
  kibanas.kibana.k8s.elastic.co \
  agents.agent.k8s.elastic.co; do
  retry 30 3 bash -c \
    "kubectl --context \"${KUBECONTEXT}\" \
     wait --for=condition=Established crd/${crd} --timeout=10s 2>/dev/null"
done
ok "CRDs established"

log "Applying ECK operator…"
kctl apply -f "$OP_FILE"

log "Waiting for ECK operator to be ready…"
retry 60 5 bash -c \
  "kubectl --context \"${KUBECONTEXT}\" -n elastic-system \
   rollout status statefulset/elastic-operator --timeout=10s"
ok "ECK operator ready"

log "Applying enterprise trial licence…"
kctl apply -f - <<'YAML'
apiVersion: v1
kind: Secret
metadata:
  name: eck-trial-licence
  namespace: elastic-system
  annotations:
    elastic.co/eula: accepted
  labels:
    license.k8s.elastic.co/type: enterprise_trial
data: {}
YAML
ok "Trial licence applied — CCR and advanced features enabled"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
