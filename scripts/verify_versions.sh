#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

CLUSTER="$(normalize_cluster "${CLUSTER:-es01}")"
export CLUSTER
EXPECTED_VERSION="${TARGET_VERSION:-${ES_VERSION_TO:-}}"

log "Verifying node versions are uniform on ${CLUSTER}..."
RES=$(es_api GET "/_nodes?filter_path=nodes.*.version")
VERSIONS=$(echo "$RES" | jq -r '.nodes[].version' | sort -u)

COUNT=$(echo "$VERSIONS" | wc -l | tr -d ' ')
if [[ "$COUNT" -gt 1 ]]; then
  die "Multiple versions found in cluster ${CLUSTER}: $VERSIONS"
fi

if [[ -n "$EXPECTED_VERSION" ]]; then
  ACTUAL=$(echo "$VERSIONS" | head -n1)
  if [[ "$ACTUAL" != "$EXPECTED_VERSION" ]]; then
    die "Cluster ${CLUSTER} version is $ACTUAL, expected $EXPECTED_VERSION"
  fi
fi

ok "All ${CLUSTER} nodes are running version ${VERSIONS}"
