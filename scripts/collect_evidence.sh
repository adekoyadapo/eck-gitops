#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_COLLECT_RUN_ID="${RUN_ID:-}"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

if [[ -n "${1:-}" ]]; then
  RUN_ID="$1"
elif [[ -n "$_COLLECT_RUN_ID" ]]; then
  RUN_ID="$_COLLECT_RUN_ID"
elif [[ -z "${RUN_ID:-}" ]]; then
  RUN_ID="$(date +%Y%m%d-%H%M%S)"
fi
export RUN_ID

RUN_DIR="${REPO_ROOT}/docs/runs/${RUN_ID}"
mkdir -p "${RUN_DIR}"

log "Collecting evidence for RUN_ID=${RUN_ID} into ${RUN_DIR}..."

# 1. Run Metadata
log "1. Recording run metadata..."
GIT_COMMIT="$(git rev-parse HEAD 2>/dev/null || echo "unknown")"
GIT_BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")"
COLLECTED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
jq -n \
  --arg run_id "${RUN_ID}" \
  --arg commit "${GIT_COMMIT}" \
  --arg branch "${GIT_BRANCH}" \
  --arg collected_at "${COLLECTED_AT}" \
  --arg cluster "${CLUSTER_NAME:-eck-gitops}" \
  '{run_id: $run_id, collected_at: $collected_at, git_commit: $commit, git_branch: $branch, cluster: $cluster}' \
  > "${RUN_DIR}/run-meta.json"

# 2. ES and Kibana versions
log "2. Gathering Elasticsearch and Kibana versions..."
ES_ROOT=""
ES_VER="unknown"
if ES_ROOT=$(es_api GET "/" 2>/dev/null); then
  echo "$ES_ROOT" > "${RUN_DIR}/es-version.json"
  ES_VER=$(echo "$ES_ROOT" | jq -r '.version.number // "unknown"' 2>/dev/null || echo "unknown")
else
  warn "Elasticsearch root endpoint unreachable"
  echo '{"error": "unreachable"}' > "${RUN_DIR}/es-version.json"
fi

if ES_NODES=$(es_api GET "/_nodes?filter_path=nodes.*.name,nodes.*.version,nodes.*.roles" 2>/dev/null); then
  echo "$ES_NODES" > "${RUN_DIR}/es-nodes-versions.json"
fi

KB_VER="unknown"
KB_STATE="unknown"
if KB_STATUS=$(kb_api GET "/api/status" 2>/dev/null); then
  echo "$KB_STATUS" > "${RUN_DIR}/kibana-status.json"
  KB_VER=$(echo "$KB_STATUS" | jq -r '.version.number // "unknown"' 2>/dev/null || echo "unknown")
  KB_STATE=$(echo "$KB_STATUS" | jq -r '.status.overall.state // "unknown"' 2>/dev/null || echo "unknown")
else
  warn "Kibana status endpoint unreachable"
  echo '{"error": "unreachable"}' > "${RUN_DIR}/kibana-status.json"
fi

jq -n \
  --arg es_ver "$ES_VER" \
  --arg kb_ver "$KB_VER" \
  --arg kb_state "$KB_STATE" \
  '{elasticsearch: {version: $es_ver}, kibana: {version: $kb_ver, state: $kb_state}}' \
  > "${RUN_DIR}/versions.json"

cat <<EOF > "${RUN_DIR}/versions.txt"
Elasticsearch Version: ${ES_VER}
Kibana Version:        ${KB_VER} (${KB_STATE})
EOF

# 3. Cluster Health
log "3. Gathering Elasticsearch _cluster/health..."
if HLT=$(es_api GET "/_cluster/health?pretty" 2>/dev/null); then
  echo "$HLT" > "${RUN_DIR}/cluster-health.json"
else
  warn "Failed to query _cluster/health"
  echo '{"error": "unreachable"}' > "${RUN_DIR}/cluster-health.json"
fi

