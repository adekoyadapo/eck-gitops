#!/usr/bin/env bash
# Install MinIO (snapshot repository) with `kubectl apply` of kubectl/manifests/minio/.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

kc_require_cluster
kc_service_ready "${INGRESS_NS}" ingress-nginx-controller-admission ||
  die "ingress-nginx is not ready — run: make kubectl-ingress"

kc_ensure_minio_credentials
kc_ensure_minio_certs

# The pod annotation changes when the credentials or the certificate change,
# so `kubectl apply` restarts MinIO exactly then.
secrets_sha="$(kc_sha256 "${MINIO_ACCESS_KEY}" "${MINIO_SECRET_KEY}" "$(<"${KUBECTL_GEN_CERTS_DIR}/minio.crt")")"

dir="$(kc_render minio \
  "MINIO_IMAGE=${MINIO_IMAGE}" \
  "MC_IMAGE=${MC_IMAGE}" \
  "MINIO_BUCKET=${MINIO_BUCKET}" \
  "MINIO_S3_HOST=${MINIO_S3_HOST}" \
  "MINIO_CONSOLE_HOST=${MINIO_CONSOLE_HOST}" \
  "MINIO_SECRETS_SHA256=${secrets_sha}")"

log "Installing MinIO (namespace ${MINIO_NS})…"
kc_run apply -f "${dir}/00-namespace.yaml" | sed 's/^/    /'

# Secrets are not kept in manifest files: they are built from generated/kubectl/
# and piped straight into kubectl apply.
log "  kubectl create secret … --dry-run=client -o yaml | kubectl apply -f -   (minio-credentials, minio-tls)"
kc_apply_secret "${MINIO_NS}" minio-credentials \
  --from-file=MINIO_ROOT_USER=<(printf '%s' "${MINIO_ACCESS_KEY}") \
  --from-file=MINIO_ROOT_PASSWORD=<(printf '%s' "${MINIO_SECRET_KEY}")
kc_apply_secret "${MINIO_NS}" minio-tls \
  "--from-file=public.crt=${KUBECTL_GEN_CERTS_DIR}/minio.crt" \
  "--from-file=private.key=${KUBECTL_GEN_CERTS_DIR}/minio.key" \
  "--from-file=ca.crt=${KUBECTL_GEN_CERTS_DIR}/minio-ca.crt"

# A Job cannot be changed once created; delete the last one so the apply below
# creates it again and the bucket is checked on every run.
kctl -n "${MINIO_NS}" delete job minio-create-bucket --ignore-not-found --wait=true >/dev/null

kc_run apply -f "${dir}" | sed 's/^/    /'

log "Waiting for the MinIO deployment…"
kctl -n "${MINIO_NS}" rollout status deployment/minio --timeout=180s

log "Waiting for bucket Job minio-create-bucket…"
if ! kctl -n "${MINIO_NS}" wait --for=condition=complete job/minio-create-bucket --timeout=180s; then
  kctl -n "${MINIO_NS}" get pods -l job-name=minio-create-bucket -o wide || true
  kctl -n "${MINIO_NS}" logs job/minio-create-bucket --tail=40 || true
  image_problem="$(kctl -n "${MINIO_NS}" get pods -l job-name=minio-create-bucket \
    -o jsonpath='{range .items[*].status.containerStatuses[*]}{.state.waiting.reason}{"\n"}{end}' 2>/dev/null |
    grep -E 'ImagePullBackOff|ErrImagePull' | head -n 1 || true)"
  if [[ -n "${image_problem}" ]]; then
    die "Bucket Job minio-create-bucket could not pull its image '${MC_IMAGE}' (${image_problem}). Check MC_IMAGE in .env against .env.example, then rerun: make kubectl-minio"
  fi
  die "Bucket Job minio-create-bucket did not complete"
fi

kc_step_detail "MinIO ready at ${MINIO_ENDPOINT_URL}: bucket ${MINIO_BUCKET}, PVC minio-data; applied from ${dir#"${REPO_ROOT}"/}/"
