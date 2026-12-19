#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

CLUSTER="$(normalize_cluster "${CLUSTER:-es01}")"
export CLUSTER
ES_NAME="$(cluster_es_name "$CLUSTER")"
STACK_NS="${STACK_NAMESPACE:-elastic-stack}"
REPO_NAME="${SNAPSHOT_REPO:-minio-s3}"
MAX_AGE_MINUTES="${SNAPSHOT_MAX_AGE_MINUTES:-120}"
SNAPSHOT_NAME="${SNAPSHOT_NAME:-}"

wait_for_es "$ES_NAME" "$STACK_NS"

list_resp=$(es_api GET "/_snapshot/${REPO_NAME}/_all")
if ! echo "$list_resp" | jq -e ".snapshots | length > 0" >/dev/null 2>&1; then
  die "No snapshots found in repository ${REPO_NAME}"
fi

pick_latest() {
  echo "$list_resp" | jq -r \
    '[.snapshots[]] | sort_by(.end_time_in_millis // .start_time_in_millis // 0) | last | .snapshot // empty'
}

if [[ -z "$SNAPSHOT_NAME" ]]; then
  SNAPSHOT_NAME=$(pick_latest)
fi
[[ -n "$SNAPSHOT_NAME" ]] || die "No snapshot in ${REPO_NAME}"

snap_resp=$(es_api GET "/_snapshot/${REPO_NAME}/${SNAPSHOT_NAME}")
if ! echo "$snap_resp" | jq -e '.snapshots | length == 1' >/dev/null 2>&1; then
  die "Could not read snapshot ${SNAPSHOT_NAME}: $(echo "$snap_resp" | jq -c '.')"
fi
state=$(echo "$snap_resp" | jq -r '.snapshots[0].state // empty')
[[ "$state" == "SUCCESS" ]] || die "Snapshot ${SNAPSHOT_NAME} state is ${state:-unknown}"

end_ms=$(echo "$snap_resp" | jq -r '.snapshots[0].end_time_in_millis // .snapshots[0].start_time_in_millis // 0')
now_ms=$(( $(date +%s) * 1000 ))
[[ "$end_ms" =~ ^[0-9]+$ && "$end_ms" -gt 0 ]] || die "Snapshot ${SNAPSHOT_NAME} has no valid completion timestamp"
if [[ "$end_ms" -gt $((now_ms + 300000)) ]]; then
  die "Snapshot ${SNAPSHOT_NAME} completion timestamp is in the future"
fi
age_min=$(( (now_ms - end_ms) / 60000 ))

if [[ "$age_min" -gt "$MAX_AGE_MINUTES" ]]; then
  die "Snapshot ${SNAPSHOT_NAME} is ${age_min} minutes old (max ${MAX_AGE_MINUTES})"
fi

ok "Snapshot ${SNAPSHOT_NAME} SUCCESS (${age_min}m old, max ${MAX_AGE_MINUTES}m)"

jq -n \
  --arg name "$SNAPSHOT_NAME" \
  --arg state "$state" \
  --argjson age_min "$age_min" \
  --argjson max_age "$MAX_AGE_MINUTES" \
  '{snapshot: $name, state: $state, age_minutes: $age_min, max_age_minutes: $max_age, pass: true}'