#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

RENDER_ONLY=false
TARGET_NS="${STACK_NAMESPACE:-elastic-stack}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --render-only|--dry-run)
      RENDER_ONLY=true
      shift
      ;;
    -n|--namespace)
      TARGET_NS="$2"
      shift 2
      ;;
    *)
      warn "Unknown option: $1"
      shift
      ;;
  esac
done

GEN_DIR="${REPO_ROOT}/generated"
mkdir -p "$GEN_DIR"

generate_demo_certs_if_needed() {
  if [[ -f "$GEN_DIR/minio-ca.crt" && -f "$GEN_DIR/minio.crt" && -f "$GEN_DIR/minio.key" ]]; then
    return 0
  fi

  log "Generating runtime demo CA and MinIO HTTPS certificates into generated/…"

  # 1. Generate demo CA key and certificate
  openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
    -keyout "$GEN_DIR/minio-ca.key" \
    -out "$GEN_DIR/minio-ca.crt" \
    -subj "/CN=MinIO-Demo-CA/O=ECK-GitOps" 2>/dev/null

  # 2. Generate MinIO server key and CSR
  openssl req -newkey rsa:2048 -nodes \
    -keyout "$GEN_DIR/minio.key" \
    -out "$GEN_DIR/minio.csr" \
    -subj "/CN=minio.minio.svc.cluster.local/O=ECK-GitOps" 2>/dev/null

  # 3. Extension config with SANs for cluster and local access
  cat <<'EOF' > "$GEN_DIR/minio-ext.cnf"
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth, clientAuth
subjectAltName = @alt_names

[alt_names]
DNS.1 = minio
DNS.2 = minio.minio
DNS.3 = minio.minio.svc
DNS.4 = minio.minio.svc.cluster.local
DNS.5 = localhost
IP.1 = 127.0.0.1
EOF

  # 4. Sign MinIO server certificate with demo CA
  openssl x509 -req -days 365 \
    -in "$GEN_DIR/minio.csr" \
    -CA "$GEN_DIR/minio-ca.crt" \
    -CAkey "$GEN_DIR/minio-ca.key" \
    -CAcreateserial \
    -out "$GEN_DIR/minio.crt" \
    -extfile "$GEN_DIR/minio-ext.cnf" 2>/dev/null

  chmod 600 "$GEN_DIR"/minio*.key 2>/dev/null || true
  ok "Demo CA and MinIO certificates created in generated/"
}

generate_demo_certs_if_needed

CA_FILE="$GEN_DIR/minio-ca.crt"
if [[ ! -f "$CA_FILE" ]]; then
  die "CA certificate not found at $CA_FILE"
fi

CA_B64=$(base64 < "$CA_FILE" | tr -d '\r\n')
ACCESS_KEY="${MINIO_ACCESS_KEY:-}"
SECRET_KEY="${MINIO_SECRET_KEY:-}"
BUCKET="${MINIO_BUCKET:-eck-snapshots}"
BUCKET_ES02="${MINIO_BUCKET_ES02:-eck-snapshots-es02}"
ENDPOINT="${MINIO_ENDPOINT:-https://minio.minio.svc.cluster.local:9000}"

if [[ -z "$ACCESS_KEY" || -z "$SECRET_KEY" || "$ACCESS_KEY" == replace-with-* || "$SECRET_KEY" == replace-with-* ]]; then
  die "Set MINIO_ACCESS_KEY and MINIO_SECRET_KEY in .env before rendering MinIO credentials"
fi

# Save credentials file in generated/ for runtime reference (gitignored)
cat <<EOF > "$GEN_DIR/minio-credentials.env"
MINIO_ENDPOINT=${ENDPOINT}
MINIO_BUCKET=${BUCKET}
MINIO_BUCKET_ES02=${BUCKET_ES02}
MINIO_ACCESS_KEY=${ACCESS_KEY}
MINIO_SECRET_KEY=${SECRET_KEY}
EOF
chmod 600 "$GEN_DIR/minio-credentials.env" 2>/dev/null || true

SECRETS_FILE="$GEN_DIR/minio-s3-secrets.yaml"
log "Rendering ECK repository-s3 and CA Secrets to ${SECRETS_FILE}..."

cat <<EOF > "$SECRETS_FILE"
---
# Kubernetes Secret for ECK spec.secureSettings (repository-s3 credentials)
apiVersion: v1
kind: Secret
metadata:
  name: minio-s3-credentials
  namespace: ${TARGET_NS}
  labels:
    app.kubernetes.io/name: minio-s3-credentials
    app.kubernetes.io/part-of: eck-gitops
type: Opaque
stringData:
  s3.client.default.access_key: "${ACCESS_KEY}"
  s3.client.default.secret_key: "${SECRET_KEY}"
  s3.client.minio.access_key: "${ACCESS_KEY}"
  s3.client.minio.secret_key: "${SECRET_KEY}"
---
# Kubernetes Secret containing MinIO demo CA for ECK truststore
apiVersion: v1
kind: Secret
metadata:
  name: minio-ca-cert
  namespace: ${TARGET_NS}
  labels:
    app.kubernetes.io/name: minio-ca-cert
    app.kubernetes.io/part-of: eck-gitops
type: Opaque
data:
  ca.crt: ${CA_B64}
---
apiVersion: v1
kind: Secret
metadata:
  name: minio-ca
  namespace: ${TARGET_NS}
  labels:
    app.kubernetes.io/name: minio-ca
    app.kubernetes.io/part-of: eck-gitops
type: Opaque
data:
  ca.crt: ${CA_B64}
  tls.crt: ${CA_B64}
---
# S3 Credentials in minio namespace for in-cluster jobs and tooling
apiVersion: v1
kind: Secret
metadata:
  name: minio-credentials
  namespace: minio
  labels:
    app.kubernetes.io/name: minio-credentials
    app.kubernetes.io/part-of: eck-gitops
type: Opaque
stringData:
  MINIO_ROOT_USER: "${ACCESS_KEY}"
  MINIO_ROOT_PASSWORD: "${SECRET_KEY}"
  MINIO_BUCKET: "${BUCKET}"
  MINIO_BUCKET_ES02: "${BUCKET_ES02}"
  s3.client.default.access_key: "${ACCESS_KEY}"
  s3.client.default.secret_key: "${SECRET_KEY}"
EOF

chmod 600 "$SECRETS_FILE" 2>/dev/null || true
ok "Rendered ECK repository-s3 and CA Secrets to generated/minio-s3-secrets.yaml"

if [[ "$RENDER_ONLY" == "true" ]]; then
  exit 0
fi

if kctl cluster-info &>/dev/null; then
  log "Applying ECK repository-s3 Secrets to cluster (namespaces '${TARGET_NS}', 'minio')…"
  kctl create namespace "$TARGET_NS" --dry-run=client -o yaml | kctl apply -f -
  kctl create namespace minio --dry-run=client -o yaml | kctl apply -f -
  kctl apply -f "$SECRETS_FILE"
  ok "ECK repository-s3 Secrets successfully applied"
else
  warn "Cluster '$KUBECONTEXT' not reachable; secrets rendered to $SECRETS_FILE for offline use"
fi
