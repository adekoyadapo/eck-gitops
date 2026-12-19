#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

log "Taking upgrade snapshot..."
RUN_ID="${RUN_ID:-$(date +%Y%m%d-%H%M%S)}"
SNAP_NAME="upgrade-snapshot-${RUN_ID}"
REPO_NAME="eck-snapshots"

# Ensure repo exists
if ! es_api GET "/_snapshot/${REPO_NAME}" | grep >/dev/null "${REPO_NAME}"; then
  log "Repository ${REPO_NAME} not found or inaccessible. Creating it..."
  es_api PUT "/_snapshot/${REPO_NAME}" "{\"type\":\"s3\",\"settings\":{\"bucket\":\"${MINIO_BUCKET:-eck-snapshots}\",\"endpoint\":\"${MINIO_ENDPOINT:-https://minio.minio.svc.cluster.local:9000}\",\"protocol\":\"https\",\"path_style_access\":\"true\"}}" > /dev/null || warn "Failed to create repository, continuing anyway..."
fi

log "Triggering snapshot ${SNAP_NAME} in repository ${REPO_NAME}..."
# Use wait_for_completion=false so we can poll or just assume it starts
if ! RES=$(es_api PUT "/_snapshot/${REPO_NAME}/${SNAP_NAME}?wait_for_completion=true"); then
  warn "Failed to trigger snapshot, or it timed out"
else
  # Check if accepted
  if echo "$RES" | grep >/dev/null "snapshot"; then
    ok "Snapshot ${SNAP_NAME} completed."
  else
    warn "Snapshot returned unexpected response: $RES"
  fi
fi
