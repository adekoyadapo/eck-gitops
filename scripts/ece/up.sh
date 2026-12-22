#!/usr/bin/env bash
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

wait_for_deployment_healthy() {
  local target_dep_id="$1"
  log "Waiting for deployment $ECE_DEPLOYMENT_NAME ($target_dep_id) to become healthy..."
  ECE_POLL_TIMEOUT=${ECE_POLL_TIMEOUT:-1800}
  local start_time current_time elapsed info healthy pending
  start_time=$(date +%s)
  while true; do
    info=$(curl_ece GET "/api/v1/deployments/$target_dep_id")
    healthy=$(echo "$info" | grep -A 10 '"plan_info"' | grep '"healthy"' | head -1 | grep -o 'true\|false' || echo "false")
    pending=$(echo "$info" | grep -A 10 '"plan_info"' | grep '"pending"' || echo "")

    if [ "$healthy" = "true" ] && [ -z "$pending" ]; then
      ok "Deployment is healthy."
      return 0
    fi

    # Check if instances failed to start (evidence of failure)
    if echo "$info" | grep -i "failed to start after" >/dev/null; then
      die "Deployment plan failed. Found error: $(echo "$info" | grep -o 'failed to start after[^"]*')"
    fi

    current_time=$(date +%s)
    elapsed=$((current_time - start_time))
    if [ "$elapsed" -gt "$ECE_POLL_TIMEOUT" ]; then
      die "Timeout waiting for deployment to become healthy after ${ECE_POLL_TIMEOUT}s"
    fi

    sleep 5
  done
}

maybe_start_app() {
  if [ "${ECE_CALLER_MAKE_UP:-0}" = "1" ]; then
    return 0
  fi
  if [ "${ECE_DEPLOY_APP:-1}" = "0" ]; then
    log "Skipping search-demo app startup (ECE_DEPLOY_APP=0)."
    return 0
  fi
  if ! ECE_UP_SOFT=1 bash "$(dirname "$0")/app_start.sh"; then
    if [ "${ECE_APP_REQUIRED:-0}" = "1" ]; then
      die "search-demo failed to start and ECE_APP_REQUIRED=1 (inspect $ECE_APP_LOG)."
    fi
    warn "search-demo failed to start; deployment is up (inspect $ECE_APP_LOG)."
  fi
}

log "Ensuring ECE Deployment: $ECE_DEPLOYMENT_NAME (start version $ECE_START_VERSION)"

dep_id=$(get_deployment_id)
if [ -n "$dep_id" ]; then
  ok "Deployment $ECE_DEPLOYMENT_NAME already exists (ID: $dep_id). Idempotent."
  wait_for_deployment_healthy "$dep_id"
  maybe_start_app
  exit 0
fi

log "Verifying template $ECE_TEMPLATE_ID exists..."
if curl_ece GET "/api/v1/deployments/templates?region=$ECE_REGION" | grep "\"id\" : \"$ECE_TEMPLATE_ID\"" >/dev/null; then
  true
else
  die "Template $ECE_TEMPLATE_ID not found."
fi

zc=$(get_zone_count)
log "Selected zone_count=$zc based on allocator capacity inspection."
kb_zc=1
if [ "$zc" -ge 3 ]; then
  kb_zc=2
fi

cat <<JSON_EOF > "$ECE_GEN_DIR/create.json"
{
  "name": "$ECE_DEPLOYMENT_NAME",
  "resources": {
    "elasticsearch": [
      {
        "region": "$ECE_REGION",
        "ref_id": "main-elasticsearch",
        "plan": {
          "deployment_template": {"id": "$ECE_TEMPLATE_ID"},
          "elasticsearch": {
            "version": "$ECE_START_VERSION"
          },
          "cluster_topology": [
            {
              "id": "hot_content",
              "instance_configuration_id": "data.default",
              "zone_count": $zc,
              "node_roles": [
                "master",
                "data_hot",
                "data_content",
                "ingest"
              ],
              "size": {
                "resource": "memory",
                "value": 1024
              }
            }
          ]
        }
      }
    ],
    "kibana": [
      {
        "region": "$ECE_REGION",
        "ref_id": "main-kibana",
        "elasticsearch_cluster_ref_id": "main-elasticsearch",
        "plan": {
          "kibana": {
            "version": "$ECE_START_VERSION"
          },
          "zone_count": $kb_zc,
          "cluster_topology": [
            {
              "instance_configuration_id": "kibana",
              "size": {
                "resource": "memory",
                "value": 1024
              }
            }
          ]
        }
      }
    ]
  }
}
JSON_EOF

log "Submitting create deployment request..."
response=$(curl_ece POST "/api/v1/deployments" -H "Content-Type: application/json" -d @"$ECE_GEN_DIR/create.json")

# Extract generated credentials
es_password=$(echo "$response" | grep '"password"' | head -1 | cut -d'"' -f4)
if [ -z "$es_password" ]; then
  es_password=$(echo "$response" | grep -A 5 '"credentials"' | grep '"password"' | head -1 | cut -d'"' -f4)
fi
dep_id=$(echo "$response" | grep '"id"' | head -1 | cut -d'"' -f4)

if [ -z "$dep_id" ]; then
  die "Failed to create deployment. Response: $(echo "$response" | filter_logs)"
fi

printf '%s\n' "$es_password" > "$ECE_GEN_DIR/elastic_password"
chmod 600 "$ECE_GEN_DIR/elastic_password"
unset es_password response
ok "Deployment created (ID: $dep_id). Credentials saved."

wait_for_deployment_healthy "$dep_id"
maybe_start_app
