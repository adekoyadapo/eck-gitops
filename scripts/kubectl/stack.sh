#!/usr/bin/env bash
# Elasticsearch es01 and Kibana kb01 from the manifests in kubectl/manifests/stack/.
#
#   stack.sh            apply, then wait for Elasticsearch and Kibana
#   stack.sh apply      fill in the manifests and `kubectl apply -f` them
#   stack.sh diff       fill in the manifests and show `kubectl diff -f`; changes nothing
#   stack.sh wait-es    follow the operator until es01 is green on the desired version
#   stack.sh wait-kb    follow the operator until kb01 is available
#   stack.sh delete     `kubectl delete -f`, then wait until pods and volumes are gone
#
# The version comes from KUBECTL_ES_VERSION / KUBECTL_KB_VERSION when set, otherwise
# from the live resources, otherwise from the config/versions.yaml baseline.
#
# Every apply is saved as a revision under generated/kubectl/applied/ (see
# scripts/kubectl/lib.sh): kubectl keeps no history, so this path keeps its own.
#
# Overrides for one apply (used by the rollback and scenario targets; they are
# not kept by the next apply):
#   KUBECTL_ES_IMAGE, KUBECTL_KB_IMAGE   full image reference instead of the default
#   KUBECTL_STACK_KIBANA=0               leave Kibana out
#   KUBECTL_STACK_KB_PATCH_FILE          JSON merge patch for the Kibana manifest
#   KUBECTL_STACK_NOTE                   what that patch is, for the history
#   KUBECTL_STACK_FROM_REVISION          apply the saved manifests of this revision
#   KUBECTL_STACK_DESCRIPTION            why, for the history
#   KUBECTL_STACK_ROLLBACK_POINT=0       do not record the revision in the cluster as a rollback target
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"
# shellcheck source=scripts/kubectl/roll.sh disable=SC1091
source "${SCRIPT_DIR}/roll.sh"

STACK_TIMEOUT="${KUBECTL_STACK_TIMEOUT:-1500}"
ES_NODE_COUNT=$((ES_MASTER_COUNT + ES_DATA_COUNT))

STACK_DIR=""
STACK_ES_VERSION=""
STACK_KB_VERSION=""
STACK_ES_IMAGE=""
STACK_KB_IMAGE=""
STACK_NOTE=""
STACK_WHAT=""

stack_require_operator() {
  kc_require_cluster
  kctl get crd elasticsearches.elasticsearch.k8s.elastic.co >/dev/null 2>&1 ||
    die "ECK CRDs are not installed — run: make kubectl-operator"
  kc_service_ready "${OPERATOR_NS}" "${OPERATOR_WEBHOOK_SERVICE}" ||
    die "The ECK operator webhook is not ready — run: make kubectl-operator"
}

