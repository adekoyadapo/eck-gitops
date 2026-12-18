#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

check_tag() {
  local image="$1" tag="$2"
  log "Checking ${image}:${tag} on registry…"
  if docker manifest inspect "${image}:${tag}" &>/dev/null; then
    ok "${image}:${tag} — found"
  else
    die "Image tag not found on registry: ${image}:${tag}"
  fi
}

if [[ $# -ge 1 && -n "${1:-}" ]]; then
  TARGET_VERS=("$1")
else
  TARGET_VERS=("${ES_VERSION_FROM:-9.5.3}" "${ES_VERSION_TO:-9.6.0}")
fi

for ver in "${TARGET_VERS[@]}"; do
  log "Validating image tags for Elastic Stack ${ver}…"
  check_tag "docker.elastic.co/elasticsearch/elasticsearch" "$ver"
  check_tag "docker.elastic.co/kibana/kibana" "$ver"
done

ok "All image tags valid"
