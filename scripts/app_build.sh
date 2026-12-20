#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_stage app-build

APP_IMAGE="${APP_IMAGE:-search-demo:local}"
APP_DIR="${REPO_ROOT}/app"

log "Building image ${APP_IMAGE} from ${APP_DIR}…"
docker build -t "$APP_IMAGE" "$APP_DIR"
ok "Docker image built: ${APP_IMAGE}"

if kctl cluster-info &>/dev/null 2>&1; then
  log "Importing ${APP_IMAGE} into k3d cluster ${CLUSTER_NAME}…"
  k3d image import "$APP_IMAGE" -c "$CLUSTER_NAME"
  ok "Image imported into k3d-${CLUSTER_NAME}"
else
  warn "kubectl context unavailable; skipped k3d image import"
fi

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
