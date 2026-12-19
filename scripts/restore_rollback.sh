#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

log "Starting restore-rollback..."
RUN_ID="${RUN_ID:-baseline}"
RESTORE_NS="${STACK_NAMESPACE:-elastic-stack}"
RESTORE_NAME="${ROLLBACK_ES_NAME:-es01-rollback}"
LAST_UPGRADE_ENV="${REPO_ROOT}/generated/last_upgrade_es01.env"
UPGRADE_META_FILE="${REPO_ROOT}/docs/runs/${RUN_ID}/upgrade-meta.json"
OLD_VERSION="${ES_VERSION_FROM:-}"
if [[ -z "${OLD_VERSION}" && -f "${UPGRADE_META_FILE}" ]]; then
  OLD_VERSION="$(jq -r '.from_version // empty' "${UPGRADE_META_FILE}" 2>/dev/null || true)"
fi
if [[ -z "${OLD_VERSION}" && -f "${LAST_UPGRADE_ENV}" ]]; then
  OLD_VERSION="$(awk -F= '$1 == "ES_VERSION_FROM" {print $2; exit}' "${LAST_UPGRADE_ENV}" 2>/dev/null || true)"
fi
if [[ -z "${OLD_VERSION}" ]]; then
  OLD_VERSION="${STACK_VERSION_BASELINE:-$(catalog_baseline)}"
fi
REPO_NAME="${SNAPSHOT_REPO:-minio-s3}"
SNAPSHOT_NAME="${SNAPSHOT_NAME:-}"
RESTORE_LOCAL_PORT="${RESTORE_LOCAL_PORT:-19200}"
BASELINE_FILE="${REPO_ROOT}/docs/runs/${RUN_ID}/gate0-g04-baseline.json"
UPGRADE_BASELINE_FILE="${REPO_ROOT}/docs/runs/${RUN_ID}/baseline_docs.json"
FALLBACK_BASELINE_FILE="${REPO_ROOT}/docs/runs/baseline/baseline_docs.json"

restore_api() {
  local method="$1" path="$2" body="${3:-}"
  local pass args
  pass=$(get_es_pass "$RESTORE_NAME" "$RESTORE_NS")
  args=(-sk -u "elastic:${pass}" -X "$method" -H "Content-Type: application/json")
  [[ -n "$body" ]] && args+=(-d "$body")
  curl "${args[@]}" "https://127.0.0.1:${RESTORE_LOCAL_PORT}${path}"
}

latest_snapshot() {
  restore_api GET "/_snapshot/${REPO_NAME}/_all" | jq -r \
    '([.snapshots[] | select(.state == "SUCCESS" and (.snapshot | startswith("eck-gitops-")))] | sort_by(.end_time_in_millis) | last | .snapshot)
     // ([.snapshots[] | select(.state == "SUCCESS")] | sort_by(.end_time_in_millis) | last | .snapshot)
     // empty'
}

expected_count() {
  local index="$1"
  if [[ -f "$BASELINE_FILE" ]]; then
    jq -r --arg i "$index" '.indices[] | select(.index == $i) | .["docs.count"] // empty' "$BASELINE_FILE"
  elif [[ -f "$UPGRADE_BASELINE_FILE" ]]; then
    jq -r --arg i "$index" '.[] | select(.index == $i) | .["docs.count"] // empty' "$UPGRADE_BASELINE_FILE"
  fi
}

expected_total() {
  local dataset="$1"
  local file=""
  local fallback_gate0=""
  fallback_gate0="$(ls -1 "${REPO_ROOT}"/docs/runs/*/gate0-g04-baseline.json 2>/dev/null | sort | tail -n 1 || true)"
  if [[ -f "$BASELINE_FILE" ]]; then
    file="$BASELINE_FILE"
  elif [[ -n "$fallback_gate0" && -f "$fallback_gate0" ]]; then
    file="$fallback_gate0"
  elif [[ -f "$UPGRADE_BASELINE_FILE" ]]; then
    file="$UPGRADE_BASELINE_FILE"
  fi
  if [[ -z "$file" && -f "$FALLBACK_BASELINE_FILE" ]]; then
    file="$FALLBACK_BASELINE_FILE"
  fi
  [[ -n "$file" ]] || return 1

  jq -r --arg dataset "$dataset" '
    (if type == "object" then (.doc_counts[$dataset] // null) else null end) as $from_summary
    | if $from_summary != null then
        $from_summary
      else
        (if type == "object" then .indices else . end) as $indices
        | [
            $indices[]
            | select(
                if $dataset == "logs" then
                  (.index | startswith(".ds-logs-") or startswith("logs-"))
                else
                  (.index | startswith("orders-"))
                end
              )
            | (."docs.count" | tonumber)
          ] | add // 0
      end
  ' "$file"
}

actual_total() {
  local dataset="$1"
  case "$dataset" in
    logs) restore_api GET "/.ds-logs-*,logs-*/_count" | jq -r '.count // 0' ;;
    orders) restore_api GET "/orders-*/_count" | jq -r '.count // 0' ;;
    *) die "unknown dataset: ${dataset}" ;;
  esac
}

cleanup_pf() {
  if [[ -n "${PF_PID:-}" ]]; then
    kill "$PF_PID" >/dev/null 2>&1 || true
  fi
}

restore_traffic() {
  if [ -x "$SCRIPT_DIR/traffic.sh" ]; then
    "$SCRIPT_DIR/traffic.sh" "${RESTORE_TRAFFIC_MODE:-peak}" || true
  fi
}

