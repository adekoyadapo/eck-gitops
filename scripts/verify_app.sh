#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

APP_MAX_FAIL_PCT="${APP_MAX_FAIL_PCT:-1}"
APP_NS="${APP_NAMESPACE:-search-demo}"
APP_SERVICE="${APP_SERVICE:-search-demo}"
LOGS_STREAM="${APP_LOGS_DATA_STREAM:-logs-search-demo}"
ORDERS_ALIAS="${APP_ORDERS_ALIAS:-orders}"

tmp_stats=$(mktemp)
trap 'rm -f "$tmp_stats"' EXIT

fetch_app_stats() {
  local url
  if [[ -n "${APP_URL:-}" ]]; then
    curl -sf "${APP_URL%/}/stats"
    return 0
  fi

  if kctl cluster-info &>/dev/null 2>&1; then
    url="http://${APP_SERVICE}.${APP_NS}.svc.cluster.local:8080/stats"
    kctl -n "$APP_NS" run "verify-app-curl-$$" \
      --restart=Never --rm -i --quiet \
      --image=curlimages/curl:8.11.1 \
      --command -- curl -sf "$url"
    return 0
  fi

  curl -sf "http://127.0.0.1:${APP_LOCAL_PORT:-18080}/stats"
}

log "Verifying app /stats..."
if fetch_app_stats > "$tmp_stats"; then
  writes=$(jq -r '
    [.by_operation.orders_index, .by_operation.logs_bulk_index]
    | map((.ok // 0) + (."retried-ok" // 0)) | add // 0
  ' "$tmp_stats")
  searches=$(jq -r '
    [.by_operation.orders_search, .by_operation.logs_search]
    | map((.ok // 0) + (."retried-ok" // 0)) | add // 0
  ' "$tmp_stats")
  failed=$(jq -r '.totals.failed // 0' "$tmp_stats")
  total=$(jq -r '(.totals.ok // 0) + (.totals["retried-ok"] // 0) + (.totals.failed // 0)' "$tmp_stats")

  if [[ "$writes" -eq 0 || "$searches" -eq 0 ]]; then
    die "App /stats must show successful writes and searches (writes=${writes}, searches=${searches})"
  fi

  fail_pct=$(awk -v failed="$failed" -v total="$total" 'BEGIN { if (total == 0) print 0; else print (failed / total) * 100 }')
  is_over=$(awk -v pct="$fail_pct" -v max="$APP_MAX_FAIL_PCT" 'BEGIN {print (pct > max) ? 1 : 0}')
  if [[ "$is_over" -eq 1 ]]; then
    die "App failed ops percentage ($fail_pct%) exceeds APP_MAX_FAIL_PCT ($APP_MAX_FAIL_PCT%)"
  fi
  ok "App /stats verified (writes=${writes}, searches=${searches}, fail_pct=${fail_pct}%)"
else
  die "Could not reach app /stats"
fi

log "Verifying data stream and orders alias health..."
if ! es_api GET "/_data_stream/${LOGS_STREAM}" | jq -e --arg n "$LOGS_STREAM" \
  '.data_streams[]? | select(.name == $n)' >/dev/null; then
  die "Data stream ${LOGS_STREAM} is missing"
fi

if ! es_api GET "/_alias/${ORDERS_ALIAS}" | jq -e 'length > 0' >/dev/null; then
  die "Orders write alias ${ORDERS_ALIAS} is missing"
fi

health=$(es_api GET "/_cluster/health/orders-*,.ds-${LOGS_STREAM}-*?timeout=5s" | jq -r '.status // "unknown"')
if [[ "$health" == "red" ]]; then
  die "Orders/data stream backing index health is red"
fi
ok "Data stream and orders alias are healthy"

log "Verifying ILM policies..."
ilm_errors=$(es_api GET "/orders-*,.ds-${LOGS_STREAM}-*/_ilm/explain?only_errors=true" \
  | jq -r '.indices | length // 0')
if [[ "$ilm_errors" -gt 0 ]]; then
  die "Found $ilm_errors indices in ILM error step"
fi

if ! es_api GET "/orders-*,.ds-${LOGS_STREAM}-*/_ilm/explain" | jq -e '
  [.indices[] | select(.managed != true)] | length == 0
' >/dev/null; then
  die "Found orders/logs indices not managed by ILM"
fi

ok "ILM policies are managed and no errors found"
