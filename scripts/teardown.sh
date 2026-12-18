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
  warn "This will destroy the k3d cluster '${CLUSTER}' and clean up generated files."
  read -r -p "Continue? [y/N] " confirm
  [[ "${confirm:-N}" =~ ^[Yy]$ ]] || { log "Aborted."; exit 0; }
fi

cluster_list=$(k3d cluster list 2>/dev/null || true)
if echo "$cluster_list" | grep -E "^${CLUSTER}([[:space:]]|$)" >/dev/null; then
  log "Deleting k3d cluster: ${CLUSTER}…"
  k3d cluster delete "$CLUSTER" 2>/dev/null || true
  ok "Cluster '${CLUSTER}' deleted"
else
  log "Cluster '${CLUSTER}' does not exist — skipping delete"
fi

log "Cleaning generated files…"
rm -rf "${REPO_ROOT}/generated"
ok "Teardown complete"
