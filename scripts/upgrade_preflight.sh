#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

CLUSTER="$(normalize_cluster "${CLUSTER:-es01}")"
export CLUSTER
log "Running upgrade preflight for ${CLUSTER}..."

# Check deprecations
log "Checking Elasticsearch deprecation API (${CLUSTER})..."
if ! RES=$(es_api GET "/_migration/deprecations"); then
  warn "Failed to query deprecations API"
else
  CRITICAL=$(echo "$RES" | jq '[.. | .level? // empty | select(. == "critical")] | length' 2>/dev/null || echo 0)
  if [[ "$CRITICAL" -gt 0 ]]; then
    die "Found $CRITICAL critical deprecation warnings on ${CLUSTER}. Resolve before upgrading."
  else
    ok "No critical deprecation warnings found on ${CLUSTER}."
  fi
fi

# Capture baseline user/workload doc counts (exclude internal Kibana/ES system indices
# like .internal.alerts-* or .kibana_* that Kibana legitimately migrates across major upgrades).
RUN_ID="${RUN_ID:-baseline}"
mkdir -p "${REPO_ROOT}/docs/runs/${RUN_ID}"
BASELINE_FILE="${REPO_ROOT}/docs/runs/${RUN_ID}/baseline_docs_${CLUSTER}.json"

log "Capturing baseline user index doc counts for ${CLUSTER}..."
if ! RES=$(es_api GET "/_cat/indices?format=json&h=index,docs.count"); then
  warn "Failed to query index doc counts"
else
  echo "$RES" | jq '[.[] | select(
    ((.index | startswith(".")) | not)
    or ((.index | startswith(".ds-")) and ((.index | startswith(".ds-.")) | not))
  )]' > "$BASELINE_FILE"
  if [[ "$CLUSTER" == "es01" ]]; then
    cp "$BASELINE_FILE" "${REPO_ROOT}/docs/runs/${RUN_ID}/baseline_docs.json"
  fi
  ok "Saved baseline user index doc counts to ${BASELINE_FILE}"
fi
