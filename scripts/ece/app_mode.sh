#!/usr/bin/env bash
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

mode="${MODE:-${ECE_TRAFFIC_MODE:-offpeak}}"
if [ "$mode" != "offpeak" ] && [ "$mode" != "peak" ]; then
  die "Usage: make ece-app-mode MODE=offpeak|peak"
fi

mkdir -p "$ECE_GEN_DIR"
printf '%s\n' "$mode" > "$ECE_GEN_DIR/traffic.mode"

if ece_app_running_pid >/dev/null 2>&1; then
  app_url="$(ece_app_url)"
  curl -fsS --connect-timeout 2 --max-time 3 -X PUT \
    -H "Content-Type: application/json" \
    -d "{\"mode\":\"${mode}\"}" \
    "${app_url}/mode" >/dev/null 2>&1 || true
fi

ok "Traffic mode set to $mode."
