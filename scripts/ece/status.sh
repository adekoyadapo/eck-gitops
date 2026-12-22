#!/usr/bin/env bash
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

print_app_status() {
  local app_url running_pid="" health="" live_mode="" mode_resp="" hz_resp=""
  app_url="$(ece_app_url)"
  if running_pid=$(ece_app_running_pid); then
    hz_resp=$(curl -fsS --connect-timeout 2 --max-time 3 "${app_url}/healthz" 2>/dev/null || true)
    case "$hz_resp" in
      *'"ok"'*) health="healthy" ;;
      *) health="degraded" ;;
    esac
    mode_resp=$(curl -fsS --connect-timeout 2 --max-time 3 "${app_url}/mode" 2>/dev/null || true)
    if [ -n "$mode_resp" ]; then
      live_mode=$(printf '%s' "$mode_resp" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("mode",""))' 2>/dev/null || true)
    fi
  fi
  python3 "${ECE_LIB_DIR}/ece_api.py" app-status \
    --gen-dir "$ECE_GEN_DIR" \
    --app-url "$app_url" \
    --running-pid "$running_pid" \
    --health "$health" \
    --live-mode "$live_mode"
}

if [ "${ECE_STATUS_APP_ONLY:-0}" = "1" ]; then
  print_app_status
  exit 0
fi

if ! resolve_deployment; then
  echo "Deployment $ECE_DEPLOYMENT_NAME not found."
  print_app_status
  exit 0
fi

listing_file="$ECE_GEN_DIR/status_deployments.json"
detail_file="$ECE_GEN_DIR/status_detail.json"
curl_ece GET "/api/v1/deployments?show_metadata=true" > "$listing_file"
curl_ece GET "/api/v1/deployments/$DEP_ID?show_plans=true" > "$detail_file"

python3 "${ECE_LIB_DIR}/ece_api.py" status-summary "$detail_file" --listing "$listing_file"
rm -f "$listing_file" "$detail_file"
print_app_status
