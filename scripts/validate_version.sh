#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_stage validate-images

CHECK_KIBANA=true
TARGET_VERS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --es-only)
      CHECK_KIBANA=false
      shift
      ;;
    *)
      TARGET_VERS+=("$1")
      shift
      ;;
  esac
done

check_tag() {
  local image="$1" tag="$2"
  log "Checking ${image}:${tag} on registry…"
  if docker manifest inspect "${image}:${tag}" &>/dev/null; then
    ok "${image}:${tag} — found"
  else
    die "Image tag not found on registry: ${image}:${tag}"
  fi
}

if [[ ${#TARGET_VERS[@]} -eq 0 ]]; then
  baseline="${STACK_VERSION_BASELINE:-$(catalog_baseline)}"
  TARGET_VERS=("$baseline")
  explicit_target="${TARGET_VERSION:-${ES_VERSION_TO:-}}"
  if [[ -n "$explicit_target" && "$explicit_target" != "$baseline" ]]; then
    TARGET_VERS+=("$explicit_target")
  fi
fi

for ver in "${TARGET_VERS[@]}"; do
  log "Validating image tags for Elastic Stack ${ver}…"
  check_tag "docker.elastic.co/elasticsearch/elasticsearch" "$ver"
  if [[ "$CHECK_KIBANA" == "true" ]]; then
    check_tag "docker.elastic.co/kibana/kibana" "$ver"
  fi
done

ok "All image tags valid"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
