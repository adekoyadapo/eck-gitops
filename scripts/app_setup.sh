#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

ES_NAME="${ES_NAME:-es01}"
STACK_NS="${STACK_NAMESPACE:-elastic-stack}"
APP_USER="${APP_ES_USER:-search_demo}"
ORDERS_POLICY="${APP_ORDERS_ILM_POLICY:-orders-policy}"
LOGS_POLICY="${APP_LOGS_ILM_POLICY:-logs-search-policy}"
ORDERS_WRITE_INDEX="${APP_ORDERS_WRITE_INDEX:-orders-000001}"
ORDERS_ALIAS="${APP_ORDERS_ALIAS:-orders}"
LOGS_STREAM="${APP_LOGS_DATA_STREAM:-logs-search-demo}"

wait_for_es "$ES_NAME" "$STACK_NS"

put_if_needed() {
  local label="$1" method="$2" path="$3" body="$4"
  local current
  current=$(es_api GET "$path" 2>/dev/null || echo "{}")
  if echo "$current" | jq -e '.error' >/dev/null 2>&1; then
    :
  elif [[ "$method" == "PUT" ]] && echo "$current" | jq -e 'has("name") or has("policy") or has("index_templates")' >/dev/null 2>&1; then
    ok "${label} already exists"
    return 0
  fi
  log "Applying ${label}…"
  local resp
  resp=$(es_api "$method" "$path" "$body")
  if echo "$resp" | jq -e '.error' >/dev/null 2>&1; then
    die "Failed ${label}: $(echo "$resp" | jq -c '.')"
  fi
  ok "${label} applied"
}

