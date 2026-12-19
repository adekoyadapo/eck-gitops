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
POLICY_NAME="${SLM_POLICY:-eck-gitops-critical}"
SNAPSHOT_NAME="${SNAPSHOT_NAME:-}"

wait_for_es "$ES_NAME" "$STACK_NS"

take_snapshot() {
  local name="${1:-}"
  if [[ -z "$name" ]]; then
    name="eck-gitops-manual-$(date -u +%Y%m%dT%H%M%SZ)"
  fi

  log "Taking snapshot ${name} on ${ES_NAME} in repository ${REPO_NAME}…"
  local body resp indices_json
  if [[ "$CLUSTER" == "es01" ]]; then
    indices_json='["logs-*", "orders-*", ".kibana*"]'
  else
    indices_json='["*", "-.*"]'
  fi
  body=$(jq -n \
    --argjson indices "$indices_json" \
    '{
      indices: $indices,
      ignore_unavailable: true,
      include_global_state: true
    }')
  resp=$(es_api PUT "/_snapshot/${REPO_NAME}/${name}?wait_for_completion=true" "$body")
  local state
  state=$(echo "$resp" | jq -r '.snapshot.state // empty')
  if [[ "$state" != "SUCCESS" ]]; then
    die "Snapshot ${name} state=${state:-unknown}: $(echo "$resp" | jq -c '.')"
  fi
  ok "Snapshot ${name} SUCCESS"
  echo "$resp"
}

execute_slm() {
  log "Executing SLM policy ${POLICY_NAME}…"
  local resp
  resp=$(es_api POST "/_slm/policy/${POLICY_NAME}/_execute")
  local snapshot_name
  snapshot_name=$(echo "$resp" | jq -r '.snapshot_name // empty')
  if [[ -z "$snapshot_name" ]]; then
    warn "SLM execute did not return snapshot_name; falling back to on-demand snapshot"
    take_snapshot "$SNAPSHOT_NAME"
    return 0
  fi
  log "Waiting for SLM snapshot ${snapshot_name}…"
  local i status=""
  for ((i = 1; i <= 60; i++)); do
    status=$(es_api GET "/_snapshot/${REPO_NAME}/${snapshot_name}" | jq -r '.snapshots[0].state // empty')
    [[ "$status" == "SUCCESS" ]] && break
    [[ "$status" == "FAILED" ]] && die "SLM snapshot ${snapshot_name} FAILED"
    sleep 5
  done
  if [[ "$status" != "SUCCESS" ]]; then
    die "Timed out waiting for snapshot ${snapshot_name} (last state=${status:-none})"
  fi
  ok "SLM snapshot ${snapshot_name} SUCCESS"
  es_api GET "/_snapshot/${REPO_NAME}/${snapshot_name}"
}

if [[ -n "$SNAPSHOT_NAME" ]]; then
  take_snapshot "$SNAPSHOT_NAME"
else
  execute_slm
fi