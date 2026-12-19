#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

log "Running upgrade preflight..."

# Check deprecations
log "Checking Elasticsearch deprecation API..."
if ! RES=$(es_api GET "/_migration/deprecations"); then
  warn "Failed to query deprecations API"
else
  CRITICAL=$(echo "$RES" | jq '[.[] | select(.level == "critical")] | length' 2>/dev/null || echo 0)
  if [[ "$CRITICAL" -gt 0 ]]; then
    die "Found $CRITICAL critical deprecation warnings. Resolve before upgrading."
  else
    ok "No critical deprecation warnings found."
  fi
fi

# Capture baseline doc counts
RUN_ID="${RUN_ID:-baseline}"
mkdir -p "${REPO_ROOT}/docs/runs/${RUN_ID}"
BASELINE_FILE="${REPO_ROOT}/docs/runs/${RUN_ID}/baseline_docs.json"

log "Capturing baseline doc counts..."
if ! RES=$(es_api GET "/_cat/indices?format=json&h=index,docs.count"); then
  warn "Failed to query index doc counts"
else
  echo "$RES" > "$BASELINE_FILE"
  ok "Saved baseline doc counts to ${BASELINE_FILE}"
fi
