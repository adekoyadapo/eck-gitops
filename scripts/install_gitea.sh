#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_stage gitea

GITEA_NAMESPACE="${GITEA_NAMESPACE:-gitea}"
GITEA_RELEASE="${GITEA_RELEASE:-gitea}"
GITEA_CHART_VERSION="${GITEA_CHART_VERSION:-12.7.0}"
GITEA_CHART_REPO="${GITEA_CHART_REPO:-https://dl.gitea.com/charts/}"
GITEA_ADMIN_USER="${GITEA_ADMIN_USER:-gitea_admin}"
GITEA_ADMIN_EMAIL="${GITEA_ADMIN_EMAIL:-gitea-admin@local.invalid}"
GITEA_PVC_SIZE="${GITEA_PVC_SIZE:-10Gi}"

GEN_DIR="${REPO_ROOT}/generated"
GITEA_ENV="${GEN_DIR}/gitea.env"

if ! kctl cluster-info &>/dev/null; then
  die "Kubernetes cluster '${KUBECONTEXT}' is not reachable. Run 'make cluster' first."
fi

if ! HELM_BIN="$(resolve_helm)"; then
  die "Missing supported Helm CLI (v3/v4)"
fi

HOST_IP="$(detect_host_ip)"
HOST_IP_DASHED="${HOST_IP//./-}"
GITEA_HOST="gitea.${HOST_IP_DASHED}.sslip.io"
GITEA_URL="http://${GITEA_HOST}"
ROOT_URL="${GITEA_URL}/"

mkdir -p "${GEN_DIR}"

if [[ -f "${GITEA_ENV}" ]]; then
  # shellcheck source=/dev/null
  source "${GITEA_ENV}"
  ok "Using existing admin credentials from generated/gitea.env"
else
  # Alphanumeric only — avoids valkey subchart issues with special characters in passwords.
  GITEA_ADMIN_PASSWORD="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 24)"
  cat >"${GITEA_ENV}" <<EOF
GITEA_NAMESPACE=${GITEA_NAMESPACE}
GITEA_RELEASE=${GITEA_RELEASE}
GITEA_ADMIN_USER=${GITEA_ADMIN_USER}
GITEA_ADMIN_PASSWORD=${GITEA_ADMIN_PASSWORD}
GITEA_URL=${GITEA_URL}
GITEA_HOST=${GITEA_HOST}
GITEA_REPO_NAME=${GITEA_REPO_NAME:-eck-gitops}
EOF
  chmod 600 "${GITEA_ENV}"
  ok "Generated admin credentials in generated/gitea.env"
fi

: "${GITEA_ADMIN_PASSWORD:?GITEA_ADMIN_PASSWORD missing from generated/gitea.env}"

log "Adding Helm repo gitea-charts (pinned chart ${GITEA_CHART_VERSION})…"
"${HELM_BIN}" repo add gitea-charts "${GITEA_CHART_REPO}" 2>/dev/null || true
"${HELM_BIN}" repo update gitea-charts >/dev/null

kctl create namespace "${GITEA_NAMESPACE}" --dry-run=client -o yaml | kctl apply -f -

VALUES_FILE="${GEN_DIR}/gitea-helm-values.yaml"
cat >"${VALUES_FILE}" <<EOF
postgresql:
  enabled: false
postgresql-ha:
  enabled: false
valkey-cluster:
  enabled: true
  usePassword: false
persistence:
  enabled: true
  size: ${GITEA_PVC_SIZE}
ingress:
  enabled: true
  className: nginx
  annotations:
    nginx.ingress.kubernetes.io/proxy-body-size: "64m"
  hosts:
    - host: ${GITEA_HOST}
      paths:
        - path: /
          pathType: Prefix
gitea:
  admin:
    username: ${GITEA_ADMIN_USER}
    password: ${GITEA_ADMIN_PASSWORD}
    email: "${GITEA_ADMIN_EMAIL}"
    passwordMode: keepUpdated
  config:
    database:
      DB_TYPE: sqlite3
      PATH: /data/gitea/gitea.db
    server:
      ROOT_URL: ${ROOT_URL}
      DOMAIN: ${GITEA_HOST}
EOF

log "Installing / upgrading Gitea (release=${GITEA_RELEASE}, ns=${GITEA_NAMESPACE})…"
"${HELM_BIN}" --kube-context "${KUBECONTEXT}" upgrade --install "${GITEA_RELEASE}" gitea-charts/gitea \
  --namespace "${GITEA_NAMESPACE}" \
  --version "${GITEA_CHART_VERSION}" \
  --values "${VALUES_FILE}" \
  --wait \
  --timeout 15m

log "Waiting for Gitea deployment rollout…"
retry 60 5 kctl -n "${GITEA_NAMESPACE}" rollout status "deployment/${GITEA_RELEASE}" --timeout=15s

log "Waiting for Gitea HTTP API…"
retry 60 5 curl -fsS -o /dev/null -u "${GITEA_ADMIN_USER}:${GITEA_ADMIN_PASSWORD}" \
  "${GITEA_URL}/api/v1/version"

RUNTIME_ENV="${GEN_DIR}/runtime.env"
if [[ -f "${RUNTIME_ENV}" ]]; then
  if ! grep -q '^GITEA_URL=' "${RUNTIME_ENV}"; then
    {
      echo "GITEA_URL=${GITEA_URL}"
      echo "GITEA_HOST=${GITEA_HOST}"
    } >>"${RUNTIME_ENV}"
  fi
else
  cat >"${RUNTIME_ENV}" <<EOF
HOST_IP=${HOST_IP}
HOST_IP_DASHED=${HOST_IP_DASHED}
GITEA_URL=${GITEA_URL}
GITEA_HOST=${GITEA_HOST}
EOF
fi

ok "Gitea ready at ${GITEA_URL} (admin=${GITEA_ADMIN_USER}, password in generated/gitea.env)"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
