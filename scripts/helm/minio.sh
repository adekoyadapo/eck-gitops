#!/usr/bin/env bash
# Install MinIO (snapshot repository) from the local chart helm/charts/minio.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

helm_require_cluster
helm_service_ready "${INGRESS_NS}" ingress-nginx-controller-admission ||
  die "ingress-nginx is not ready — run: make helm-ingress"

helm_ensure_minio_credentials
helm_ensure_minio_certs

VALUES_FILE="${HELM_GEN_VALUES_DIR}/minio.runtime.json"
(
  umask 077
  jq -n \
    --arg image "${MINIO_IMAGE}" \
    --arg client_image "${MC_IMAGE}" \
    --arg user "${MINIO_ACCESS_KEY}" \
    --arg password "${MINIO_SECRET_KEY}" \
    --arg bucket "${MINIO_BUCKET}" \
    --arg s3_host "${MINIO_S3_HOST}" \
    --arg console_host "${MINIO_CONSOLE_HOST}" \
    '{
      image: $image,
      clientImage: $client_image,
      rootUser: $user,
      rootPassword: $password,
      buckets: [$bucket],
      ingress: {s3Host: $s3_host, consoleHost: $console_host}
    }' >"${VALUES_FILE}"
)

log "Installing MinIO chart (release ${MINIO_RELEASE}, namespace ${MINIO_NS})…"
helm_apply "${MINIO_RELEASE}" "${MINIO_NS}" "${HELM_CHARTS_DIR}/minio" \
  --values "${VALUES_FILE}" \
  --set-file "tls.cert=${HELM_GEN_CERTS_DIR}/minio.crt" \
  --set-file "tls.key=${HELM_GEN_CERTS_DIR}/minio.key" \
  --set-file "tls.ca=${HELM_GEN_CERTS_DIR}/minio-ca.crt" \
  --wait --timeout 5m

log "Waiting for the MinIO deployment…"
kctl -n "${MINIO_NS}" rollout status deployment/minio --timeout=180s

revision="$(helm_release_json "${MINIO_RELEASE}" "${MINIO_NS}" | jq -r '.version')"
job="minio-create-bucket-${revision}"
log "Waiting for bucket Job ${job}…"
if ! kctl -n "${MINIO_NS}" wait --for=condition=complete "job/${job}" --timeout=180s; then
  kctl -n "${MINIO_NS}" logs "job/${job}" --tail=40 || true
  die "Bucket Job ${job} did not complete"
fi

pvc_policy="$(kctl -n "${MINIO_NS}" get pvc minio-data \
  -o 'go-template={{ index .metadata.annotations "helm.sh/resource-policy" }}' 2>/dev/null || true)"
helm_step_detail "MinIO ready at ${MINIO_ENDPOINT_URL}: bucket ${MINIO_BUCKET}, PVC minio-data (resource-policy ${pvc_policy:-none})"
