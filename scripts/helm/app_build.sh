#!/usr/bin/env bash
# Build the search-demo image from app/ and import it into the eck-helm cluster.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

helm_require_cluster

log "Building image ${APP_IMAGE} from app/…"
docker build --quiet -t "${APP_IMAGE}" "${REPO_ROOT}/app" >/dev/null
image_id="$(docker image inspect --format '{{.Id}}' "${APP_IMAGE}")"
ok "Docker image built: ${APP_IMAGE} (${image_id:7:12})"

log "Importing ${APP_IMAGE} into k3d cluster ${CLUSTER_NAME}…"
k3d image import "${APP_IMAGE}" -c "${CLUSTER_NAME}" >/dev/null
helm_step_detail "Image ${APP_IMAGE} (${image_id:7:12}) built and imported into ${CLUSTER_NAME}"
