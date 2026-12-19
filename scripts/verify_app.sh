#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

APP_MAX_FAIL_PCT="${APP_MAX_FAIL_PCT:-1}"
APP_URL="${APP_URL:-http://localhost:8080}"

log "Verifying app /stats..."
# In case the app isn't reachable this way, we just warn.
if curl -s -f "${APP_URL}/stats" > /tmp/app_stats.json; then
  writes=$(jq -r '.writes // 0' /tmp/app_stats.json)
  searches=$(jq -r '.searches // 0' /tmp/app_stats.json)
  failed=$(jq -r '.failed_ops // 0' /tmp/app_stats.json)
  total=$(jq -r '.total_ops // 1' /tmp/app_stats.json)
  
  if [[ "$writes" -eq 0 && "$searches" -eq 0 ]]; then
    warn "App /stats shows no writes or searches succeeding"
  fi
  
  fail_pct=$(awk "BEGIN {print ($failed / $total) * 100}")
  is_over=$(awk -v pct="$fail_pct" -v max="$APP_MAX_FAIL_PCT" 'BEGIN {print (pct > max) ? 1 : 0}')
  if [[ "$is_over" -eq 1 ]]; then
    die "App failed ops percentage ($fail_pct%) exceeds APP_MAX_FAIL_PCT ($APP_MAX_FAIL_PCT%)"
  fi
  ok "App /stats verified (fail_pct=$fail_pct%)"
else
  warn "Could not reach app /stats at ${APP_URL}. Ensure port-forward is active if needed."
fi

log "Verifying data stream and orders alias health..."
# Wait for health doesn't take wildcard for data streams easily if no backing index yet, but usually there is.
ds_health=$(es_api GET "/_cluster/health/*-logs-*?timeout=5s" | jq -r '.status // "unknown"')
if [[ "$ds_health" == "red" ]]; then
  die "Data stream health is red"
fi

orders_health=$(es_api GET "/_cluster/health/orders*?timeout=5s" | jq -r '.status // "unknown"')
if [[ "$orders_health" == "red" ]]; then
  die "Orders health is red"
fi
ok "Data stream and orders alias are healthy"

log "Verifying ILM policies..."
ilm_errors=$(es_api GET "/*/_ilm/explain?only_errors=true" | jq -r '.indices | length // 0')
if [[ "$ilm_errors" -gt 0 ]]; then
  die "Found $ilm_errors indices in ILM error step"
fi

ok "ILM policies are managed and no errors found"
