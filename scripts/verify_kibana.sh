#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

log "Verifying Kibana status..."
RES=$(kb_api GET "/api/status")
STATUS=$(echo "$RES" | jq -r '.status.overall.level // .status.overall.state // "unknown"' 2>/dev/null || echo "unknown")

if [[ "$STATUS" == "green" || "$STATUS" == "available" ]]; then
  ok "Kibana status is $STATUS"
else
  # older kibana formats might not have .status.overall.state, try another
  STATUS2=$(echo "$RES" | jq -r '.metrics.concurrent_connections' 2>/dev/null || echo "null")
  if [[ "$STATUS2" != "null" ]]; then
     ok "Kibana is reachable (metrics returned)"
  else
     die "Kibana status is not healthy: $RES"
  fi
fi
