#!/usr/bin/env bash
# Elasticsearch es01 and Kibana kb01 from the elastic/eck-stack chart (release eck-stack).
#
#   stack.sh            apply, then wait for Elasticsearch and Kibana
#   stack.sh apply      helm upgrade --install only
#   stack.sh wait-es    wait until es01 is green on the desired version
#   stack.sh wait-kb    wait until kb01 is available
#
# The version comes from HELM_ES_VERSION / HELM_KB_VERSION when set, otherwise
# from the deployed release, otherwise from the config/versions.yaml baseline.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

STACK_TIMEOUT="${HELM_STACK_TIMEOUT:-1500}"
VALUES_FILE="${HELM_GEN_VALUES_DIR}/eck-stack.runtime.json"
ES_NODE_COUNT=$((ES_MASTER_COUNT + ES_DATA_COUNT))

stack_apply() {
  local es_version kb_version chart
  helm_require_cluster
  kctl get crd elasticsearches.elasticsearch.k8s.elastic.co >/dev/null 2>&1 ||
    die "ECK CRDs are not installed — run: make helm-operator"
  helm_service_ready "${OPERATOR_NS}" elastic-operator-webhook ||
    die "The ECK operator webhook is not ready — run: make helm-operator"

  helm_ensure_minio_credentials
  helm_ensure_minio_certs
  helm_ensure_app_password
  es_version="$(helm_desired_es_version)"
  kb_version="$(helm_desired_kb_version)"
  chart="$(helm_chart_path "${ELASTIC_CHART_REPO}" eck-stack "${HELM_ECK_STACK_CHART_VERSION}")"

  (
    umask 077
    jq -n \
      --arg es_version "${es_version}" \
      --arg kb_version "${kb_version}" \
      --arg es_host "${ES_HOST}" \
      --arg kb_host "${KB_HOST}" \
      --arg access_key "${MINIO_ACCESS_KEY}" \
      --arg secret_key "${MINIO_SECRET_KEY}" \
      --arg app_user "${APP_ES_USER}" \
      --arg app_password "${APP_ES_PASSWORD}" \
      '{
        "eck-elasticsearch": {
          version: $es_version,
          ingress: {hosts: [{host: $es_host, path: "/(.*)"}]}
        },
        "eck-kibana": {
          version: $kb_version,
          ingress: {hosts: [{host: $kb_host, path: "/(.*)"}]}
        },
        snapshotRepository: {accessKey: $access_key, secretKey: $secret_key},
        searchDemo: {username: $app_user, password: $app_password}
      }' >"${VALUES_FILE}"
  )

  log "Applying eck-stack chart ${HELM_ECK_STACK_CHART_VERSION}: Elasticsearch ${es_version}, Kibana ${kb_version}…"
  log "  helm upgrade --install ${STACK_RELEASE} elastic/eck-stack --version ${HELM_ECK_STACK_CHART_VERSION} -n ${STACK_NS} -f helm/values/eck-stack.yaml -f generated/helm/values/eck-stack.runtime.json"
  helm_apply "${STACK_RELEASE}" "${STACK_NS}" "${chart}" \
    --values "${HELM_VALUES_DIR}/eck-stack.yaml" \
    --values "${VALUES_FILE}" \
    --set-file "snapshotRepository.caCert=${HELM_GEN_CERTS_DIR}/minio-ca.crt"

  helm_step_detail "eck-stack applied (Elasticsearch ${es_version}, Kibana ${kb_version}): $(helm_release_summary "${STACK_RELEASE}" "${STACK_NS}")"
}

stack_diagnostics() {
  warn "Stack resources in ${STACK_NS}:"
  kctl -n "${STACK_NS}" get elasticsearch,kibana,pods -o wide 2>/dev/null || true
  kctl -n "${STACK_NS}" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 || true
}

