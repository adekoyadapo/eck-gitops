#!/usr/bin/env bash
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

log "Syntax checking scripts/ece/*.sh..."
for f in scripts/ece/*.sh; do
  /bin/bash -n "$f"
done
ok "Bash syntax check passed."

log "Running shellcheck..."
if command -v shellcheck >/dev/null; then
  shellcheck -x scripts/ece/*.sh
  ok "Shellcheck passed."
else
  warn "shellcheck not found, skipping."
fi

log "Running make dry-run..."
make -n ece-up >/dev/null
ok "make dry-run passed."
