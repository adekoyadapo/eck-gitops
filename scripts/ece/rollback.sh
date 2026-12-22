#!/usr/bin/env bash
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

if ! resolve_deployment; then
  die "Deployment $ECE_DEPLOYMENT_NAME not found."
fi
dep_id="$DEP_ID"

log "Rolling back failed/pending plan on $ECE_DEPLOYMENT_NAME ($dep_id)..."

info=$(curl_ece GET "/api/v1/deployments/$dep_id?show_plans=true&show_plan_history=true")
printf '%s' "$info" | python3 "$(dirname "$0")/ece_api.py" rollback-list > "$ECE_GEN_DIR/pending_plans.txt"

if [ -s "$ECE_GEN_DIR/pending_plans.txt" ]; then
  while IFS='|' read -r res_type ref_id; do
    log "Canceling pending plan for $res_type ($ref_id) via DELETE /plan/pending..."
    curl_ece DELETE "/api/v1/deployments/$dep_id/$res_type/$ref_id/plan/pending" >/dev/null
  done < "$ECE_GEN_DIR/pending_plans.txt"
  log "Waiting 10s for pending plan cancellation to settle..."
  sleep 10
  info=$(curl_ece GET "/api/v1/deployments/$dep_id?show_plans=true&show_plan_history=true")
else
  log "No active pending plan found in plan_info.pending."
fi
rm -f "$ECE_GEN_DIR/pending_plans.txt"

needs_rec=$(printf '%s' "$info" | python3 "$(dirname "$0")/ece_api.py" needs-plan-recovery)
if [ "$needs_rec" = "True" ]; then
  log "Deployment plan_info is still unhealthy/failed; submitting clean recovery plan to restore healthy state..."
  printf '%s' "$info" > "$ECE_GEN_DIR/rollback_source_dep.json"
  python3 "$(dirname "$0")/ece_api.py" clean-plan "$ECE_GEN_DIR/rollback_source_dep.json" "$ECE_GEN_DIR/rollback_clean_plan.json"
  curl_ece PUT "/api/v1/deployments/$dep_id" -H "Content-Type: application/json" -d @"$ECE_GEN_DIR/rollback_clean_plan.json" > "$ECE_GEN_DIR/rollback_put_response.json"
  if grep '"errors"' "$ECE_GEN_DIR/rollback_put_response.json" >/dev/null; then
    die "Failed to submit clean recovery plan: $(filter_logs < "$ECE_GEN_DIR/rollback_put_response.json")"
  fi

  ECE_ROLLBACK_TIMEOUT=${ECE_ROLLBACK_TIMEOUT:-300}
  start_time=$(date +%s)
  while true; do
    act=$(curl_ece GET "/api/v1/deployments/$dep_id?show_plans=true")
    still_pending=$(printf '%s' "$act" | python3 "$(dirname "$0")/ece_api.py" check-pending-now)
    still_unhealthy=$(printf '%s' "$act" | python3 "$(dirname "$0")/ece_api.py" needs-plan-recovery)
    if [ "$still_pending" = "False" ] && [ "$still_unhealthy" = "False" ]; then
      break
    fi
    elapsed=$(( $(date +%s) - start_time ))
    if [ "$elapsed" -ge "$ECE_ROLLBACK_TIMEOUT" ]; then
      die "Timeout waiting for rollback recovery plan after ${ECE_ROLLBACK_TIMEOUT}s."
    fi
    sleep 3
  done
fi

ok "Rollback complete; deployment $ECE_DEPLOYMENT_NAME is healthy with no pending plan."