# 4. Shards (_cat/shards)
log "4. Gathering _cat/shards..."
if SHARDS_TXT=$(es_api GET "/_cat/shards?v" 2>/dev/null); then
  echo "$SHARDS_TXT" > "${RUN_DIR}/cat-shards.txt"
else
  warn "Failed to query _cat/shards (text)"
  echo "unreachable" > "${RUN_DIR}/cat-shards.txt"
fi

if SHARDS_JSON=$(es_api GET "/_cat/shards?format=json&pretty" 2>/dev/null); then
  echo "$SHARDS_JSON" > "${RUN_DIR}/cat-shards.json"
fi

# 5. ILM Explain
log "5. Gathering ILM explain..."
if ILM=$(es_api GET "/*/_ilm/explain?pretty" 2>/dev/null); then
  echo "$ILM" > "${RUN_DIR}/ilm-explain.json"
else
  warn "Failed to query /*/_ilm/explain"
  echo '{"error": "unreachable"}' > "${RUN_DIR}/ilm-explain.json"
fi

# 6. Snapshot List
log "6. Gathering snapshot list..."
REPO_NAME="${SNAPSHOT_REPO:-minio-s3}"
if SNAPS=$(es_api GET "/_snapshot/_all/_all?pretty" 2>/dev/null); then
  echo "$SNAPS" > "${RUN_DIR}/snapshots.json"
elif SNAPS=$(es_api GET "/_snapshot/${REPO_NAME}/_all?pretty" 2>/dev/null); then
  echo "$SNAPS" > "${RUN_DIR}/snapshots.json"
elif SNAPS=$(es_api GET "/_snapshot/eck-snapshots/_all?pretty" 2>/dev/null); then
  echo "$SNAPS" > "${RUN_DIR}/snapshots.json"
else
  warn "Failed to query snapshots"
  echo '{"error": "unreachable"}' > "${RUN_DIR}/snapshots.json"
fi

# 7. Argo CD Application Status
log "7. Gathering Argo CD application status..."
ARGOCD_APP="${ARGOCD_APP_NAME:-eck-gitops}"
ARGOCD_NS="${ARGOCD_NAMESPACE:-argocd}"

if kctl -n "$ARGOCD_NS" get application "$ARGOCD_APP" -o json >/dev/null 2>&1; then
  kctl -n "$ARGOCD_NS" get application "$ARGOCD_APP" -o json \
    | jq 'del(.spec.source.repoURL? | select(. and contains("@")))' \
    > "${RUN_DIR}/argocd-app.json" || true
  kctl -n "$ARGOCD_NS" get application "$ARGOCD_APP" > "${RUN_DIR}/argocd-app-status.txt" 2>&1 || true
else
  warn "Argo CD application ${ARGOCD_APP} not found via kubectl"
  echo '{"error": "not found"}' > "${RUN_DIR}/argocd-app.json"
  echo "Argo CD application ${ARGOCD_APP} not found" > "${RUN_DIR}/argocd-app-status.txt"
fi

ARGOCD_BIN="${ARGOCD_BIN:-argocd}"
if ! command -v "${ARGOCD_BIN}" >/dev/null 2>&1; then
  ARGOCD_BIN="${REPO_ROOT}/generated/bin/argocd"
fi
if [[ -x "${ARGOCD_BIN}" ]] || command -v "${ARGOCD_BIN}" >/dev/null 2>&1; then
  "${ARGOCD_BIN}" app get "${ARGOCD_APP}" >> "${RUN_DIR}/argocd-app-status.txt" 2>/dev/null || true
fi

# 8. Kubectl Events
log "8. Gathering kubectl events..."
STACK_NS="${STACK_NAMESPACE:-elastic-stack}"
if kctl cluster-info >/dev/null 2>&1; then
  kctl get events -A --sort-by='.metadata.creationTimestamp' > "${RUN_DIR}/kubectl-events.txt" 2>/dev/null || \
    kctl -n "$STACK_NS" get events --sort-by='.metadata.creationTimestamp' > "${RUN_DIR}/kubectl-events.txt" 2>/dev/null || \
    echo "No events found" > "${RUN_DIR}/kubectl-events.txt"
