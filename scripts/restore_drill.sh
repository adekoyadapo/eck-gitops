#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_RESTORE_RUN_ID="${RUN_ID:-}"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

ES_NAME="${ES_NAME:-es01}"
STACK_NS="${STACK_NAMESPACE:-elastic-stack}"
REPO_NAME="${SNAPSHOT_REPO:-minio-s3}"
if [[ -n "$_RESTORE_RUN_ID" ]]; then
  RUN_ID="$_RESTORE_RUN_ID"
elif [[ -z "${RUN_ID:-}" ]]; then
  RUN_ID="$(date +%Y%m%d-%H%M%S)"
fi

SNAPSHOT_NAME="${SNAPSHOT_NAME:-}"

wait_for_es "$ES_NAME" "$STACK_NS"

if [[ -x "${SCRIPT_DIR}/traffic.sh" ]]; then
  "${SCRIPT_DIR}/traffic.sh" pause
  sleep "${RESTORE_QUIESCE_SECONDS:-15}"
fi

if [[ -z "$SNAPSHOT_NAME" ]]; then
  SNAPSHOT_NAME=$(es_api GET "/_snapshot/${REPO_NAME}/_all" | jq -r \
    '[.snapshots[] | select(.state == "SUCCESS")] | sort_by(.end_time_in_millis) | last | .snapshot // empty')
fi
[[ -n "$SNAPSHOT_NAME" ]] || die "No SUCCESS snapshot to restore in ${REPO_NAME}"

RESTORE_PREFIX="restored-${RUN_ID}"

LOGS_STREAM="${LOGS_STREAM:-logs-search-demo}"
ORDERS_WRITE_ALIAS="${ORDERS_WRITE_ALIAS:-orders}"

cleanup_restore() {
  [[ "${SKIP_RESTORE_CLEANUP:-}" != "1" ]] || return 0
  local response remaining data_streams indices
  if ! response=$(es_api GET "/_data_stream/*"); then
    warn "Request to list restored data streams failed"
    return 1
  fi
  data_streams=$(echo "$response" | jq -r \
    --arg prefix "${RESTORE_PREFIX}-" \
    '[.data_streams[]?.name | select(startswith($prefix))] | join(",")')
  if [[ -n "$data_streams" ]]; then
    if ! response=$(es_api DELETE "/_data_stream/${data_streams}"); then
      warn "Request to delete restored data streams failed"
      return 1
    fi
    if ! echo "$response" | jq -e '.acknowledged == true' >/dev/null 2>&1; then
      warn "Could not delete restored data streams: $(echo "$response" | jq -c '.')"
      return 1
    fi
  fi
  if ! response=$(es_api GET "/_cat/indices?format=json&expand_wildcards=all"); then
    warn "Request to list restored indices failed"
    return 1
  fi
  indices=$(echo "$response" | jq -r \
    --arg prefix "${RESTORE_PREFIX}-" \
    --arg ds_prefix ".ds-${RESTORE_PREFIX}-" \
    '[.[].index | select(startswith($prefix) or startswith($ds_prefix))] | join(",")')
  if [[ -n "$indices" ]]; then
    if ! response=$(es_api DELETE "/${indices}?expand_wildcards=all"); then
      warn "Request to delete restored indices failed"
      return 1
    fi
    if ! echo "$response" | jq -e '.acknowledged == true' >/dev/null 2>&1; then
      warn "Could not delete restored indices: $(echo "$response" | jq -c '.')"
      return 1
    fi
  fi
  if ! response=$(es_api GET "/_cat/indices?format=json&expand_wildcards=all"); then
    warn "Request to verify restore cleanup failed"
    return 1
  fi
  if ! echo "$response" | jq -e 'type == "array"' >/dev/null 2>&1; then
    warn "Could not verify restore cleanup: $(echo "$response" | jq -c '.')"
    return 1
  fi
  if ! remaining=$(echo "$response" | jq \
    --arg prefix "${RESTORE_PREFIX}-" \
    --arg ds_prefix ".ds-${RESTORE_PREFIX}-" \
    '[.[] | select((.index | startswith($prefix)) or (.index | startswith($ds_prefix)))] | length'); then
    return 1
  fi
  [[ "$remaining" -eq 0 ]]
}

cleanup_on_exit() {
  cleanup_restore || warn "Restore-test cleanup did not complete"
}
trap cleanup_on_exit EXIT

count_stream() {
  count_indices "$LOGS_STREAM"
}

count_orders() {
  count_indices "$ORDERS_WRITE_ALIAS"
}

count_indices() {
  local pattern="$1"
  local resolved response
  if ! resolved=$(es_api GET "/_resolve/index/${pattern}?expand_wildcards=all"); then
    warn "Resolve request failed for ${pattern}"
    return 1
  fi
  if ! echo "$resolved" | jq -e \
    '.error == null and (((.indices // []) | length) + ((.aliases // []) | length) + ((.data_streams // []) | length) > 0)' \
    >/dev/null 2>&1; then
    warn "No index, alias, or data stream resolved for ${pattern}: $(echo "$resolved" | jq -c '.')"
    return 1
  fi
  if ! response=$(es_api GET "/${pattern}/_count"); then
    warn "Count request failed for ${pattern}"
    return 1
  fi
  if ! echo "$response" | jq -e \
    '.error == null and (.count | type == "number") and ((._shards.failed // 0) == 0)' \
    >/dev/null 2>&1; then
    warn "Count failed for ${pattern}: $(echo "$response" | jq -c '.')"
    return 1
  fi
  echo "$response" | jq -r '.count'
}

