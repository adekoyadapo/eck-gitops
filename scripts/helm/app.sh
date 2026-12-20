#!/usr/bin/env bash
# Install the search-demo workload from the local chart helm/charts/search-demo.
#
# HELM_TRAFFIC_MODE=peak|offpeak|pause sets the traffic mode; when unset, the
# deployed release keeps its mode and a new install starts in peak.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

helm_require_cluster
helm_service_ready "${STACK_NS}" "${ES_NAME}-es-http" ||
  die "Elasticsearch ${ES_NAME} has no ready nodes — run: make helm-stack"
es GET "/_alias/${APP_ORDERS_ALIAS}" 2>/dev/null |
  jq -e 'type == "object" and (has("error") | not) and length > 0' >/dev/null 2>&1 ||
  die "Orders alias ${APP_ORDERS_ALIAS} is missing — run: make helm-seed"

helm_ensure_app_password

image_id="$(docker image inspect --format '{{.Id}}' "${APP_IMAGE}" 2>/dev/null || true)"
[[ -n "${image_id}" ]] || die "Image ${APP_IMAGE} not found — run: make helm-app-build"

# The app verifies Elasticsearch's certificate against the CA ECK generated.
ES_CA_FILE="${HELM_GEN_CERTS_DIR}/${ES_NAME}-http-ca.crt"
es_ca="$(helm_secret_value "${STACK_NS}" "${ES_NAME}-es-http-certs-public" ca.crt)"
[[ "${es_ca}" == *BEGIN* ]] || die "Could not read ca.crt from secret ${STACK_NS}/${ES_NAME}-es-http-certs-public"
printf '%s\n' "${es_ca}" >"${ES_CA_FILE}"

traffic_mode="${HELM_TRAFFIC_MODE:-}"
if [[ -z "${traffic_mode}" ]]; then
  traffic_mode="$(helm_release_value "${APP_RELEASE}" "${APP_NS}" '.traffic.mode')"
fi
traffic_mode="${traffic_mode:-peak}"

app_repository="${APP_IMAGE}"
app_tag="latest"
if [[ "${APP_IMAGE##*/}" == *:* ]]; then
  app_repository="${APP_IMAGE%:*}"
  app_tag="${APP_IMAGE##*:}"
fi

VALUES_FILE="${HELM_GEN_VALUES_DIR}/search-demo.runtime.json"
(
  umask 077
  jq -n \
    --arg repository "${app_repository}" \
    --arg tag "${app_tag}" \
    --arg image_id "${image_id}" \
    --arg es_host "${ES_NAME}-es-http.${STACK_NS}.svc" \
    --arg user "${APP_ES_USER}" \
    --arg password "${APP_ES_PASSWORD}" \
    --arg mode "${traffic_mode}" \
    --arg host "${APP_HOST}" \
    '{
      image: {repository: $repository, tag: $tag, id: $image_id},
      elasticsearch: {host: $es_host, username: $user, password: $password},
      traffic: {mode: $mode},
      ingress: {host: $host}
    }' >"${VALUES_FILE}"
)

log "Installing search-demo chart (release ${APP_RELEASE}, namespace ${APP_NS}, traffic ${traffic_mode})…"
helm_apply "${APP_RELEASE}" "${APP_NS}" "${HELM_CHARTS_DIR}/search-demo" \
  --values "${VALUES_FILE}" \
  --set-file "elasticsearch.caCert=${ES_CA_FILE}" \
  --wait --timeout 5m

log "Waiting for the search-demo rollout…"
kctl -n "${APP_NS}" rollout status deployment/search-demo --timeout=180s

app_healthy() {
  curl -s --connect-timeout 5 --max-time 15 "${APP_URL}/healthz" 2>/dev/null |
    jq -e '.status == "ok"' >/dev/null 2>&1
}
log "Checking the app through ingress (${APP_URL}/healthz)…"
retry 24 5 app_healthy

helm_step_detail "search-demo healthy at ${APP_URL} (traffic ${traffic_mode}): $(helm_release_summary "${APP_RELEASE}" "${APP_NS}")"