else
  warn "kubectl cluster unreachable"
  echo "kubectl cluster unreachable" > "${RUN_DIR}/kubectl-events.txt"
fi

# 9. Traffic Report
log "9. Gathering traffic report..."
if [[ -f "${RUN_DIR}/app-stats-report-pre-to-post.json" ]]; then
  cp "${RUN_DIR}/app-stats-report-pre-to-post.json" "${RUN_DIR}/traffic-report.json"
elif [[ -f "${RUN_DIR}/app-stats-pre.json" && -f "${RUN_DIR}/app-stats-post.json" && -x "${SCRIPT_DIR}/traffic.sh" ]]; then
  RUN_ID="${RUN_ID}" "${SCRIPT_DIR}/traffic.sh" report pre post >/dev/null 2>&1 || true
  if [[ -f "${RUN_DIR}/app-stats-report-pre-to-post.json" ]]; then
    cp "${RUN_DIR}/app-stats-report-pre-to-post.json" "${RUN_DIR}/traffic-report.json"
  fi
fi

if [[ ! -f "${RUN_DIR}/traffic-report.json" ]]; then
  if [[ -x "${SCRIPT_DIR}/traffic.sh" ]]; then
    "${SCRIPT_DIR}/traffic.sh" status > "${RUN_DIR}/traffic-status.txt" 2>&1 || true
  fi
  jq -n \
    --arg run_id "${RUN_ID}" \
    --arg note "Traffic capture placeholder; pre/post delta not available" \
    '{run_id: $run_id, note: $note}' \
    > "${RUN_DIR}/traffic-report.json"
fi

# 10. Scrub secrets pass (NEVER secrets in evidence)
log "10. Sanitizing evidence against accidental secrets..."
python3 - "${RUN_DIR}" <<'PY'
import os
import re
import sys

run_dir = sys.argv[1]

secret_patterns = [
    (re.compile(r'ghp_[a-zA-Z0-9_]{20,}'), '[REDACTED_TOKEN]'),
    (re.compile(r'ghs_[a-zA-Z0-9_]{20,}'), '[REDACTED_TOKEN]'),
    (re.compile(r'glpat-[a-zA-Z0-9_-]{20,}'), '[REDACTED_TOKEN]'),
    (re.compile(r'Bearer\s+[a-zA-Z0-9_\-\.]{20,}', re.IGNORECASE), 'Bearer [REDACTED_TOKEN]'),
    (re.compile(r'https?://[^:\s/@]+:[^@\s/]+@'), 'https://[REDACTED_AUTH]@'),
    (re.compile(r'(?i)("(?:password|pass|pwd|secret|secret_key|elastic_pass|admin_pass)"\s*:\s*)"[^"]+"'), r'\1"[REDACTED_PASSWORD]"'),
    (re.compile(r'(?i)\b((?:password|secret_key|elastic_pass)\s*[:=]\s*)["\']?(?!\[REDACTED)[^"\'\s\n\r]+["\']?'), r'\1"[REDACTED_PASSWORD]"'),
    (re.compile(r'(-u\s+[a-zA-Z0-9_-]+:)[^\s\n\r]+'), r'\1[REDACTED_PASSWORD]'),
]

for root, _, files in os.walk(run_dir):
    for fname in files:
        fpath = os.path.join(root, fname)
        if not os.path.isfile(fpath):
            continue
        try:
            with open(fpath, "r", encoding="utf-8", errors="ignore") as fh:
                content = fh.read()
            new_content = content
            for pattern, repl in secret_patterns:
                new_content = pattern.sub(repl, new_content)
            if new_content != content:
                with open(fpath, "w", encoding="utf-8") as fh:
                    fh.write(new_content)
        except Exception:
            pass
PY

ok "Evidence collection complete: ${RUN_DIR}"
