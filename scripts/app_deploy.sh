#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_stage app-deploy

ES_NAME="${ES_NAME:-es01}"
STACK_NS="${STACK_NAMESPACE:-elastic-stack}"
APP_NS="${APP_NAMESPACE:-search-demo}"
APP_USER="${APP_ES_USER:-search_demo}"
APP_IMAGE="${APP_IMAGE:-search-demo:local}"
HOST_IP_DASHED="${HOST_IP_DASHED:-$(detect_host_ip)}"
HOST_IP_DASHED="${HOST_IP_DASHED//./-}"
APP_HOST="${APP_HOST:-search.${HOST_IP_DASHED}.sslip.io}"

wait_for_es "$ES_NAME" "$STACK_NS"

bash "$SCRIPT_DIR/app_setup.sh"

ES_HOST="${ES_NAME}-es-http.${STACK_NS}.svc"
PASS_FILE="${REPO_ROOT}/generated/search_demo_es_password"
if [[ -f "$PASS_FILE" ]]; then
  APP_PASSWORD=$(cat "$PASS_FILE")
else
  die "Missing ${PASS_FILE}; run app_setup first"
fi

if ! kctl cluster-info &>/dev/null 2>&1; then
  die "kubectl context ${KUBECONTEXT} unavailable"
fi

log "Applying search-demo manifests (namespace=${APP_NS})…"
kctl apply -f "${REPO_ROOT}/manifests/app/00-namespace.yaml"
kctl apply -f "${REPO_ROOT}/manifests/app/01-configmap-traffic.yaml"
kctl apply -f "${REPO_ROOT}/manifests/app/04-configmap-env.yaml"

kctl -n "$APP_NS" create configmap search-demo-config \
  --from-literal=ES_HOST="$ES_HOST" \
  --dry-run=client -o yaml | kctl apply -f -

kctl -n "$APP_NS" create secret generic search-demo-es-credentials \
  --from-literal=username="$APP_USER" \
  --from-literal=password="$APP_PASSWORD" \
  --dry-run=client -o yaml | kctl apply -f -

# jsonpath must escape dots in data keys (tls.crt / ca.crt).
ca_pem=$(kctl -n "$STACK_NS" get secret "${ES_NAME}-es-http-certs-public" \
  -o 'jsonpath={.data.ca\.crt}' | base64 -d)
if [[ "$ca_pem" != *BEGIN* ]]; then
  die "Could not read CA from ${ES_NAME}-es-http-certs-public (ca.crt)"
fi
tmp_ca=$(mktemp)
trap 'rm -f "$tmp_ca"' EXIT
flow_run_guard
printf '%s' "$ca_pem" >"$tmp_ca"
kctl -n "$APP_NS" create secret generic search-demo-es-ca \
  --from-file=tls.crt="$tmp_ca" \
  --dry-run=client -o yaml | kctl apply -f -

sed "s|image: search-demo:local|image: ${APP_IMAGE}|g" \
  "${REPO_ROOT}/manifests/app/02-deployment.yaml" \
  | kctl apply -f -
kctl apply -f "${REPO_ROOT}/manifests/app/03-service.yaml"

APP_INGRESS="${REPO_ROOT}/generated/search-demo-ingress.yaml"
if command -v envsubst >/dev/null 2>&1; then
  export APP_NAMESPACE="$APP_NS" APP_HOST
  # shellcheck disable=SC2016
  envsubst '${APP_NAMESPACE} ${APP_HOST}' \
    <"${REPO_ROOT}/manifests/app/05-ingress.yaml.tpl" >"${APP_INGRESS}"
else
  sed \
    -e "s|\${APP_NAMESPACE}|${APP_NS}|g" \
    -e "s|\${APP_HOST}|${APP_HOST}|g" \
    "${REPO_ROOT}/manifests/app/05-ingress.yaml.tpl" >"${APP_INGRESS}"
fi
kctl apply -f "${APP_INGRESS}"

image_id=$(docker image inspect --format '{{.Id}}' "$APP_IMAGE" 2>/dev/null || date +%s)
kctl -n "$APP_NS" patch deployment search-demo --type merge \
  -p "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"eck-gitops/app-image-id\":\"${image_id}\"}}}}}" \
  >/dev/null

log "Waiting for search-demo rollout…"
kctl -n "$APP_NS" rollout status deployment/search-demo --timeout=180s
ok "search-demo deployed at http://${APP_HOST} (image=${APP_IMAGE})"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
