#!/usr/bin/env bash
# Tear the Helm path down: delete the k3d cluster eck-helm and generated/helm/.
# Touches nothing else: no git branches, no other cluster, no other generated state.
#
#   teardown.sh [--force]   --force (or FORCE=1) skips the confirmation prompt
#
# Without --force it asks first. When there is no terminal to ask on (a pipe,
# CI, an agent) it refuses and changes nothing.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

FORCE="${FORCE:-0}"
for arg in "$@"; do
  if [[ "${arg}" == "--force" || "${arg}" == "-f" ]]; then
    FORCE=1
  fi
done

if [[ "${FORCE}" != "1" ]]; then
  if [[ ! -t 0 ]]; then
    die "make helm-teardown destroys the k3d cluster '${CLUSTER_NAME}' and deletes generated/helm/. There is no terminal to confirm on — rerun with FORCE=1. Nothing was changed."
  fi
  warn "This will destroy the k3d cluster '${CLUSTER_NAME}' and delete generated/helm/."
  read -r -p "Continue? [y/N] " confirm
  [[ "${confirm:-N}" =~ ^[Yy]$ ]] || {
    log "Aborted."
    exit 0
  }
fi

PLAN="$(jq -nc --arg cluster "${CLUSTER_NAME}" '[
  {id: "cluster-delete", title: "Delete k3d cluster \($cluster)", actor: "make", target: $cluster,
   explain: "Removes the whole k3d cluster with every Helm release, pod and volume in it. The GitOps cluster and git branches are not touched."},
  {id: "cleanup", title: "Remove generated/helm", actor: "make",
   explain: "Deletes the local state of the Helm path: runtime.env, generated values, certificates, credentials and cached chart archives."}
]')"
flow_run_start helm teardown "Tear down Helm path" "plan=${PLAN}" "command=make helm-teardown"

flow_step_start cluster-delete "Delete k3d cluster ${CLUSTER_NAME}" actor=make "target=${CLUSTER_NAME}" \
  "command=k3d cluster delete ${CLUSTER_NAME}"
if helm_cluster_exists; then
  log "Deleting k3d cluster: ${CLUSTER_NAME}…"
  if k3d cluster delete "${CLUSTER_NAME}"; then
    ok "Cluster '${CLUSTER_NAME}' deleted"
    flow_step_end cluster-delete ok "detail=k3d cluster ${CLUSTER_NAME} deleted"
  else
    flow_step_end cluster-delete failed "detail=k3d cluster delete ${CLUSTER_NAME} failed"
    flow_step_end cleanup skipped "detail=cluster delete failed"
    flow_run_end failed
    die "Could not delete k3d cluster '${CLUSTER_NAME}'"
  fi
else
  log "Cluster '${CLUSTER_NAME}' does not exist — skipping delete"
  flow_step_end cluster-delete skipped "detail=k3d cluster ${CLUSTER_NAME} did not exist"
fi

flow_step_start cleanup "Remove generated/helm" actor=make "command=rm -rf generated/helm"
log "Cleaning generated/helm/…"
rm -rf "${HELM_GEN_DIR}"
flow_step_end cleanup ok "detail=generated/helm removed"
flow_run_end ok
ok "Helm path teardown complete"
