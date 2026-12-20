#!/usr/bin/env bash
# Elasticsearch es01 and Kibana kb01 from the elastic/eck-stack chart (release eck-stack).
#
#   stack.sh            apply, then wait for Elasticsearch and Kibana
#   stack.sh apply      helm upgrade --install only
#   stack.sh wait-es    follow the operator until es01 is green on the desired version
#   stack.sh wait-kb    follow the operator until kb01 is available
#   stack.sh uninstall  helm uninstall, then wait until pods and volumes are gone
#
# The version comes from HELM_ES_VERSION / HELM_KB_VERSION when set, otherwise
# from the deployed release, otherwise from the config/versions.yaml baseline.
#
# Overrides for one apply (used by the rollback and scenario targets; they are
# not kept by the next apply):
#   HELM_ES_IMAGE, HELM_KB_IMAGE   full image reference instead of the default
#   HELM_STACK_KIBANA=0            leave Kibana out of the release
#   HELM_STACK_EXTRA_VALUES        one more values file, applied last
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"
# shellcheck source=scripts/helm/roll.sh disable=SC1091
source "${SCRIPT_DIR}/roll.sh"

STACK_TIMEOUT="${HELM_STACK_TIMEOUT:-1500}"
VALUES_FILE="${HELM_GEN_VALUES_DIR}/eck-stack.runtime.json"
ES_NODE_COUNT=$((ES_MASTER_COUNT + ES_DATA_COUNT))

stack_apply() {
  local es_version kb_version chart what
  local extra=()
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

  what="Elasticsearch ${es_version}, Kibana ${kb_version}"
  if [[ -n "${HELM_ES_IMAGE:-}" ]]; then
    extra+=(--set "eck-elasticsearch.image=${HELM_ES_IMAGE}")
    what="${what}, Elasticsearch image ${HELM_ES_IMAGE}"
  fi
  if [[ -n "${HELM_KB_IMAGE:-}" ]]; then
    extra+=(--set "eck-kibana.image=${HELM_KB_IMAGE}")
    what="${what}, Kibana image ${HELM_KB_IMAGE}"
  fi
  if [[ "${HELM_STACK_KIBANA:-1}" == "0" ]]; then
    extra+=(--set "eck-kibana.enabled=false")
    what="Elasticsearch ${es_version}, Kibana left out"
  fi
  if [[ -n "${HELM_STACK_EXTRA_VALUES:-}" ]]; then
    [[ -f "${HELM_STACK_EXTRA_VALUES}" ]] || die "HELM_STACK_EXTRA_VALUES file not found: ${HELM_STACK_EXTRA_VALUES}"
    extra+=(--values "${HELM_STACK_EXTRA_VALUES}")
    what="${what}, extra values ${HELM_STACK_EXTRA_VALUES#"${REPO_ROOT}"/}"
  fi

  # A healthy stack is a revision worth returning to: remember it before changing anything.
  helm_record_rollback_point
  # And remember which pods run now, so the wait that follows sees the first one go down.
  roll_seed_write

  log "Applying eck-stack chart ${HELM_ECK_STACK_CHART_VERSION}: ${what}…"
  log "  helm upgrade --install ${STACK_RELEASE} elastic/eck-stack --version ${HELM_ECK_STACK_CHART_VERSION} -n ${STACK_NS} -f helm/values/eck-stack.yaml -f generated/helm/values/eck-stack.runtime.json ${extra[*]+${extra[*]}}"
  helm_apply "${STACK_RELEASE}" "${STACK_NS}" "${chart}" \
    --values "${HELM_VALUES_DIR}/eck-stack.yaml" \
    --values "${VALUES_FILE}" \
    --set-file "snapshotRepository.caCert=${HELM_GEN_CERTS_DIR}/minio-ca.crt" \
    ${extra[@]+"${extra[@]}"}

  helm_step_detail "eck-stack applied (${what}): $(helm_release_summary "${STACK_RELEASE}" "${STACK_NS}")"
}

stack_diagnostics() {
  warn "Stack resources in ${STACK_NS}:"
  kctl -n "${STACK_NS}" get elasticsearch,kibana,pods -o wide 2>/dev/null || true
  kctl -n "${STACK_NS}" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 || true
}

stack_wait_es() {
  local desired
  helm_require_cluster
  desired="$(helm_desired_es_version)"
  ROLL_RESULT=""
  roll_watch_es "${desired}" "${ES_NODE_COUNT}"

  es_reachable() {
    es GET "/" 2>/dev/null | jq -e '.version.number' >/dev/null 2>&1
  }
  log "Checking Elasticsearch through ingress (${ES_URL})…"
  retry 36 5 es_reachable
  helm_step_detail "Elasticsearch ${ES_NAME} green: ${ES_NODE_COUNT} nodes on ${desired} (${ES_MASTER_COUNT} master, ${ES_DATA_COUNT} data); ${ROLL_RESULT}"
}

stack_wait_kb() {
  local desired
  helm_require_cluster
  desired="$(helm_desired_kb_version)"
  roll_watch_kb "${desired}"

  kb_available() {
    kb GET "/api/status" 2>/dev/null | jq -e '.status.overall.level == "available"' >/dev/null 2>&1
  }
  log "Checking Kibana through ingress (${KB_URL})…"
  retry 36 5 kb_available
  helm_step_detail "Kibana ${KB_NAME} available on ${desired}"
}

# Remove the release and wait until the operator has deleted the pods and the
# volume claims. A new install must not find the old data volumes.
stack_uninstall() {
  local start now left
  helm_require_cluster
  if [[ -z "$(helm_stack_revision)" ]]; then
    helm_step_detail "Release ${STACK_RELEASE} is not installed — nothing to remove"
    return 0
  fi
  log "Removing release ${STACK_RELEASE}: helm uninstall ${STACK_RELEASE} -n ${STACK_NS}"
  hctl uninstall "${STACK_RELEASE}" --namespace "${STACK_NS}"
  helm_forget_rollback_points

  log "Waiting for the operator to delete the Elasticsearch and Kibana pods and the data volumes…"
  start="$(date +%s)"
  while true; do
    left="$(kctl -n "${STACK_NS}" get pods,pvc,elasticsearch,kibana -o name 2>/dev/null | grep -c . || true)"
    [[ "${left}" == "0" ]] && break
    now="$(date +%s)"
    if [[ $((now - start)) -ge 600 ]]; then
      stack_diagnostics
      helm_die_detail "Timed out waiting for ${left} object(s) of the old stack to be deleted"
    fi
    sleep 3
  done
  helm_step_detail "Release ${STACK_RELEASE} removed; pods and data volumes deleted in $(helm_fmt_duration $(($(date +%s) - start)))"
}

case "${1:-all}" in
  apply) stack_apply ;;
  wait-es) stack_wait_es ;;
  wait-kb) stack_wait_kb ;;
  uninstall) stack_uninstall ;;
  all)
    stack_apply
    stack_wait_es
    stack_wait_kb
    ;;
  *) die "Usage: $0 [apply|wait-es|wait-kb|uninstall]" ;;
esac
