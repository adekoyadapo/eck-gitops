#!/usr/bin/env bash
# Seed Elasticsearch for the search-demo workload: ILM policies, index
# templates, the orders write index and the logs data stream. Elasticsearch API
# calls through ingress; the same objects as scripts/app_setup.sh creates on the
# GitOps path. (The search_demo user and role are not created here: on the
# kubectl path they are a file realm user applied with the stack manifests.)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

ORDERS_POLICY="${APP_ORDERS_ILM_POLICY:-orders-policy}"
LOGS_POLICY="${APP_LOGS_ILM_POLICY:-logs-search-policy}"

kc_require_cluster
es GET "/_cluster/health?wait_for_status=yellow&timeout=60s" | jq -e '.status' >/dev/null 2>&1 ||
  die "Elasticsearch is not reachable at ${ES_URL} — run: make kubectl-stack"

created=0
present=0

# put_once <label> <path> <body> <jq test that is true when the object exists>
put_once() {
  local label="$1" path="$2" body="$3" exists_test="$4"
  if es GET "${path}" 2>/dev/null | jq -e "${exists_test}" >/dev/null 2>&1; then
    ok "${label} already exists"
    present=$((present + 1))
    return 0
  fi
  log "Creating ${label}…"
  es_must "${label}" PUT "${path}" "${body}" >/dev/null
  ok "${label} created"
  created=$((created + 1))
}

orders_policy_body="$(jq -n '{
  policy: {
    phases: {
      hot: {actions: {rollover: {max_primary_shard_size: "50gb", max_docs: 2000, max_age: "1d"}}},
      warm: {min_age: "2m", actions: {forcemerge: {max_num_segments: 1}, shrink: {number_of_shards: 1}, readonly: {}}},
      delete: {min_age: "14d", actions: {delete: {}}}
    }
  }
}')"
logs_policy_body="$(jq -n '{
  policy: {
    phases: {
      hot: {actions: {rollover: {max_primary_shard_size: "10gb", max_age: "1d"}}},
      warm: {min_age: "2m", actions: {readonly: {}}},
      delete: {min_age: "30d", actions: {delete: {}}}
    }
  }
}')"
put_once "ILM policy ${ORDERS_POLICY}" "/_ilm/policy/${ORDERS_POLICY}" "${orders_policy_body}" \
  "has(\"${ORDERS_POLICY}\")"
put_once "ILM policy ${LOGS_POLICY}" "/_ilm/policy/${LOGS_POLICY}" "${logs_policy_body}" \
  "has(\"${LOGS_POLICY}\")"

orders_template_body="$(jq -n --arg policy "${ORDERS_POLICY}" --arg alias "${APP_ORDERS_ALIAS}" '{
  index_patterns: ["orders-*"],
  template: {
    settings: {
      index: {
        number_of_shards: 3,
        number_of_replicas: 1,
        routing: {allocation: {total_shards_per_node: 3}},
        refresh_interval: "5s",
        lifecycle: {name: $policy, rollover_alias: $alias}
      }
    },
    mappings: {
      dynamic: "strict",
      properties: {
        order_id: {type: "keyword"},
        customer_id: {type: "keyword"},
        status: {type: "keyword"},
        amount: {type: "scaled_float", scaling_factor: 100},
        created_at: {type: "date"},
        notes: {type: "text", fields: {keyword: {type: "keyword", ignore_above: 256}}}
      }
    }
  },
  priority: 250,
  _meta: {description: "ECK kubectl demo orders (ILM alias rollover)"}
}')"
put_once "index template orders-template" "/_index_template/orders-template" "${orders_template_body}" \
  '.index_templates | length > 0'

logs_template_body="$(jq -n --arg policy "${LOGS_POLICY}" --arg stream "${APP_LOGS_DATA_STREAM}" '{
  index_patterns: [$stream],
  data_stream: {},
  template: {
    settings: {
      index: {number_of_shards: 1, number_of_replicas: 1, mode: "standard", lifecycle: {name: $policy}}
    },
    mappings: {
      dynamic: "strict",
      properties: {
        "@timestamp": {type: "date"},
        message: {type: "text"},
        "event.action": {type: "keyword"},
        "event.category": {type: "keyword"},
        "event.outcome": {type: "keyword"},
        "service.name": {type: "keyword"}
      }
    }
  },
  priority: 500,
  _meta: {description: "Search demo logs data stream (priority > logs-* builtins)"}
}')"
put_once "index template logs-search-demo-template" "/_index_template/logs-search-demo-template" \
  "${logs_template_body}" '.index_templates | length > 0'

# The write alias may already have rolled over to a later orders-00000N index.
if es GET "/_alias/${APP_ORDERS_ALIAS}" 2>/dev/null |
  jq -e 'type == "object" and (has("error") | not) and length > 0' >/dev/null 2>&1; then
  ok "Orders write alias ${APP_ORDERS_ALIAS} already exists"
  present=$((present + 1))
else
  log "Creating ${APP_ORDERS_WRITE_INDEX} with write alias ${APP_ORDERS_ALIAS}…"
  es_must "orders write index" PUT "/${APP_ORDERS_WRITE_INDEX}" \
    "$(jq -n --arg alias "${APP_ORDERS_ALIAS}" '{aliases: {($alias): {is_write_index: true}}}')" >/dev/null
  ok "${APP_ORDERS_WRITE_INDEX} created"
  created=$((created + 1))
fi

if es GET "/_data_stream/${APP_LOGS_DATA_STREAM}" 2>/dev/null |
  jq -e --arg n "${APP_LOGS_DATA_STREAM}" '.data_streams[]? | select(.name == $n)' >/dev/null 2>&1; then
  ok "Data stream ${APP_LOGS_DATA_STREAM} already exists"
  present=$((present + 1))
else
  log "Creating data stream ${APP_LOGS_DATA_STREAM}…"
  es_must "data stream ${APP_LOGS_DATA_STREAM}" PUT "/_data_stream/${APP_LOGS_DATA_STREAM}" >/dev/null
  ok "Data stream ${APP_LOGS_DATA_STREAM} created"
  created=$((created + 1))
fi

es_must "cluster health" GET "/_cluster/health/${APP_ORDERS_ALIAS},${APP_LOGS_DATA_STREAM}?wait_for_status=green&timeout=120s" |
  jq -e '.status == "green" and .timed_out == false' >/dev/null ||
  die "Demo indices did not reach green"

kc_step_detail "Seeded ${ES_NAME}: ${created} object(s) created, ${present} already present (alias ${APP_ORDERS_ALIAS}, data stream ${APP_LOGS_DATA_STREAM})"
