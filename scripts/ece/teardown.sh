#!/usr/bin/env bash
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

if [ "${FORCE:-0}" != "1" ]; then
  die "Teardown requires FORCE=1"
fi

if [[ ! "$ECE_DEPLOYMENT_NAME" == eck-flow-* ]]; then
  die "Refusing to teardown deployment not named eck-flow-*: $ECE_DEPLOYMENT_NAME"
fi

stop_local_app_if_present() {
  if [ -f "$ECE_APP_PID_FILE" ] || [ -f "$ECE_GEN_DIR/traffic.pid" ] || [ -f "$ECE_GEN_DIR/traffic.stats" ] || [ -f "$ECE_GEN_DIR/traffic.mode" ]; then
    bash "${ECE_LIB_DIR}/app_stop.sh" --clean
  fi
}

dep_id=$(get_deployment_id)
if [ -z "$dep_id" ]; then
  stop_local_app_if_present
  log "Deployment $ECE_DEPLOYMENT_NAME not found. Nothing to teardown."
  exit 0
fi

stop_local_app_if_present

log "Shutting down deployment $dep_id..."
curl_ece POST "/api/v1/deployments/$dep_id/_shutdown" -o /dev/null
# ECE deployments take time to shut down before they can be deleted. We will just leave it shutting down.
# To actually delete it would take another call to DELETE after it is stopped.
ok "Shutdown initiated for $dep_id."
