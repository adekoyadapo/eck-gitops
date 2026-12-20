#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_stage minio

RENDER_ONLY=false
if [[ "${1:-}" == "--render-only" || "${1:-}" == "--dry-run" ]]; then
  RENDER_ONLY=true
fi

GEN_DIR="${REPO_ROOT}/generated"
mkdir -p "$GEN_DIR"
HOST_IP_DASHED="${HOST_IP_DASHED:-$(detect_host_ip)}"
HOST_IP_DASHED="${HOST_IP_DASHED//./-}"
MINIO_CONSOLE_HOST="${MINIO_CONSOLE_HOST:-minio.${HOST_IP_DASHED}.sslip.io}"
MINIO_S3_HOST="${MINIO_S3_HOST:-s3.${HOST_IP_DASHED}.sslip.io}"

log "Configuring MinIO with retained PVC and HTTPS TLS..."

# 1. Generate runtime demo CA and TLS certificates if missing, and render ECK secrets
if [[ "$RENDER_ONLY" == "true" ]]; then
  log "Rendering MinIO secure settings in render-only mode…"
  bash "$SCRIPT_DIR/minio_secure_settings.sh" --render-only
  ok "MinIO secure settings rendered to generated/"
  exit 0
fi

# Ensure cluster is reachable before proceeding with cluster operations
if ! kctl cluster-info &>/dev/null; then
  die "Kubernetes cluster '${KUBECONTEXT}' is not reachable. Run 'make cluster' first."
fi

# 2. Render and apply ECK secure settings Secrets into elastic-stack namespace
log "Rendering and applying ECK secure settings Secrets…"
bash "$SCRIPT_DIR/minio_secure_settings.sh"

# 3. Ensure minio namespace exists
log "Ensuring namespace 'minio' exists…"
kctl create namespace minio --dry-run=client -o yaml | kctl apply -f -

# 4. Create/update MinIO TLS Secret in minio namespace
log "Creating/updating MinIO TLS secret in namespace 'minio'…"
kctl -n minio create secret generic minio-tls \
  --from-file=public.crt="$GEN_DIR/minio.crt" \
  --from-file=private.key="$GEN_DIR/minio.key" \
  --from-file=tls.crt="$GEN_DIR/minio.crt" \
  --from-file=tls.key="$GEN_DIR/minio.key" \
  --from-file=ca.crt="$GEN_DIR/minio-ca.crt" \
  --dry-run=client -o yaml | kctl apply -f -
ok "MinIO TLS secret configured in namespace 'minio'"

# 5. Clean up any existing bucket creation job to allow rerun (idempotent)
log "Cleaning up any previous bucket creation job (idempotent)…"
kctl -n minio delete job minio-create-bucket --ignore-not-found 2>/dev/null || true

# 6. Apply MinIO manifests (Namespace, PVC with helm.sh/resource-policy: keep, Deployment, Service, Bucket Job)
log "Applying MinIO manifests from manifests/minio/…"
for manifest in "${REPO_ROOT}"/manifests/minio/*.yaml; do
  kctl apply -f "$manifest"
done

MINIO_INGRESS="${GEN_DIR}/minio-ingress.yaml"
if command -v envsubst >/dev/null 2>&1; then
  export MINIO_CONSOLE_HOST MINIO_S3_HOST
  # shellcheck disable=SC2016
  envsubst '${MINIO_CONSOLE_HOST} ${MINIO_S3_HOST}' \
    <"${REPO_ROOT}/manifests/minio/05-ingress.yaml.tpl" >"${MINIO_INGRESS}"
else
  sed \
    -e "s|\${MINIO_CONSOLE_HOST}|${MINIO_CONSOLE_HOST}|g" \
    -e "s|\${MINIO_S3_HOST}|${MINIO_S3_HOST}|g" \
    "${REPO_ROOT}/manifests/minio/05-ingress.yaml.tpl" >"${MINIO_INGRESS}"
fi
kctl apply -f "${MINIO_INGRESS}"
kctl -n minio set env deployment/minio \
  "MINIO_BROWSER_REDIRECT_URL=https://${MINIO_CONSOLE_HOST}" >/dev/null
ok "MinIO manifests applied"

# 7. Wait for MinIO deployment to be ready
log "Waiting for MinIO deployment rollout in namespace 'minio'…"
kctl -n minio rollout status deployment/minio --timeout=120s
ok "MinIO deployment is ready"

# 8. Wait for bucket creation job to complete
log "Waiting for bucket creation job 'minio-create-bucket' to complete…"
kctl -n minio wait --for=condition=complete job/minio-create-bucket --timeout=90s
ok "MinIO bucket '${MINIO_BUCKET:-eck-snapshots}' ready"

ok "MinIO installation complete:"
log "  - Endpoint: ${MINIO_ENDPOINT:-https://minio.minio.svc.cluster.local:9000}"
log "  - S3 ingress: https://${MINIO_S3_HOST}"
log "  - Console:    https://${MINIO_CONSOLE_HOST}"
log "  - Bucket:   ${MINIO_BUCKET:-eck-snapshots}"
log "  - Retained PVC: minio-data (helm.sh/resource-policy: keep)"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
