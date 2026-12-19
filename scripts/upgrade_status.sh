#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

log "=== UPGRADE STATUS ==="

log "1. Argo CD Status:"
ARGOCD_BIN="${ARGOCD_BIN:-argocd}"
if ! command -v "${ARGOCD_BIN}" >/dev/null 2>&1; then
  ARGOCD_BIN="${REPO_ROOT}/generated/bin/argocd"
fi
if [[ -x "${ARGOCD_BIN}" ]] || command -v "${ARGOCD_BIN}" >/dev/null 2>&1; then
  "${ARGOCD_BIN}" app get "${ARGOCD_APP_NAME:-eck-gitops}" | grep -E '^Sync Status:|^Health Status:' || true
else
  warn "Argo CD CLI not found."
fi

print_cluster_status() {
  local c="$1"
  log "Elasticsearch (${c}) Health & Versions:"
  if RES=$(CLUSTER="$c" es_api GET "/" 2>/dev/null); then
    VER=$(echo "$RES" | jq -r '.version.number' 2>/dev/null || echo "unknown")
    echo "  Cluster Version: $VER"
  else
    echo "  Cluster Version: unreachable"
  fi
  if RES=$(CLUSTER="$c" es_api GET "/_cluster/health" 2>/dev/null); then
    HLT=$(echo "$RES" | jq -r '.status' 2>/dev/null || echo "unknown")
    echo "  Cluster Health:  $HLT"
  else
    echo "  Cluster Health:  unreachable"
  fi
  if RES=$(CLUSTER="$c" es_api GET "/_nodes?filter_path=nodes.*.version" 2>/dev/null); then
    echo "  Node Versions:"
    echo "$RES" | jq -r '.nodes[] | .version' | sort | uniq -c | awk '{print "    - " $2 " (" $1 " nodes)"}'
  fi
  local repo="${SNAPSHOT_REPO:-minio-s3}"
  if RES=$(CLUSTER="$c" es_api GET "/_snapshot/${repo}/_all" 2>/dev/null); then
    LAST_SNAP=$(echo "$RES" | jq -r '.snapshots | sort_by(.start_time_in_millis) | last | .snapshot // "none"' 2>/dev/null || echo "none")
    echo "  Last Snapshot (${repo}): $LAST_SNAP"
  else
    echo "  Snapshot Repository: unreachable or not configured"
  fi
}

print_cluster_status "es01"
print_cluster_status "es02"

log "Kibana (kb01) Status:"
if RES=$(kb_api GET "/api/status" 2>/dev/null); then
  KVER=$(echo "$RES" | jq -r '.version.number' 2>/dev/null || echo "unknown")
  KHLT=$(echo "$RES" | jq -r '.status.overall.level // .status.overall.state' 2>/dev/null || echo "unknown")
  echo "  Version: $KVER"
  echo "  Health:  $KHLT"
else
  echo "  Unreachable"
fi