baseline_counts() {
  jq -n \
    --arg stream "$LOGS_STREAM" \
    --arg alias "$ORDERS_WRITE_ALIAS" \
    --arg logs_c "$(count_stream)" \
    --arg orders_c "$(count_orders)" \
    '{
      logs: ($logs_c | tonumber),
      orders: ($orders_c | tonumber),
      logs_target: $stream,
      orders_target: $alias
    }'
}

log "Restore drill using snapshot ${SNAPSHOT_NAME} → ${RESTORE_PREFIX}-* …"
if [[ -n "${GATE0_BASELINE_FILE:-}" && -f "${GATE0_BASELINE_FILE}" ]]; then
  before=$(jq '{logs: .doc_counts.logs, orders: .doc_counts.orders}' "$GATE0_BASELINE_FILE")
else
  before=$(baseline_counts)
fi

body=$(jq -n \
  --arg indices "logs-*,orders-*,.*-logs-*" \
  --arg replacement "${RESTORE_PREFIX}-\$1" \
  '{
    indices: $indices,
    rename_pattern: "(.+)",
    rename_replacement: $replacement,
    include_global_state: false,
    include_aliases: false,
    ignore_index_settings: [
      "index.lifecycle.name",
      "index.lifecycle.rollover_alias"
    ]
  }')

resp=$(es_api POST "/_snapshot/${REPO_NAME}/${SNAPSHOT_NAME}/_restore?wait_for_completion=false" "$body")
if ! echo "$resp" | jq -e '.accepted == true' >/dev/null 2>&1; then
  die "Restore not accepted: $(echo "$resp" | jq -c '.')"
fi

restored_logs=".ds-${RESTORE_PREFIX}-${LOGS_STREAM}-*,${RESTORE_PREFIX}-${LOGS_STREAM}"
restored_orders="${RESTORE_PREFIX}-orders-*"

want_logs=$(echo "$before" | jq -r '.logs')
want_orders=$(echo "$before" | jq -r '.orders')

log "Waiting for restored indices (want logs=${want_logs} orders=${want_orders})…"
restore_counts_match() {
  local health l o
  health=$(es_api GET "/_cluster/health?wait_for_status=green&timeout=10s") || return 1
  echo "$health" | jq -e '.timed_out == false and .status == "green"' >/dev/null 2>&1 || return 1
  l=$(count_indices "$restored_logs") || return 1
  o=$(count_indices "$restored_orders") || return 1
  [[ "$l" -eq "$want_logs" && "$o" -eq "$want_orders" ]]
}
retry 60 10 restore_counts_match

after=$(jq -n \
  --arg logs "$restored_logs" \
  --arg orders "$restored_orders" \
  --arg logs_c "$(count_indices "$restored_logs")" \
  --arg orders_c "$(count_indices "$restored_orders")" \
  '{
    ($logs): ($logs_c | tonumber),
    ($orders): ($orders_c | tonumber)
  }')

pass=true
src_l=$(echo "$before" | jq -r '.logs')
dst_l=$(echo "$after" | jq -r --arg i "$restored_logs" '.[$i]')
if [[ "$src_l" != "$dst_l" ]]; then
  warn "Doc count mismatch for logs: source=${src_l} restored=${dst_l}"
  pass=false
else
  ok "Doc count match logs: ${src_l}"
fi

src_o=$(echo "$before" | jq -r '.orders')
dst_o=$(echo "$after" | jq -r --arg i "$restored_orders" '.[$i]')
if [[ "$src_o" != "$dst_o" ]]; then
  warn "Doc count mismatch for orders: source=${src_o} restored=${dst_o}"
  pass=false
else
  ok "Doc count match orders: ${src_o}"
fi

if [[ "${SKIP_RESTORE_CLEANUP:-}" != "1" ]]; then
  log "Cleaning up restore-test indices (${RESTORE_PREFIX}-*)…"
  cleanup_restore || die "Restore-test cleanup failed"
  trap - EXIT
  ok "Removed restore-test indices"
fi

result=$(jq -n \
  --arg snapshot "$SNAPSHOT_NAME" \
  --arg run_id "$RUN_ID" \
  --arg prefix "$RESTORE_PREFIX" \
  --argjson before "$before" \
  --argjson after "$after" \
  --argjson cleanup "${SKIP_RESTORE_CLEANUP:-0}" \
  --arg pass "$pass" \
  '{
    run_id: $run_id,
    snapshot: $snapshot,
    restore_prefix: $prefix,
    before: $before,
    after: $after,
    skipped_cleanup: ($cleanup == 1),
    pass: ($pass == "true")
  }')

echo "$result"

[[ "$pass" == true ]] || die "Restore drill FAILED (doc count mismatch)"
ok "Restore drill PASS"