cleanup() {
  cleanup_pf
  restore_traffic
}
trap cleanup EXIT

if [ -x "$SCRIPT_DIR/traffic.sh" ]; then
  "$SCRIPT_DIR/traffic.sh" pause
fi

log "Deploying 1-node Elasticsearch CR (${OLD_VERSION}) for restore..."
cat <<YAML | kctl apply -f -
apiVersion: elasticsearch.k8s.elastic.co/v1
kind: Elasticsearch
metadata:
  name: ${RESTORE_NAME}
  namespace: ${RESTORE_NS}
spec:
  version: ${OLD_VERSION}
  secureSettings:
  - secretName: minio-s3-credentials
  nodeSets:
  - name: default
    count: 1
    config:
      node.roles: ["master", "data", "ingest"]
      node.store.allow_mmap: false
      s3.client.minio.endpoint: https://minio.minio.svc.cluster.local:9000
      s3.client.minio.region: us-east-1
    podTemplate:
      spec:
        initContainers:
        - name: install-minio-ca
          image: docker.elastic.co/elasticsearch/elasticsearch:${OLD_VERSION}
          command:
          - /bin/bash
          - -ec
          - |
            cp /usr/share/elasticsearch/jdk/lib/security/cacerts /minio-truststore/cacerts
            chmod 644 /minio-truststore/cacerts
            /usr/share/elasticsearch/jdk/bin/keytool -importcert -noprompt \
              -alias minio-demo-ca -file /minio-ca/ca.crt \
              -keystore /minio-truststore/cacerts -storepass changeit
          volumeMounts:
          - name: minio-truststore
            mountPath: /minio-truststore
          - name: minio-ca
            mountPath: /minio-ca
            readOnly: true
        containers:
        - name: elasticsearch
          env:
          - name: ES_JAVA_OPTS
            value: "-Djavax.net.ssl.trustStore=/usr/share/elasticsearch/config/minio-truststore/cacerts -Djavax.net.ssl.trustStorePassword=changeit"
          resources:
            requests:
              memory: 2Gi
            limits:
              memory: 2Gi
          volumeMounts:
          - name: minio-truststore
            mountPath: /usr/share/elasticsearch/config/minio-truststore
            readOnly: true
        volumes:
        - name: minio-truststore
          emptyDir: {}
        - name: minio-ca
          secret:
            secretName: minio-ca-cert
            items:
            - key: ca.crt
              path: ca.crt
YAML

log "Waiting for restore cluster to be ready..."
retry 60 5 bash -c "kubectl --context \"${KUBECONTEXT}\" -n \"${RESTORE_NS}\" wait \"elasticsearch/${RESTORE_NAME}\" --for=jsonpath='{.status.health}'=green --timeout=10s 2>/dev/null || kubectl --context \"${KUBECONTEXT}\" -n \"${RESTORE_NS}\" wait \"elasticsearch/${RESTORE_NAME}\" --for=jsonpath='{.status.health}'=yellow --timeout=10s 2>/dev/null"

log "Opening local API tunnel to ${RESTORE_NAME}..."
kctl -n "$RESTORE_NS" port-forward "svc/${RESTORE_NAME}-es-http" "${RESTORE_LOCAL_PORT}:9200" >/tmp/eck-gitops-restore-rollback-pf.log 2>&1 &
PF_PID=$!
retry 30 2 restore_api GET "/"

log "Registering snapshot repository ${REPO_NAME} on rollback cluster..."
repo_body=$(jq -n \
  --arg bucket "${MINIO_BUCKET:-eck-snapshots}" \
  '{
    type: "s3",
    settings: {
      bucket: $bucket,
      client: "minio",
      endpoint: "https://minio.minio.svc.cluster.local:9000",
      region: "us-east-1",
      path_style_access: true
    }
  }')
restore_api PUT "/_snapshot/${REPO_NAME}" "$repo_body" >/dev/null

if [[ -z "$SNAPSHOT_NAME" ]]; then
  SNAPSHOT_NAME=$(latest_snapshot)
fi
[[ -n "$SNAPSHOT_NAME" ]] || die "No SUCCESS snapshot found in ${REPO_NAME}"

log "Restoring logs-search-demo, logs-*, and orders-* from ${SNAPSHOT_NAME}..."
restore_body=$(jq -n '{indices: "logs-search-demo,.ds-logs-*,logs-*,orders-*", include_global_state: false}')
restore_api POST "/_snapshot/${REPO_NAME}/${SNAPSHOT_NAME}/_restore?wait_for_completion=true" "$restore_body" >/dev/null

log "Validating restored doc counts against Gate 0 baseline..."
errors=0
for dataset in logs orders; do
  expected="$(expected_total "$dataset")"
  [[ -n "$expected" ]] || die "No baseline count found for ${dataset} in ${BASELINE_FILE} or ${UPGRADE_BASELINE_FILE}"
  actual="$(actual_total "$dataset")"
  if [[ "$actual" != "$expected" ]]; then
    warn "${dataset}: restored=${actual}, expected=${expected}"
    errors=$((errors + 1))
  else
    ok "${dataset}: restored doc count matches (${actual})"
  fi
done

if [[ "$errors" -gt 0 ]]; then
  die "Restore rollback doc-count validation failed with ${errors} mismatch(es)"
fi

ok "Restore rollback complete!"
