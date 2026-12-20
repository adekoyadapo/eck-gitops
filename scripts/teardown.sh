#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

CLUSTER="${CLUSTER_NAME:-eck-gitops}"

FORCE=0
for arg in "$@"; do
  if [[ "$arg" == "--force" || "$arg" == "-f" ]]; then
    FORCE=1
  fi
done

if [[ "$FORCE" -ne 1 && -t 0 ]]; then
  warn "This will destroy the k3d cluster '${CLUSTER}', delete all scratch/* branches, and clean up generated files."
  read -r -p "Continue? [y/N] " confirm
  [[ "${confirm:-N}" =~ ^[Yy]$ ]] || { log "Aborted."; exit 0; }
fi

# Scratch branches go first: the Gitea remote lives inside the cluster and its
# credentials live in generated/, and both are removed below.
if [[ "${KEEP_SCRATCH:-0}" == "1" ]]; then
  log "KEEP_SCRATCH=1 — leaving scratch branches in place"
else
  bash "${SCRIPT_DIR}/clean_scratch.sh" --all ||
    warn "Scratch branch cleanup was incomplete — continuing teardown"
fi

if k3d cluster get "$CLUSTER" >/dev/null 2>&1; then
  log "Deleting k3d cluster: ${CLUSTER}…"
  k3d cluster delete "$CLUSTER" 2>/dev/null || true
  ok "Cluster '${CLUSTER}' deleted"
else
  log "Cluster '${CLUSTER}' does not exist — skipping delete"
fi

log "Cleaning generated files…"
rm -rf "${REPO_ROOT}/generated"
ok "Teardown complete"
