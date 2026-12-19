#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

ES_NAME="${ES_NAME:-es01}"
STACK_NS="${STACK_NAMESPACE:-elastic-stack}"
LOGS_INDEX="${BOOTSTRAP_LOGS_INDEX:-logs-demo-001}"
ORDERS_INDEX="${BOOTSTRAP_ORDERS_INDEX:-orders-demo-001}"
LOGS_DOCS="${BOOTSTRAP_LOGS_DOC_COUNT:-120}"
ORDERS_DOCS="${BOOTSTRAP_ORDERS_DOC_COUNT:-80}"
REPLICAS="${DEMO_INDEX_REPLICAS:-1}"

wait_for_es "$ES_NAME" "$STACK_NS"

is_logs_data_stream_name() {
  [[ "$1" == logs-* ]]
}

data_stream_exists() {
  local index="$1"
  es_api GET "/_data_stream/${index}" | jq -e --arg n "$index" \
    '.data_streams[]? | select(.name == $n)' >/dev/null 2>&1
}

create_index_if_missing() {
  local index="$1" replicas="$2"
  if is_logs_data_stream_name "$index"; then
    if data_stream_exists "$index"; then
      ok "Data stream ${index} already exists"
      return 0
    fi
    log "Creating data stream ${index} (replicas=${replicas})…"
    es_api PUT "/_data_stream/${index}" "$(jq -n \
      --arg replicas "$replicas" \
      '{
        template: {
          settings: {
            index: {
              number_of_shards: 1,
              number_of_replicas: ($replicas | tonumber)
            }
          }
        }
      }')" >/dev/null
    ok "Created data stream ${index}"
    return 0
  fi

  if es_api GET "/${index}" | jq -e --arg i "$index" '.[$i]' >/dev/null 2>&1; then
    ok "Index ${index} already exists"
    return 0
  fi
  log "Creating index ${index} (replicas=${replicas})…"
  es_api PUT "/${index}" "$(jq -n \
    --arg replicas "$replicas" \
    '{
      settings: {
        number_of_shards: 1,
        number_of_replicas: ($replicas | tonumber)
      }
    }')" >/dev/null
  ok "Created ${index}"
}

bulk_seed() {
  local index="$1" count="$2" prefix="$3"
  local existing
  existing=$(es_api GET "/${index}/_count" | jq -r '.count // 0')
  if [[ "${existing}" -ge "${count}" ]]; then
    ok "${index} already has ${existing} documents (expected ${count})"
    return 0
  fi

  local ndjson_file
  ndjson_file="$(mktemp)"
  trap 'rm -f "$ndjson_file"' RETURN

  local bulk_op="index"
  if is_logs_data_stream_name "$index"; then
    bulk_op="create"
  fi

  local i
  for ((i = 0; i < count; i++)); do
    printf '{"%s":{"_index":"%s","_id":"%s-%s"}}\n' "$bulk_op" "$index" "$prefix" "$i" >>"$ndjson_file"
    printf '{"@timestamp":"2024-01-01T00:00:%02d.000Z","message":"demo %s","seq":%d}\n' \
      "$((i % 60))" "$prefix" "$i" >>"$ndjson_file"
  done

  local resp errors
  resp=$(curl -sk -u "elastic:$(get_es_pass "$ES_NAME" "$STACK_NS")" \
    -X POST -H "Content-Type: application/x-ndjson" \
    "${ES_URL:-https://es01.${HOST_IP_DASHED:-127-0-0-1}.sslip.io}/_bulk?refresh=wait_for" \
    --data-binary @"$ndjson_file")
  if echo "$resp" | jq -e '.errors == true' >/dev/null 2>&1; then
  local first_err
  first_err=$(echo "$resp" | jq -c '[.items[] | to_entries[] | .value | select(has("error"))] | first // empty')
    die "Bulk ingest failed for ${index}: ${first_err:-$resp}"
  fi
  ok "Indexed ${count} documents into ${index}"
}

create_index_if_missing "$LOGS_INDEX" "$REPLICAS"
create_index_if_missing "$ORDERS_INDEX" "$REPLICAS"

bulk_seed "$LOGS_INDEX" "$LOGS_DOCS" "log"
bulk_seed "$ORDERS_INDEX" "$ORDERS_DOCS" "order"

log "Waiting for replica allocation (health=green)…"
retry 30 5 bash -c \
  "source '${SCRIPT_DIR}/common.sh' && [[ \$(es_api GET '/_cluster/health?wait_for_status=green&timeout=5s' | jq -r '.status') == green ]]"

counts_json=$(jq -n \
  --arg logs "$LOGS_INDEX" \
  --arg orders "$ORDERS_INDEX" \
  --argjson logs_docs "$LOGS_DOCS" \
  --argjson orders_docs "$ORDERS_DOCS" \
  --argjson replicas "$REPLICAS" \
  '{
    indices: {
      ($logs): { expected: $logs_docs },
      ($orders): { expected: $orders_docs }
    },
    replicas: $replicas
  }')

RUN_ID="${RUN_ID:-$(date +%Y%m%d-%H%M%S)}"
runs_dir="${REPO_ROOT}/docs/runs/${RUN_ID}"
mkdir -p "$runs_dir"
echo "$counts_json" > "${runs_dir}/bootstrap-data-counts.json"
ok "Bootstrap data complete (RUN_ID=${RUN_ID})"