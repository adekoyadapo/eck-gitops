#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

CLUSTER="$(normalize_cluster "${CLUSTER:-es01}")"
export CLUSTER
ES_NAME="$(cluster_es_name "$CLUSTER")"
STACK_NS="${STACK_NAMESPACE:-elastic-stack}"
REPO_NAME="${SNAPSHOT_REPO:-minio-s3}"
POLICY_NAME="${SLM_POLICY:-eck-gitops-critical}"
BUCKET="$(cluster_minio_bucket "$CLUSTER")"
S3_CLIENT="${S3_CLIENT_NAME:-minio}"
ENDPOINT_HOST="${MINIO_ENDPOINT_HOST:-https://minio.minio.svc.cluster.local:9000}"
S3_REGION="${S3_REGION:-us-east-1}"

wait_for_es "$ES_NAME" "$STACK_NS"

if [[ ! -f "${REPO_ROOT}/generated/minio-s3-secrets.yaml" ]]; then
  log "Rendering MinIO secure settings (offline)…"
  bash "$SCRIPT_DIR/minio_secure_settings.sh" --render-only || true
fi

if kctl cluster-info &>/dev/null; then
  if ! kctl -n "$STACK_NS" get secret minio-s3-credentials &>/dev/null; then
    log "Applying MinIO S3 secrets to cluster…"
    bash "$SCRIPT_DIR/minio_secure_settings.sh" -n "$STACK_NS" || \
      warn "Could not apply MinIO secrets (continuing if ES keystore already configured)"
  fi
fi

register_repository() {
  local body
  body=$(jq -n \
    --arg bucket "$BUCKET" \
    --arg client "$S3_CLIENT" \
    --arg endpoint "$ENDPOINT_HOST" \
    --arg region "$S3_REGION" \
    '{
      type: "s3",
      settings: {
        bucket: $bucket,
        client: $client,
        endpoint: $endpoint,
        region: $region,
        path_style_access: true
      }
    }')

  if es_api GET "/_snapshot/${REPO_NAME}" | jq -e --arg r "$REPO_NAME" '.[$r]' >/dev/null 2>&1; then
    log "Updating snapshot repository ${REPO_NAME} settings"
  else
    log "Registering snapshot repository ${REPO_NAME} (repository-s3 / MinIO HTTPS)…"
  fi

  local resp
  resp=$(es_api PUT "/_snapshot/${REPO_NAME}" "$body")
  if echo "$resp" | jq -e '.acknowledged == true' >/dev/null 2>&1; then
    ok "Repository ${REPO_NAME} registered"
    return 0
  fi
  die "Failed to register repository: $(echo "$resp" | jq -c '.')"
}

verify_repository() {
  local resp
  resp=$(es_api POST "/_snapshot/${REPO_NAME}/_verify")
  if echo "$resp" | jq -e '.nodes | type == "object" and length > 0' >/dev/null 2>&1; then
    ok "Repository ${REPO_NAME} verify OK"
    echo "$resp"
    return 0
  fi
  die "Repository verify failed: $(echo "$resp" | jq -c '.')"
}

register_slm_policy() {
  local body indices_json
  if [[ "$CLUSTER" == "es01" ]]; then
    indices_json='["logs-*", "orders-*", ".kibana*"]'
  else
    indices_json='["*", "-.*"]'
  fi
  body=$(jq -n \
    --arg repo "$REPO_NAME" \
    --argjson indices "$indices_json" \
    '{
      schedule: "0 30 1 * * ?",
      name: "<eck-gitops-{now/d}>",
      repository: $repo,
      config: {
        indices: $indices,
        ignore_unavailable: true,
        include_global_state: true
      },
      retention: {
        expire_after: "30d",
        min_count: 5,
        max_count: 50
      }
    }')

  log "Ensuring SLM policy ${POLICY_NAME}…"
  local resp
  resp=$(es_api PUT "/_slm/policy/${POLICY_NAME}" "$body")
  if echo "$resp" | jq -e '.acknowledged == true' >/dev/null 2>&1; then
    ok "SLM policy ${POLICY_NAME} active"
    echo "$resp"
    return 0
  fi
  die "Failed to configure SLM policy: $(echo "$resp" | jq -c '.')"
}

register_repository
verify_json=$(verify_repository)
register_slm_json=$(register_slm_policy)

if [[ -n "${RUN_ID:-}" ]]; then
  runs_dir="${REPO_ROOT}/docs/runs/${RUN_ID}"
  mkdir -p "$runs_dir"
  echo "$verify_json" > "${runs_dir}/gate0-g01-repo.json"
  echo "$register_slm_json" > "${runs_dir}/gate0-g02-slm.json"
fi