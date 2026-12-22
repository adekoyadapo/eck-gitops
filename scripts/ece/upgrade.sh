#!/usr/bin/env bash
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

if [ -z "$ECE_TARGET_VERSION" ]; then
  die "ECE_TARGET_VERSION is required for ece-upgrade."
fi

if ! resolve_deployment; then
  die "Deployment $ECE_DEPLOYMENT_NAME not found."
fi
dep_id="$DEP_ID"

info=$(curl_ece GET "/api/v1/deployments/$dep_id?show_plans=true&show_plan_history=true")

versions=$(printf '%s' "$info" | python3 "$(dirname "$0")/ece_api.py" get-versions)
es_ver=$(echo "$versions" | cut -d'|' -f1)
kb_ver=$(echo "$versions" | cut -d'|' -f2)

versions_json=$(curl_ece GET "/api/v1/regions/$ECE_REGION/stack/versions")
allowed=$(printf '%s' "$versions_json" | python3 "$(dirname "$0")/ece_api.py" allowed-versions "$es_ver")

valid=0
IFS=',' read -ra ADDR <<< "$allowed"
for a in "${ADDR[@]}"; do
  if [[ "$a" == "$ECE_TARGET_VERSION" ]]; then
    valid=1
    break
  fi
done

if [ "$valid" -eq 0 ]; then
  die "ECE refused upgrade path. Current version $es_ver can only be upgraded to: $allowed"
fi

log "Upgrading $ECE_DEPLOYMENT_NAME ($dep_id) from ES=$es_ver / KB=$kb_ver to $ECE_TARGET_VERSION..."

printf '%s' "$info" > "$ECE_GEN_DIR/current_dep.json"
python3 "$(dirname "$0")/ece_api.py" modify-plan "$ECE_GEN_DIR/current_dep.json" "$ECE_TARGET_VERSION" "$ECE_GEN_DIR/upgrade.json"

ts=$(date +%Y%m%d-%H%M%S)
run_dir="$ECE_GEN_DIR/runs/$ts"
mkdir -p "$run_dir"
cp "$ECE_GEN_DIR/upgrade.json" "$run_dir/upgrade_request.json"

log "Submitting plan change..."
curl_ece PUT "/api/v1/deployments/$dep_id" -H "Content-Type: application/json" -d @"$ECE_GEN_DIR/upgrade.json" > "$ECE_GEN_DIR/put_response.json"
if grep '"errors"' "$ECE_GEN_DIR/put_response.json" >/dev/null; then
  die "Failed to submit plan change: $(filter_logs < "$ECE_GEN_DIR/put_response.json")"
fi

sleep 2

ECE_POLL_TIMEOUT=${ECE_POLL_TIMEOUT:-1800}
start_time=$(date +%s)
last_running=""
last_zones=""
seen_pending=0

while true; do
  act=$(curl_ece GET "/api/v1/deployments/$dep_id?show_plan_logs=true&show_plans=true&show_plan_history=true")
  printf '%s' "$act" > "$ECE_GEN_DIR/current_activity.json"

  summary=$(python3 "$(dirname "$0")/ece_api.py" inspect-plan "$ECE_GEN_DIR/current_activity.json" 2>/dev/null || echo "{}")
  running_steps=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(",".join(d.get("running_steps") or []))' 2>/dev/null || true)
  zones_line=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(" ".join(d.get("zones") or []))' 2>/dev/null || true)
  overall_healthy=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("overall_healthy", False))' 2>/dev/null || echo "False")
  any_pending=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("any_pending", False))' 2>/dev/null || echo "False")
  error_msg=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print((d.get("es_attempt") or {}).get("error") or "")' 2>/dev/null || true)
  failed_sid=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print((d.get("es_attempt") or {}).get("failed_step_id") or "")' 2>/dev/null || true)

  if [ "$any_pending" = "True" ]; then
    seen_pending=1
  fi

  if [ -n "$running_steps" ] && [ "$running_steps" != "$last_running" ]; then
    log "Steps running: $running_steps (healthy: $overall_healthy)"
    last_running="$running_steps"
  fi

  if [ -n "$zones_line" ] && [ "$zones_line" != "$last_zones" ]; then
    log "Topology state: $zones_line"
    last_zones="$zones_line"
  fi

  if [ -n "$error_msg" ]; then
    cp "$ECE_GEN_DIR/current_activity.json" "$run_dir/final_activity.json"
    die "Plan failed at step ${failed_sid:-unknown}: $error_msg"
  fi

  current_time=$(date +%s)
  elapsed=$((current_time - start_time))

  if [ "$overall_healthy" = "True" ] && [ "$any_pending" = "False" ] && { [ "$seen_pending" -eq 1 ] || [ "$elapsed" -ge 8 ]; }; then
    check_vers=$(printf '%s' "$act" | python3 "$(dirname "$0")/ece_api.py" get-versions)
    cur_es="${check_vers%%|*}"
    cur_kb="${check_vers#*|}"
    if [ "$cur_es" = "$ECE_TARGET_VERSION" ] && [ "$cur_kb" = "$ECE_TARGET_VERSION" ]; then
      cp "$ECE_GEN_DIR/current_activity.json" "$run_dir/final_activity.json"
      python3 "$(dirname "$0")/ece_api.py" print-steps "$run_dir/final_activity.json"
      ok "Upgrade complete and healthy in ${elapsed}s."
      break
    fi
  fi

  if [ "$elapsed" -gt "$ECE_POLL_TIMEOUT" ]; then
    cp "$ECE_GEN_DIR/current_activity.json" "$run_dir/final_activity.json"
    die "Timeout waiting for upgrade to complete after ${ECE_POLL_TIMEOUT}s (Last steps: $last_running)"
  fi

  sleep 4
done

log "Verifying target version..."
act=$(curl_ece GET "/api/v1/deployments/$dep_id")
versions=$(printf '%s' "$act" | python3 "$(dirname "$0")/ece_api.py" get-versions)
es_ver=$(echo "$versions" | cut -d'|' -f1)
kb_ver=$(echo "$versions" | cut -d'|' -f2)

if [ "$es_ver" = "$ECE_TARGET_VERSION" ] && [ "$kb_ver" = "$ECE_TARGET_VERSION" ]; then
  ok "Elasticsearch ($es_ver) and Kibana ($kb_ver) successfully upgraded to $ECE_TARGET_VERSION."
else
  die "Version mismatch. Expected $ECE_TARGET_VERSION. Found ES: $es_ver, KB: $kb_ver."
fi
