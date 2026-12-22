#!/usr/bin/env bash
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

log "Running ECE Preflight Checks"

if [[ -z "$ECE_URL" || -z "$ECE_USER" || -z "$ECE_PASSWORD" ]]; then
  die "ECE_URL, ECE_USER, and ECE_PASSWORD must be set in .env"
fi

log "Checking connectivity to ECE API..."
if curl_ece GET "/api/v1/platform" -o /dev/null -w "%{http_code}" | grep '200' >/dev/null; then
  ok "ECE API reachable"
else
  die "Could not connect to ECE at $ECE_URL"
fi

log "Checking installed stack versions..."
versions_json=$(curl_ece GET "/api/v1/regions/$ECE_REGION/stack/versions")

check_version() {
  local v=$1
  if printf '%s' "$versions_json" | grep "\"version\" : \"$v\"" >/dev/null; then
    true
  else
    local installed
    installed=$(printf '%s' "$versions_json" | grep '"version"' | cut -d'"' -f4 | sort -u | xargs)
    die "Stack version $v is NOT installed on ECE. Installed versions: $installed"
  fi
}

base_ver="$ECE_START_VERSION"
if [ -z "$ECE_CALLER_START_VERSION" ] && resolve_deployment; then
  dep_info=$(curl_ece GET "/api/v1/deployments/$DEP_ID")
  live_versions=$(printf '%s' "$dep_info" | python3 "$(dirname "$0")/ece_api.py" get-versions)
  live_es="${live_versions%%|*}"
  if [ -n "$live_es" ] && [ "$live_es" != "unknown" ]; then
    base_ver="$live_es"
    log "Active deployment: $ECE_DEPLOYMENT_NAME ($DEP_ID) currently at version $base_ver"
  fi
fi

check_version "$base_ver"
allowed=$(printf '%s' "$versions_json" | python3 "$(dirname "$0")/ece_api.py" allowed-versions "$base_ver")
log "Allowed upgrade hops from $base_ver: ${allowed:-none}"

if [[ -n "$ECE_TARGET_VERSION" ]]; then
  check_version "$ECE_TARGET_VERSION"

  if [[ "$ECE_TARGET_VERSION" == "$base_ver" ]]; then
    die "Target version ($ECE_TARGET_VERSION) must be different from current version ($base_ver). Allowed hops from $base_ver: $allowed"
  fi

  valid=0
  IFS=',' read -ra ADDR <<< "$allowed"
  for a in "${ADDR[@]}"; do
    if [[ "$a" == "$ECE_TARGET_VERSION" ]]; then
      valid=1
      break
    fi
  done

  if [ "$valid" -eq 0 ]; then
    die "ECE refused upgrade path. $base_ver can only be upgraded to: $allowed"
  fi
fi
ok "Required stack versions are installed and upgrade path is valid."

log "Checking allocators for zone topology..."
zc=$(get_zone_count)
ok "Zone decision: $zc healthy allocator zone(s) available."

ok "ECE Preflight successful."
