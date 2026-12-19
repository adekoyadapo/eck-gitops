#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

EXPECTED_VERSION="${TARGET_VERSION:-${ES_VERSION_TO:-}}"

log "Verifying node versions are uniform..."
RES=$(es_api GET "/_nodes?filter_path=nodes.*.version")
VERSIONS=$(echo "$RES" | jq -r '.nodes[].version' | sort -u)

COUNT=$(echo "$VERSIONS" | wc -l | tr -d ' ')
if [[ "$COUNT" -gt 1 ]]; then
  die "Multiple versions found in cluster: $VERSIONS"
fi

if [[ -n "$EXPECTED_VERSION" ]]; then
  ACTUAL=$(echo "$VERSIONS" | head -n1)
  if [[ "$ACTUAL" != "$EXPECTED_VERSION" ]]; then
    die "Cluster version is $ACTUAL, expected $EXPECTED_VERSION"
  fi
fi

ok "All nodes are running version ${VERSIONS}"
