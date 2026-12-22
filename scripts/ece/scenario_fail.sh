#!/usr/bin/env bash
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

if ! resolve_deployment; then
  die "Deployment $ECE_DEPLOYMENT_NAME not found."
fi
dep_id="$DEP_ID"

ECE_SCENARIO_TIMEOUT=${ECE_SCENARIO_TIMEOUT:-${ECE_POLL_TIMEOUT:-600}}
log "Triggering a failed plan on $ECE_DEPLOYMENT_NAME ($dep_id) with ECE_SCENARIO_TIMEOUT=${ECE_SCENARIO_TIMEOUT}s..."

info=$(curl_ece GET "/api/v1/deployments/$dep_id?show_plans=true&show_plan_history=true")
printf '%s' "$info" > "$ECE_GEN_DIR/pre_fail_dep.json"
cp "$ECE_GEN_DIR/pre_fail_dep.json" "$ECE_GEN_DIR/current_dep.json"

pre_versions=$(printf '%s' "$info" | python3 "$(dirname "$0")/ece_api.py" get-versions)
log "Pre-scenario versions: ES=${pre_versions%%|*}, KB=${pre_versions#*|}"

python3 "$(dirname "$0")/ece_api.py" fail-plan "$ECE_GEN_DIR/pre_fail_dep.json" "$ECE_GEN_DIR/fail_plan.json"

ts=$(date +%Y%m%d-%H%M%S)
run_dir="$ECE_GEN_DIR/runs/fail-$ts"
mkdir -p "$run_dir"
cp "$ECE_GEN_DIR/fail_plan.json" "$run_dir/fail_plan.json"

log "Submitting failing plan change (elasticsearch.user_settings_yaml: 'this.setting.does.not.exist: \"true\"')..."
curl_ece PUT "/api/v1/deployments/$dep_id" -H "Content-Type: application/json" -d @"$ECE_GEN_DIR/fail_plan.json" > "$ECE_GEN_DIR/fail_response.json"
if grep '"errors"' "$ECE_GEN_DIR/fail_response.json" >/dev/null; then
  die "Plan was rejected immediately by schema validation: $(filter_logs < "$ECE_GEN_DIR/fail_response.json")"
fi
log "Plan accepted by ECE API. Polling execution within ${ECE_SCENARIO_TIMEOUT}s time box..."

start_time=$(date +%s)
last_running=""
last_zones=""
last_step_msg=""