ensure_ilm_policies() {
  local orders_body logs_body
  orders_body=$(jq -n '
  {
    policy: {
      phases: {
        hot: {
          actions: {
            rollover: {
              max_primary_shard_size: "50gb",
              max_docs: 2000,
              max_age: "1d"
            }
          }
        },
        warm: {
          min_age: "2m",
          actions: {
            forcemerge: { max_num_segments: 1 },
            shrink: { number_of_shards: 1 },
            readonly: {}
          }
        },
        delete: {
          min_age: "14d",
          actions: { delete: {} }
        }
      }
    }
  }')

  logs_body=$(jq -n '
  {
    policy: {
      phases: {
        hot: {
          actions: {
            rollover: {
              max_primary_shard_size: "10gb",
              max_age: "1d"
            }
          }
        },
        warm: {
          min_age: "2m",
          actions: { readonly: {} }
        },
        delete: {
          min_age: "30d",
          actions: { delete: {} }
        }
      }
    }
  }')

  put_if_needed "ILM ${ORDERS_POLICY}" PUT "/_ilm/policy/${ORDERS_POLICY}" "$orders_body"
  put_if_needed "ILM ${LOGS_POLICY}" PUT "/_ilm/policy/${LOGS_POLICY}" "$logs_body"
}

ensure_orders_template() {
  local body
  body=$(jq -n \
    --arg policy "$ORDERS_POLICY" \
    --arg alias "$ORDERS_ALIAS" \
    '{
      index_patterns: ["orders-*"],
      template: {
        settings: {
          index: {
            number_of_shards: 3,
            number_of_replicas: 1,
            routing: { allocation: { total_shards_per_node: 3 } },
            refresh_interval: "5s",
            lifecycle: { name: $policy, rollover_alias: $alias }
          }
        },
        mappings: {
          dynamic: "strict",
          properties: {
            order_id: { type: "keyword" },
            customer_id: { type: "keyword" },
            status: { type: "keyword" },
            amount: { type: "scaled_float", scaling_factor: 100 },
            created_at: { type: "date" },
            notes: { type: "text", fields: { keyword: { type: "keyword", ignore_above: 256 } } }
          }
        }
      },
      priority: 250,
      _meta: { description: "ECK GitOps demo orders (ILM alias rollover)" }
    }')
  put_if_needed "index template orders" PUT "/_index_template/orders-template" "$body"
}

ensure_orders_bootstrap() {
  if es_api GET "/${ORDERS_WRITE_INDEX}" | jq -e --arg i "$ORDERS_WRITE_INDEX" '.[$i]' >/dev/null 2>&1; then
    ok "Orders write index ${ORDERS_WRITE_INDEX} exists"
    return 0
  fi
  log "Bootstrapping ${ORDERS_WRITE_INDEX} with write alias ${ORDERS_ALIAS}…"
  local body
  body=$(jq -n --arg alias "$ORDERS_ALIAS" \
    '{ aliases: { ($alias): { is_write_index: true } } }')
  local resp
  resp=$(es_api PUT "/${ORDERS_WRITE_INDEX}" "$body")
  if echo "$resp" | jq -e '.acknowledged == true' >/dev/null 2>&1; then
    ok "Created ${ORDERS_WRITE_INDEX}"
    return 0
  fi
  die "Bootstrap orders index failed: $(echo "$resp" | jq -c '.')"
}

ensure_logs_template_and_stream() {
  local body
  body=$(jq -n \
    --arg policy "$LOGS_POLICY" \
    --arg stream "$LOGS_STREAM" \
    '{
      index_patterns: [$stream],
      data_stream: {},
      template: {
        settings: {
          index: {
            number_of_shards: 1,
            number_of_replicas: 1,
            mode: "standard",
            lifecycle: { name: $policy }
          }
        },
        mappings: {
          dynamic: "strict",
          properties: {
            "@timestamp": { type: "date" },
            message: { type: "text" },
            "event.action": { type: "keyword" },
            "event.category": { type: "keyword" },
            "event.outcome": { type: "keyword" },
            "service.name": { type: "keyword" }
          }
        }
      },
      priority: 500,
      _meta: { description: "Search demo logs data stream (priority > logs-* builtins)" }
    }')
  put_if_needed "index template ${LOGS_STREAM}" PUT "/_index_template/logs-search-demo-template" "$body"

  if es_api GET "/_data_stream/${LOGS_STREAM}" | jq -e --arg n "$LOGS_STREAM" \
    '.data_streams[]? | select(.name == $n)' >/dev/null 2>&1; then
    ok "Data stream ${LOGS_STREAM} exists"
    return 0
  fi
  log "Creating data stream ${LOGS_STREAM}…"
  es_api PUT "/_data_stream/${LOGS_STREAM}" "{}" >/dev/null
  ok "Data stream ${LOGS_STREAM} ready"
}

ensure_app_user() {
  local role_body user_pass_file role_name="search_demo_app"
  role_body=$(jq -n \
    --arg stream "$LOGS_STREAM" \
    '{
      indices: [
        {
          names: ["orders", "orders-*", $stream],
          privileges: [
            "create_doc", "create", "index", "read",
            "view_index_metadata", "monitor", "auto_configure"
          ]
        }
      ]
    }')
  put_if_needed "role ${role_name}" PUT "/_security/role/${role_name}" "$role_body"

  user_pass_file="${REPO_ROOT}/generated/search_demo_es_password"
  local password
  if [[ -f "$user_pass_file" ]]; then
    ok "App user password on disk (${user_pass_file})"
    return 0
  fi
  password=$(openssl rand -base64 24 | tr -d '/+=' | head -c 24)
  mkdir -p "${REPO_ROOT}/generated"
  chmod 700 "${REPO_ROOT}/generated"
  local user_body
  user_body=$(jq -n \
    --arg user "$APP_USER" \
    --arg pass "$password" \
    --arg role "$role_name" \
    '{ password: $pass, roles: [$role], full_name: "Search demo workload" }')
  local resp
  resp=$(es_api PUT "/_security/user/${APP_USER}" "$user_body")
  if echo "$resp" | jq -e '.created == true or .updated == true' >/dev/null 2>&1; then
    printf '%s' "$password" >"$user_pass_file"
    chmod 600 "$user_pass_file"
    ok "Created Elasticsearch user ${APP_USER} (password in generated/, not committed)"
    return 0
  fi
  die "Failed to create user ${APP_USER}: $(echo "$resp" | jq -c '.')"
}

ensure_ilm_policies
ensure_orders_template
ensure_orders_bootstrap
ensure_logs_template_and_stream
ensure_app_user

ok "app_setup complete (orders alias=${ORDERS_ALIAS}, stream=${LOGS_STREAM})"