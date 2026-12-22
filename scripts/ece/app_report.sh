#!/usr/bin/env bash
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

if [ ! -f "$ECE_GEN_DIR/traffic.stats" ]; then
  die "No traffic stats found at $ECE_GEN_DIR/traffic.stats."
fi

log "Traffic Report:"
python3 "$(dirname "$0")/ece_api.py" app-report < "$ECE_GEN_DIR/traffic.stats"