stack_wait_es() {
  local desired start now state last="" json
  helm_require_cluster
  desired="$(helm_desired_es_version)"
  start="$(date +%s)"
  log "Waiting for Elasticsearch ${ES_NAME} to be green with ${ES_NODE_COUNT} nodes on ${desired} (timeout ${STACK_TIMEOUT}s)…"
  while true; do
    json="$(kctl -n "${STACK_NS}" get elasticsearch "${ES_NAME}" -o json 2>/dev/null || echo '{}')"
    state="$(printf '%s' "${json}" | jq -r '
      "phase=\(.status.phase // "-") health=\(.status.health // "-") nodes=\(.status.availableNodes // 0) version=\(.status.version // "-")"')"
    if [[ "${state}" != "${last}" ]]; then
      log "  ${ES_NAME}: ${state}"
      last="${state}"
    fi
    if printf '%s' "${json}" | jq -e --arg v "${desired}" --argjson n "${ES_NODE_COUNT}" '
        .status.phase == "Ready" and .status.health == "green"
        and .status.availableNodes == $n and .status.version == $v
        and ((.status.observedGeneration // .metadata.generation) == .metadata.generation)' >/dev/null 2>&1; then
      break
    fi
    if printf '%s' "${json}" | jq -e '.status.phase == "Invalid"' >/dev/null 2>&1; then
      stack_diagnostics
      die "Elasticsearch ${ES_NAME} is Invalid — the operator rejected the spec"
    fi
    now="$(date +%s)"
    if [[ $((now - start)) -ge "${STACK_TIMEOUT}" ]]; then
      stack_diagnostics
      die "Timed out after ${STACK_TIMEOUT}s waiting for Elasticsearch ${ES_NAME} (${state})"
    fi
    sleep 5
  done

  es_reachable() {
    es GET "/" 2>/dev/null | jq -e '.version.number' >/dev/null 2>&1
  }
  log "Checking Elasticsearch through ingress (${ES_URL})…"
  retry 36 5 es_reachable
  helm_step_detail "Elasticsearch ${ES_NAME} green: ${ES_NODE_COUNT} nodes on ${desired} (${ES_MASTER_COUNT} master, ${ES_DATA_COUNT} data)"
}

stack_wait_kb() {
  local desired start now state last="" json
  helm_require_cluster
  desired="$(helm_desired_kb_version)"
  start="$(date +%s)"
  log "Waiting for Kibana ${KB_NAME} to be green on ${desired} (timeout ${STACK_TIMEOUT}s)…"
  while true; do
    json="$(kctl -n "${STACK_NS}" get kibana "${KB_NAME}" -o json 2>/dev/null || echo '{}')"
    state="$(printf '%s' "${json}" | jq -r '
      "health=\(.status.health // "-") nodes=\(.status.availableNodes // 0) version=\(.status.version // "-") association=\(.status.associationStatus // "-")"')"
    if [[ "${state}" != "${last}" ]]; then
      log "  ${KB_NAME}: ${state}"
      last="${state}"
    fi
    if printf '%s' "${json}" | jq -e --arg v "${desired}" '
        .status.health == "green" and .status.availableNodes == (.spec.count // 1)
        and .status.version == $v
        and ((.status.observedGeneration // .metadata.generation) == .metadata.generation)' >/dev/null 2>&1; then
      break
    fi
    now="$(date +%s)"
    if [[ $((now - start)) -ge "${STACK_TIMEOUT}" ]]; then
      stack_diagnostics
      die "Timed out after ${STACK_TIMEOUT}s waiting for Kibana ${KB_NAME} (${state})"
    fi
    sleep 5
  done

  kb_available() {
    kb GET "/api/status" 2>/dev/null | jq -e '.status.overall.level == "available"' >/dev/null 2>&1
  }
  log "Checking Kibana through ingress (${KB_URL})…"
  retry 36 5 kb_available
  helm_step_detail "Kibana ${KB_NAME} available on ${desired}"
}

case "${1:-all}" in
  apply) stack_apply ;;
  wait-es) stack_wait_es ;;
  wait-kb) stack_wait_kb ;;
  all)
    stack_apply
    stack_wait_es
    stack_wait_kb
    ;;
  *) die "Usage: $0 [apply|wait-es|wait-kb]" ;;
esac