while true; do
  act=$(curl_ece GET "/api/v1/deployments/$dep_id?show_plan_logs=true&show_plans=true&show_plan_history=true")
  printf '%s' "$act" > "$ECE_GEN_DIR/fail_activity.json"

  summary=$(python3 "$(dirname "$0")/ece_api.py" inspect-plan "$ECE_GEN_DIR/fail_activity.json" 2>/dev/null || echo "{}")
  running_steps=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(",".join(d.get("running_steps") or []))' 2>/dev/null || true)
  zones_line=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(" ".join(d.get("zones") or []))' 2>/dev/null || true)
  step_msg=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); steps=[s for s in (d.get("all_steps") or []) if s.get("resource")=="elasticsearch"]; print((steps[-1].get("step_id","") + ": " + steps[-1].get("message","")) if steps else "")' 2>/dev/null || true)
  overall_healthy=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("overall_healthy", False))' 2>/dev/null || echo "False")
  any_pending=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("any_pending", False))' 2>/dev/null || echo "False")
  error_msg=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print((d.get("es_attempt") or {}).get("error") or "")' 2>/dev/null || true)
  failed_sid=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print((d.get("es_attempt") or {}).get("failed_step_id") or "")' 2>/dev/null || true)
  ftype=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print((d.get("es_attempt") or {}).get("failure_type") or "")' 2>/dev/null || true)
  att_id=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print((d.get("es_attempt") or {}).get("attempt_id") or "")' 2>/dev/null || true)
  att_start=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print((d.get("es_attempt") or {}).get("started_at") or "")' 2>/dev/null || true)
  att_end=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print((d.get("es_attempt") or {}).get("ended_at") or "")' 2>/dev/null || true)
  inst_rev=$(printf '%s' "$summary" | python3 -c 'import json,sys; d=json.load(sys.stdin); print((d.get("es_attempt") or {}).get("instance_reverted", False))' 2>/dev/null || echo "False")

  if [ -n "$running_steps" ] && [ "$running_steps" != "$last_running" ]; then
    log "Steps running: $running_steps (healthy: $overall_healthy, pending: $any_pending)"
    last_running="$running_steps"
  fi
  if [ -n "$step_msg" ] && [ "$step_msg" != "$last_step_msg" ]; then
    log "ES step detail: $step_msg"
    last_step_msg="$step_msg"
  fi
  if [ -n "$zones_line" ] && [ "$zones_line" != "$last_zones" ]; then
    log "Topology state: $zones_line"
    last_zones="$zones_line"
  fi

  current_time=$(date +%s)
  elapsed=$((current_time - start_time))

  if [ -n "$error_msg" ]; then
    cp "$ECE_GEN_DIR/fail_activity.json" "$run_dir/fail_activity.json"
    ok "Plan attempt $att_id failed after ${elapsed}s (started: $att_start, ended: ${att_end:-in-flight})."
    log "Failing step_id: ${failed_sid:-unknown} | failure_type: ${ftype:-none} | instance_reverted: $inst_rev"
    log "Error text: $error_msg"
    python3 "$(dirname "$0")/ece_api.py" print-steps "$run_dir/fail_activity.json"
    break
  fi

  if [ "$overall_healthy" = "True" ] && [ "$any_pending" = "False" ] && [ "$elapsed" -ge 10 ]; then
    die "Plan succeeded unexpectedly."
  fi

  if [ "$elapsed" -ge "$ECE_SCENARIO_TIMEOUT" ]; then
    cp "$ECE_GEN_DIR/fail_activity.json" "$run_dir/fail_activity.json"
    warn "Time box (${ECE_SCENARIO_TIMEOUT}s) reached while plan was still in flight (last steps: $running_steps, pending: $any_pending)."
    break
  fi

  sleep 5
done

log "Checking Elasticsearch data-plane availability..."
if [ -f "$ECE_GEN_DIR/elastic_password" ]; then
  es_pw=$(tr -d '\r\n' < "$ECE_GEN_DIR/elastic_password")
  es_endpoint=$(printf '%s' "$act" | python3 "$(dirname "$0")/ece_api.py" extract-endpoint)
  es_url="https://${es_endpoint}:9243"
  health=$(curl -m 10 -sS -k -u "elastic:$es_pw" "$es_url/_cluster/health" | grep -o '"status":"[^"]*"' | cut -d'"' -f4 || echo "unreachable")
  log "Elasticsearch /_cluster/health status: $health"
fi

log "Waiting 30s within time box to observe post-failure control-plane state..."
sleep 30
act_after=$(curl_ece GET "/api/v1/deployments/$dep_id?show_plan_logs=true&show_plans=true&show_plan_history=true")
printf '%s' "$act_after" > "$run_dir/fail_activity_after_30s.json"
pending_now=$(printf '%s' "$act_after" | python3 "$(dirname "$0")/ece_api.py" check-pending-now)
needs_rec=$(printf '%s' "$act_after" | python3 "$(dirname "$0")/ece_api.py" needs-plan-recovery)
post_vers=$(printf '%s' "$act_after" | python3 "$(dirname "$0")/ece_api.py" get-versions)

log "Post-30s control-plane check: pending=$pending_now, needs_plan_recovery=$needs_rec, live_versions=ES:${post_vers%%|*}/KB:${post_vers#*|}"
if [ "$pending_now" = "True" ]; then
  log "Observation: ECE did NOT clear the pending plan automatically; plan remains pending and requires manual cancellation (make ece-rollback)."
elif [ "$needs_rec" = "True" ]; then
  log "Observation: ECE reverted the mutated container so ES stayed running on ${post_vers%%|*}, but ECE did NOT restore a healthy deployment plan (plan_info remains failed/unhealthy with the bad plan in current); manual recovery (make ece-rollback) is required."
else
  ok "Observation: Deployment plan_info is healthy with no pending plan."
fi
