#!/usr/bin/env bash
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

log "Starting ECE upgrade chain: $ECE_PATH"
for target in $ECE_PATH; do
  log "==> Hop to $target"
  export ECE_TARGET_VERSION=$target
  bash scripts/ece/upgrade.sh
done
ok "Chain complete."
