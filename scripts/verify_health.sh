#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

CLUSTER="$(normalize_cluster "${CLUSTER:-es01}")"
export CLUSTER

log "Verifying Elasticsearch (${CLUSTER}) cluster health is green..."
RES=$(es_api GET "/_cluster/health")
STATUS=$(echo "$RES" | jq -r '.status' 2>/dev/null || echo "unknown")

if [[ "$STATUS" == "green" ]]; then
  ok "Cluster ${CLUSTER} health is green."
else
  die "Cluster ${CLUSTER} health is $STATUS, expected green."
fi
