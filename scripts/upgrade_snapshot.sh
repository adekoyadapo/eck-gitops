#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

CLUSTER="$(normalize_cluster "${CLUSTER:-es01}")"
export CLUSTER
ES_NAME="$(cluster_es_name "$CLUSTER")"
log "Taking upgrade snapshot for ${ES_NAME}..."
RUN_ID="${RUN_ID:-$(date +%Y%m%d-%H%M%S)}"
SNAP_NAME="upgrade-snapshot-${ES_NAME}-${RUN_ID}"
REPO_NAME="${SNAPSHOT_REPO:-minio-s3}"
MAX_AGE_MINUTES="${SNAPSHOT_MAX_AGE_MINUTES:-120}"
mkdir -p "${REPO_ROOT}/docs/runs/${RUN_ID}"

# Ensure repo exists
if ! es_api GET "/_snapshot/${REPO_NAME}" | jq -e --arg r "$REPO_NAME" '.[$r].type == "s3"' >/dev/null 2>&1; then
  die "Snapshot repository ${REPO_NAME} is not registered on ${ES_NAME}; run make gate0 CLUSTER=${CLUSTER} first"
fi

log "Triggering snapshot ${SNAP_NAME} on ${ES_NAME} in repository ${REPO_NAME}..."
if [[ "$CLUSTER" == "es01" ]]; then
  body=$(jq -n '{indices: ["logs-*", "orders-*", ".kibana*"], ignore_unavailable: true, include_global_state: true}')
else
  body=$(jq -n '{indices: ["*", "-.*"], ignore_unavailable: true, include_global_state: true}')
fi
RES=$(es_api PUT "/_snapshot/${REPO_NAME}/${SNAP_NAME}?wait_for_completion=true" "$body")
STATE=$(echo "$RES" | jq -r '.snapshot.state // empty')
if [[ "$STATE" != "SUCCESS" ]]; then
  die "Snapshot ${SNAP_NAME} state=${STATE:-unknown}: $(echo "$RES" | jq -c '.')"
fi

END_MS=$(echo "$RES" | jq -r '.snapshot.end_time_in_millis // .snapshot.start_time_in_millis // 0')
NOW_MS=$(( $(date +%s) * 1000 ))
AGE_MIN=$(( (NOW_MS - END_MS) / 60000 ))
if [[ "$AGE_MIN" -gt "$MAX_AGE_MINUTES" ]]; then
  die "Snapshot ${SNAP_NAME} is ${AGE_MIN} minutes old (max ${MAX_AGE_MINUTES})"
fi

echo "$RES" > "${REPO_ROOT}/docs/runs/${RUN_ID}/upgrade-snapshot.json"
ok "Snapshot ${SNAP_NAME} SUCCESS (${AGE_MIN}m old)"