# stack_prepare: put the manifests to apply into generated/kubectl/manifests/stack/
# and set STACK_*.
stack_prepare() {
  local revision="${KUBECTL_STACK_FROM_REVISION:-}"
  STACK_DIR="${KUBECTL_GEN_MANIFESTS_DIR}/stack"

  if [[ -n "${revision}" ]]; then
    # A rollback: the files of an earlier revision, byte for byte.
    kc_revision_exists "${revision}" ||
      die "Revision ${revision} has no saved manifests under generated/kubectl/applied/ — see: make kubectl-history"
    rm -rf "${STACK_DIR}"
    mkdir -p "${STACK_DIR}"
    cp "$(kc_revision_dir "${revision}")"/*.yaml "${STACK_DIR}/"
    STACK_ES_VERSION="$(kc_revision_meta "${revision}" ES_VERSION)"
    STACK_KB_VERSION="$(kc_revision_meta "${revision}" KB_VERSION)"
    STACK_ES_IMAGE="$(kc_revision_meta "${revision}" ES_IMAGE)"
    STACK_KB_IMAGE="$(kc_revision_meta "${revision}" KB_IMAGE)"
    STACK_NOTE="$(kc_revision_meta "${revision}" NOTE)"
    STACK_WHAT="the manifests of revision ${revision}: Elasticsearch ${STACK_ES_VERSION}, Kibana ${STACK_KB_VERSION:-left out}"
    return 0
  fi

  STACK_ES_VERSION="$(kc_desired_es_version)"
  STACK_KB_VERSION="$(kc_desired_kb_version)"
  kc_render stack \
    "ES_VERSION=${STACK_ES_VERSION}" \
    "KB_VERSION=${STACK_KB_VERSION}" \
    "ES_HOST=${ES_HOST}" \
    "KB_HOST=${KB_HOST}" >/dev/null
  STACK_WHAT="Elasticsearch ${STACK_ES_VERSION}, Kibana ${STACK_KB_VERSION}"

  if [[ -n "${KUBECTL_ES_IMAGE:-}" ]]; then
    STACK_ES_IMAGE="${KUBECTL_ES_IMAGE}"
    kc_patch_manifest "${STACK_DIR}/10-elasticsearch.yaml" \
      "$(jq -nc --arg image "${STACK_ES_IMAGE}" '{spec: {image: $image}}')"
    STACK_WHAT="${STACK_WHAT}, Elasticsearch image ${STACK_ES_IMAGE}"
  fi
  if [[ "${KUBECTL_STACK_KIBANA:-1}" == "0" ]]; then
    rm -f "${STACK_DIR}/20-kibana.yaml" "${STACK_DIR}/21-kibana-ingress.yaml"
    STACK_KB_VERSION=""
    STACK_WHAT="Elasticsearch ${STACK_ES_VERSION}, Kibana left out"
    return 0
  fi
  if [[ -n "${KUBECTL_KB_IMAGE:-}" ]]; then
    STACK_KB_IMAGE="${KUBECTL_KB_IMAGE}"
    kc_patch_manifest "${STACK_DIR}/20-kibana.yaml" \
      "$(jq -nc --arg image "${STACK_KB_IMAGE}" '{spec: {image: $image}}')"
    STACK_WHAT="${STACK_WHAT}, Kibana image ${STACK_KB_IMAGE}"
  fi
  if [[ -n "${KUBECTL_STACK_KB_PATCH_FILE:-}" ]]; then
    [[ -f "${KUBECTL_STACK_KB_PATCH_FILE}" ]] ||
      die "KUBECTL_STACK_KB_PATCH_FILE not found: ${KUBECTL_STACK_KB_PATCH_FILE}"
    kc_patch_manifest "${STACK_DIR}/20-kibana.yaml" "$(jq -c . "${KUBECTL_STACK_KB_PATCH_FILE}")"
    STACK_NOTE="${KUBECTL_STACK_NOTE:-patched}"
    STACK_WHAT="${STACK_WHAT}, Kibana manifest patched with ${KUBECTL_STACK_KB_PATCH_FILE#"${REPO_ROOT}"/}"
  fi
}

# stack_apply_secrets: the Secrets the Elasticsearch manifest names. They hold
# credentials, so they are never written into a manifest file.
stack_apply_secrets() {
  kc_ensure_minio_credentials
  kc_ensure_minio_certs
  kc_ensure_app_password
  log "  kubectl create secret … --dry-run=client -o yaml | kubectl apply -f -   (minio-s3-credentials, minio-ca-cert, search-demo-es-user)"
  # Keystore settings of the repository-s3 client "minio".
  kc_apply_secret "${STACK_NS}" minio-s3-credentials \
    --from-file=s3.client.minio.access_key=<(printf '%s' "${MINIO_ACCESS_KEY}") \
    --from-file=s3.client.minio.secret_key=<(printf '%s' "${MINIO_SECRET_KEY}")
  # The demo CA that signed MinIO's certificate; the init container imports it.
  kc_apply_secret "${STACK_NS}" minio-ca-cert \
    "--from-file=ca.crt=${KUBECTL_GEN_CERTS_DIR}/minio-ca.crt"
  # File realm user of the demo application.
  kc_apply_secret "${STACK_NS}" search-demo-es-user --type=kubernetes.io/basic-auth \
    --from-file=username=<(printf '%s' "${APP_ES_USER}") \
    --from-file=password=<(printf '%s' "${APP_ES_PASSWORD}") \
    --from-file=roles=<(printf '%s' "${APP_ES_ROLE}")
}

# stack_show_diff <dir>: what `kubectl apply -f <dir>` would change, from
# `kubectl diff`. Returns 0 when there is a difference, 1 when there is none,
# 2 when the API server could not tell (it runs the admission webhooks too).
stack_show_diff() {
  local dir="$1" out rc=0 shown
  log "  kubectl --context ${KUBECONTEXT} diff -f ${dir#"${REPO_ROOT}"/}/"
  out="$(kctl diff -f "${dir}" 2>&1)" || rc=$?
  case "${rc}" in
    0)
      echo "    no difference: the cluster already holds these manifests"
      return 1
      ;;
    1)
      # Only the changed lines; generation and timestamps change on every apply.
      shown="$(printf '%s\n' "${out}" | grep -E '^[+-]' | grep -Ev '^(\+\+\+|---) ' |
        grep -Ev '^[+-] +(generation|resourceVersion|creationTimestamp|uid): ' || true)"
      if [[ "$(printf '%s\n' "${shown}" | grep -c . || true)" -gt 40 ]]; then
        printf '%s\n' "${shown}" | head -n 40 | sed 's/^/    /'
        echo "    … $(($(printf '%s\n' "${shown}" | grep -c .) - 40)) more changed lines (new objects are shown in full by kubectl diff)"
      else
        printf '%s\n' "${shown}" | sed 's/^/    /'
      fi
      return 0
      ;;
    *)
      printf '%s\n' "${out}" | tail -n 8 | sed 's/^/    /'
      return 2
      ;;
  esac
}

stack_apply() {
  local description revision rc=0
  stack_require_operator
  stack_prepare
  description="${KUBECTL_STACK_DESCRIPTION:-apply ${STACK_WHAT}}"

  # A healthy stack is a revision worth returning to: remember it before changing
  # anything. KUBECTL_STACK_ROLLBACK_POINT=0 skips that, for the second apply of
  # an upgrade (Kibana), when the revision in the cluster is only half of one.
  if [[ "${KUBECTL_STACK_ROLLBACK_POINT:-1}" != "0" ]]; then
    kc_record_rollback_point
  fi
  # And remember which pods run now, so the wait that follows sees the first one go down.
  roll_seed_write

  log "Applying ${STACK_WHAT}…"
  kc_run apply -f "${STACK_DIR}/00-namespace.yaml" | sed 's/^/    /'
  stack_apply_secrets

  log "What the apply will change:"
  stack_show_diff "${STACK_DIR}" || true

  if ! kc_run apply -f "${STACK_DIR}" | sed 's/^/    /'; then
    revision="$(kc_record_revision rejected "${STACK_DIR}" "${description}" \
      "${STACK_ES_VERSION}" "${STACK_KB_VERSION}" "${STACK_ES_IMAGE}" "${STACK_KB_IMAGE}" "${STACK_NOTE}")"
    kc_die_detail "kubectl apply was refused (kept as revision ${revision} in the history, result rejected). The objects listed above as configured or unchanged were applied; the refused one is unchanged in the cluster"
  fi

  # kubectl apply creates and changes objects; it never deletes one that is no
  # longer in the files. Leaving Kibana out therefore takes an explicit delete.
  if [[ -z "${STACK_KB_VERSION}" ]] && kctl -n "${STACK_NS}" get kibana "${KB_NAME}" -o name >/dev/null 2>&1; then
    log "Kibana is not in these manifests, but it exists in the cluster; deleting it:"
    kc_run -n "${STACK_NS}" delete kibana "${KB_NAME}" --ignore-not-found | sed 's/^/    /' || rc=$?
    kc_run -n "${STACK_NS}" delete ingress "${KB_NAME}" --ignore-not-found | sed 's/^/    /' || rc=$?
    [[ "${rc}" == "0" ]] || die "Could not delete Kibana ${KB_NAME}"
  fi

  revision="$(kc_record_revision applied "${STACK_DIR}" "${description}" \
    "${STACK_ES_VERSION}" "${STACK_KB_VERSION}" "${STACK_ES_IMAGE}" "${STACK_KB_IMAGE}" "${STACK_NOTE}")"
  kc_step_detail "kubectl apply done (${STACK_WHAT}); saved as revision ${revision} in generated/kubectl/applied/"
}

stack_diff() {
  local rc=0
  stack_require_operator
  stack_prepare
  log "Comparing the cluster with ${STACK_WHAT} (nothing is changed):"
  stack_show_diff "${STACK_DIR}" || rc=$?
  case "${rc}" in
    0) kc_step_detail "kubectl diff: applying ${STACK_WHAT} would change the cluster as shown" ;;
    1) kc_step_detail "kubectl diff: no difference, the cluster already holds ${STACK_WHAT}" ;;
    *) kc_die_detail "kubectl diff could not compare the manifests with the cluster" ;;
  esac
}

stack_diagnostics() {
  warn "Stack resources in ${STACK_NS}:"
  kctl -n "${STACK_NS}" get elasticsearch,kibana,pods -o wide 2>/dev/null || true
  kctl -n "${STACK_NS}" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 || true
}

stack_wait_es() {
  local desired
  kc_require_cluster
  desired="$(kc_desired_es_version)"
  ROLL_RESULT=""
  roll_watch_es "${desired}" "${ES_NODE_COUNT}"

  es_reachable() {
    es GET "/" 2>/dev/null | jq -e '.version.number' >/dev/null 2>&1
  }
  log "Checking Elasticsearch through ingress (${ES_URL})…"
  retry 36 5 es_reachable
  kc_step_detail "Elasticsearch ${ES_NAME} green: ${ES_NODE_COUNT} nodes on ${desired} (${ES_MASTER_COUNT} master, ${ES_DATA_COUNT} data); ${ROLL_RESULT}"
}

stack_wait_kb() {
  local desired
  kc_require_cluster
  desired="$(kc_desired_kb_version)"
  roll_watch_kb "${desired}"

  kb_available() {
    kb GET "/api/status" 2>/dev/null | jq -e '.status.overall.level == "available"' >/dev/null 2>&1
  }
  log "Checking Kibana through ingress (${KB_URL})…"
  retry 36 5 kb_available
  kc_step_detail "Kibana ${KB_NAME} available on ${desired}"
}

# Delete Elasticsearch and Kibana and wait until the operator has deleted the
# pods and the volume claims. A new install must not find the old data volumes.
# The namespace and the Secrets this path created stay.
stack_delete() {
  local start now left dir file
  local files=()
  kc_require_cluster
  if ! kctl -n "${STACK_NS}" get elasticsearch "${ES_NAME}" -o name >/dev/null 2>&1 &&
    ! kctl -n "${STACK_NS}" get kibana "${KB_NAME}" -o name >/dev/null 2>&1; then
    kc_step_detail "Elasticsearch ${ES_NAME} and Kibana ${KB_NAME} do not exist — nothing to delete"
    return 0
  fi
  # Only the names matter for a delete, so any version fills the placeholders.
  dir="$(kc_render stack "ES_VERSION=$(kc_desired_es_version)" "KB_VERSION=$(kc_desired_kb_version)" \
    "ES_HOST=${ES_HOST}" "KB_HOST=${KB_HOST}")"
  for file in 21-kibana-ingress.yaml 20-kibana.yaml 11-elasticsearch-ingress.yaml 10-elasticsearch.yaml; do
    files+=(-f "${dir}/${file}")
  done
  log "Deleting Elasticsearch ${ES_NAME} and Kibana ${KB_NAME}:"
  kc_run delete "${files[@]}" --ignore-not-found | sed 's/^/    /'
  kc_record_removal "${KUBECTL_STACK_DESCRIPTION:-kubectl delete of Elasticsearch ${ES_NAME} and Kibana ${KB_NAME}}"

  log "Waiting for the operator to delete the Elasticsearch and Kibana pods and the data volumes…"
  start="$(date +%s)"
  while true; do
    left="$(kctl -n "${STACK_NS}" get pods,pvc,elasticsearch,kibana -o name 2>/dev/null | grep -c . || true)"
    [[ "${left}" == "0" ]] && break
    now="$(date +%s)"
    if [[ $((now - start)) -ge 600 ]]; then
      stack_diagnostics
      kc_die_detail "Timed out waiting for ${left} object(s) of the old stack to be deleted"
    fi
    sleep 3
  done
  kc_step_detail "Elasticsearch ${ES_NAME} and Kibana ${KB_NAME} deleted; pods and data volumes gone in $(kc_fmt_duration $(($(date +%s) - start)))"
}

case "${1:-all}" in
  apply) stack_apply ;;
  diff) stack_diff ;;
  wait-es) stack_wait_es ;;
  wait-kb) stack_wait_kb ;;
  delete) stack_delete ;;
  all)
    stack_apply
    stack_wait_es
    stack_wait_kb
    ;;
  *) die "Usage: $0 [apply|diff|wait-es|wait-kb|delete]" ;;
esac
