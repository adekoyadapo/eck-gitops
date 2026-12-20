#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

CLUSTER="$(normalize_cluster "${CLUSTER:-es01}")"
export CLUSTER
RUN_ID="${RUN_ID:-baseline}"
BASELINE_FILE="${REPO_ROOT}/docs/runs/${RUN_ID}/baseline_docs_${CLUSTER}.json"
if [[ ! -f "$BASELINE_FILE" && "$CLUSTER" == "es01" ]]; then
  BASELINE_FILE="${REPO_ROOT}/docs/runs/${RUN_ID}/baseline_docs.json"
fi

if [[ ! -f "$BASELINE_FILE" ]]; then
  warn "Baseline doc counts not found at ${BASELINE_FILE}. Skipping comparison."
  exit 0
fi

log "Verifying user index doc counts against baseline (${CLUSTER})..."
CURRENT_FILE="${REPO_ROOT}/docs/runs/${RUN_ID}/current_docs_${CLUSTER}.json"
es_api GET "/_cat/indices?format=json&h=index,docs.count" | jq '[.[] | select(
  ((.index | startswith(".")) | not)
  or ((.index | startswith(".ds-")) and ((.index | startswith(".ds-.")) | not))
)]' > "$CURRENT_FILE"

# Filter baseline as well in case an older baseline file included system indices
ERRORS=0
while read -r row; do
  idx=$(echo "$row" | jq -r '.index')
  b_count=$(echo "$row" | jq -r '(.["docs.count"] // "0") | tonumber')
  c_count=$(jq -r --arg idx "$idx" '.[] | select(.index == $idx) | (.["docs.count"] // "0")' "$CURRENT_FILE")

  if [[ -z "$c_count" || "$c_count" == "null" ]]; then
    warn "User index $idx missing in current."
    ERRORS=$((ERRORS + 1))
  elif [[ "$c_count" -lt "$b_count" ]]; then
    warn "User index $idx has $c_count docs, baseline had $b_count."
    ERRORS=$((ERRORS + 1))
  fi
done < <(jq -c '.[] | select(
  ((.index | startswith(".")) | not)
  or ((.index | startswith(".ds-")) and ((.index | startswith(".ds-.")) | not))
)' "$BASELINE_FILE")

if [[ "$ERRORS" -gt 0 ]]; then
  die "Doc count verification failed with $ERRORS errors."
else
  ok "User index doc counts match or exceed baseline."
fi
