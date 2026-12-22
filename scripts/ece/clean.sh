#!/usr/bin/env bash
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

log "Cleaning up old/failed eck-flow-* deployments..."

deps=$(curl_ece GET "/api/v1/deployments")

printf '%s' "$deps" | python3 "${ECE_LIB_DIR}/ece_api.py" clean-list > "$ECE_GEN_DIR/deps_to_clean.txt"

removed_target=0
while IFS='|' read -r id name; do
  if [ -z "$id" ]; then continue; fi
  if [ "$name" = "$ECE_DEPLOYMENT_NAME" ]; then
    removed_target=1
  fi
  log "Found leftover deployment $name (ID: $id). Shutting down..."
  curl_ece POST "/api/v1/deployments/$id/_shutdown" -H "Content-Type: application/json" >/dev/null || true
  sleep 5
  log "Deleting $name (ID: $id)..."
  curl_ece DELETE "/api/v1/deployments/$id" >/dev/null || true
done < "$ECE_GEN_DIR/deps_to_clean.txt"

rm -f "$ECE_GEN_DIR/deps_to_clean.txt"

active_id=$(get_deployment_id)
if [ "$removed_target" -eq 1 ] || [ -z "$active_id" ]; then
  if [ -f "$ECE_APP_PID_FILE" ] || [ -f "$ECE_GEN_DIR/traffic.pid" ] || [ -f "$ECE_GEN_DIR/traffic.stats" ] || [ -f "$ECE_GEN_DIR/traffic.mode" ]; then
    bash "${ECE_LIB_DIR}/app_stop.sh" --clean
  fi
fi

ok "Cleanup complete."
