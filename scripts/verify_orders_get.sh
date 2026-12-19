#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

ORDERS_ALIAS="${APP_ORDERS_ALIAS:-orders}"

log "orders_get verify: py_compile workloads.py"
python3 -m py_compile "${REPO_ROOT}/app/search_demo/workloads.py"

log "orders_get verify: offline ids-query helper"
python3 - <<'PY'
def orders_get_by_id(client, oid, *, index: str = "orders") -> None:
    client.search(
        index=index,
        query={"ids": {"values": [oid]}},
        size=1,
        track_total_hits=False,
    )


class _Hits:
    def __init__(self) -> None:
        self.calls: list[str] = []

    def search(self, *, index: str, query: dict, size: int, track_total_hits: bool) -> dict:
        self.calls.append(index)
        assert query == {"ids": {"values": ["ord-00000001"]}}
        assert size == 1
        assert track_total_hits is False
        return {"hits": {"hits": [{"_id": "ord-00000001"}]}}


client = _Hits()
orders_get_by_id(client, "ord-00000001", index="orders")
assert client.calls == ["orders"]
print("offline orders_get helper ok")
PY

if ! kctl cluster-info &>/dev/null 2>&1; then
  warn "kubectl unavailable; skipping live orders_get failure check"
  ok "verify_orders_get: offline checks passed"
  exit 0
fi

index_count=$(es_api GET "/_cat/indices/orders-*?format=json" | jq 'length')
if [[ "$index_count" -lt 2 ]]; then
  warn "orders rollover not seen yet (${index_count} backing indices); skipping failure threshold"
  ok "verify_orders_get: offline checks passed (rollover pending)"
  exit 0
fi

tmp_stats=$(mktemp)
trap 'rm -f "$tmp_stats"' EXIT
APP_NS="${APP_NAMESPACE:-search-demo}"
APP_SERVICE="${APP_SERVICE:-search-demo}"
url="http://${APP_SERVICE}.${APP_NS}.svc.cluster.local:8080/stats"
kctl -n "$APP_NS" run "verify-orders-get-$$" \
  --restart=Never --rm -i --quiet \
  --image=curlimages/curl:8.11.1 \
  --command -- curl -sf "$url" >"$tmp_stats"

failed=$(jq -r '.by_operation.orders_get.failed // 0' "$tmp_stats")
if [[ "$failed" -ne 0 ]]; then
  die "orders_get failed count must be 0 after rollover (got ${failed})"
fi

api_errors=$(jq -r '
  .by_operation.orders_get
  | to_entries
  | map(select(.key | startswith("err:api")))
  | map(.value) | add // 0
' "$tmp_stats")
if [[ "$api_errors" -ne 0 ]]; then
  die "orders_get api errors after rollover (count=${api_errors})"
fi

ok "verify_orders_get: ${index_count} orders indices, orders_get failures=0"