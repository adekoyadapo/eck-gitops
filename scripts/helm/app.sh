#!/usr/bin/env bash
# The search-demo workload, from the local chart helm/charts/search-demo.
# Everything here goes through the search-demo Helm release.
#
#   app.sh [install]        install or upgrade the release (make helm-app)
#   app.sh start            same, with at least one replica (make helm-app-start)
#   app.sh stop             scale to zero replicas (make helm-app-stop)
#   app.sh traffic <mode>   peak | offpeak | pause (make helm-traffic-<mode>)
#   app.sh stats <label>    save the app's /stats to the run directory
#   app.sh report <a> <b>   error rate between two saved /stats (make helm-app-report)
#
# install and start read Elasticsearch's CA and the app password again, so they
# also repair the app after the stack was reinstalled. stop and traffic only
# change one value of the deployed release and do not need Elasticsearch.
#
# HELM_TRAFFIC_MODE=peak|offpeak|pause sets the mode for install and start; when
# unset, the deployed release keeps its mode and a new install starts in peak.
# HELM_APP_REPLICAS sets the replica count for install and start (default 1).
# APP_MAX_FAIL_PCT (default 1) is the error rate report accepts when
# APP_ENFORCE_FAIL_PCT=1.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

APP_MAX_FAIL_PCT="${APP_MAX_FAIL_PCT:-1}"
APP_TMP_VALUES=""
trap 'rm -f "${APP_TMP_VALUES}"' EXIT

app_healthy() {
  curl -s --connect-timeout 5 --max-time 15 "${APP_URL}/healthz" 2>/dev/null |
    jq -e '.status == "ok"' >/dev/null 2>&1
}

# The app image is imported into the k3d nodes, not pulled from a registry.
# The kubelet removes unused images when a node's disk fills up (each upgrade
# leaves one more Elasticsearch and Kibana image behind), and the app's image
# is unused while the app is stopped. So look before starting a pod, and
# import the image again where it is gone.
app_ensure_image_on_nodes() {
  local node missing=""
  for node in $(kctl get nodes -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
    docker exec "${node}" crictl inspecti -q "${APP_IMAGE}" >/dev/null 2>&1 ||
      missing="${missing:+${missing}, }${node}"
  done
  [[ -n "${missing}" ]] || return 0
  warn "Image ${APP_IMAGE} is no longer on ${missing} (the kubelet removes unused images when disk runs low) — importing it again"
  k3d image import "${APP_IMAGE}" -c "${CLUSTER_NAME}" >/dev/null
  helm_note "Image ${APP_IMAGE} was gone from ${missing} (kubelet image garbage collection); imported again" \
    actor=make "target=${APP_IMAGE}"
}

app_install() {
  local image_id es_ca traffic_mode replicas app_repository app_tag values_file es_ca_file app_ca ca_print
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
  es_ca_file="${HELM_GEN_CERTS_DIR}/${ES_NAME}-http-ca.crt"
  es_ca="$(helm_secret_value "${STACK_NS}" "${ES_NAME}-es-http-certs-public" ca.crt)"
  [[ "${es_ca}" == *BEGIN* ]] || die "Could not read ca.crt from secret ${STACK_NS}/${ES_NAME}-es-http-certs-public"
  printf '%s\n' "${es_ca}" >"${es_ca_file}"

  traffic_mode="${HELM_TRAFFIC_MODE:-}"
  if [[ -z "${traffic_mode}" ]]; then
    traffic_mode="$(helm_release_value "${APP_RELEASE}" "${APP_NS}" '.traffic.mode')"
  fi
  traffic_mode="${traffic_mode:-peak}"
  replicas="${HELM_APP_REPLICAS:-1}"

  app_repository="${APP_IMAGE}"
  app_tag="latest"
  if [[ "${APP_IMAGE##*/}" == *:* ]]; then
    app_repository="${APP_IMAGE%:*}"
    app_tag="${APP_IMAGE##*:}"
  fi

  values_file="${HELM_GEN_VALUES_DIR}/search-demo.runtime.json"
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
      --argjson replicas "${replicas}" \
      '{
        image: {repository: $repository, tag: $tag, id: $image_id},
        replicas: $replicas,
        elasticsearch: {host: $es_host, username: $user, password: $password},
        traffic: {mode: $mode},
        ingress: {host: $host}
      }' >"${values_file}"
  )

  [[ "${replicas}" == "0" ]] || app_ensure_image_on_nodes
  log "Installing search-demo chart (release ${APP_RELEASE}, namespace ${APP_NS}, ${replicas} replica(s), traffic ${traffic_mode})…"
  helm_apply "${APP_RELEASE}" "${APP_NS}" "${HELM_CHARTS_DIR}/search-demo" \
    --values "${values_file}" \
    --set-file "elasticsearch.caCert=${es_ca_file}" \
    --wait --timeout 5m

  # The app verifies Elasticsearch against its own copy of the CA. The operator
  # issues a new CA when the stack is reinstalled, so prove the copy is current.
  app_ca="$(helm_secret_value "${APP_NS}" search-demo-es-ca tls.crt)"
  es_ca="$(helm_secret_value "${STACK_NS}" "${ES_NAME}-es-http-certs-public" ca.crt)"
  [[ -n "${app_ca}" && "$(printf '%s' "${app_ca}" | tr -d '[:space:]')" == "$(printf '%s' "${es_ca}" | tr -d '[:space:]')" ]] ||
    die "Secret ${APP_NS}/search-demo-es-ca does not hold the CA of ${ES_NAME} — run make helm-app-start again"
  ca_print="$(printf '%s\n' "${es_ca}" | openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//; s/://g' | cut -c1-16)"
  ok "the app's copy of the Elasticsearch CA matches ${ES_NAME} (sha256 ${ca_print:-?}…)"

  if [[ "${replicas}" == "0" ]]; then
    helm_step_detail "search-demo installed with 0 replicas (stopped), CA of ${ES_NAME} current (sha256 ${ca_print:-?}…): $(helm_release_summary "${APP_RELEASE}" "${APP_NS}")"
    return 0
  fi
  log "Waiting for the search-demo rollout…"
  kctl -n "${APP_NS}" rollout status deployment/search-demo --timeout=180s
  log "Checking the app through ingress (${APP_URL}/healthz)…"
  retry 24 5 app_healthy
  helm_step_detail "search-demo healthy at ${APP_URL} (traffic ${traffic_mode}), CA of ${ES_NAME} current (sha256 ${ca_print:-?}…): $(helm_release_summary "${APP_RELEASE}" "${APP_NS}")"
}

# app_set <helm args ...>: upgrade the release with the values it already has
# plus the given overrides. Needs the release, not Elasticsearch.
app_set() {
  helm_require_cluster
  [[ -n "$(helm_release_json "${APP_RELEASE}" "${APP_NS}")" ]] ||
    die "Release ${APP_RELEASE} is not installed — run: make helm-app"
  APP_TMP_VALUES="$(mktemp -t search-demo-values.XXXXXX)"
  hctl get values "${APP_RELEASE}" --namespace "${APP_NS}" --output json >"${APP_TMP_VALUES}" ||
    die "Could not read the values of release ${APP_RELEASE}"
  helm_apply "${APP_RELEASE}" "${APP_NS}" "${HELM_CHARTS_DIR}/search-demo" \
    --values "${APP_TMP_VALUES}" "$@" --wait --timeout 3m
  rm -f "${APP_TMP_VALUES}"
}

app_stop() {
  log "Stopping search-demo: helm upgrade ${APP_RELEASE} --set replicas=0"
  app_set --set replicas=0
  kctl -n "${APP_NS}" wait --for=delete pod -l app.kubernetes.io/name=search-demo --timeout=120s >/dev/null 2>&1 || true
  helm_step_detail "search-demo stopped (0 replicas): $(helm_release_summary "${APP_RELEASE}" "${APP_NS}")"
}

app_traffic() {
  local mode="${1:-}" attempt seen=""
  case "${mode}" in
    peak | offpeak | pause) ;;
    *) die "Usage: $0 traffic <peak|offpeak|pause>" ;;
  esac
  log "Setting traffic to ${mode}: helm upgrade ${APP_RELEASE} --set traffic.mode=${mode}"
  app_set --set "traffic.mode=${mode}"
  if [[ "$(helm_app_replicas)" == "0" ]]; then
    helm_step_detail "Traffic mode set to ${mode}; search-demo is stopped (0 replicas)"
    return 0
  fi
  # The app re-reads the mounted ConfigMap; the kubelet can take a minute to refresh it.
  log "Waiting for the app to report mode ${mode}…"
  for attempt in $(seq 1 60); do
    seen="$(helm_app_mode)"
    [[ "${seen}" == "${mode}" ]] && break
    sleep 3
  done
  [[ "${seen}" == "${mode}" ]] || die "The app still reports traffic mode '${seen:-unreachable}' after 180s, expected ${mode}"
  helm_step_detail "Traffic ${mode}: the app reports mode ${mode} (after $((attempt * 3 - 3))s)"
}

app_stats() {
  local label="${1:-}" file stats
  [[ -n "${label}" ]] || die "Usage: $0 stats <label>"
  file="$(helm_run_dir)/app-stats-${label}.json"
  # The per-minute latency samples are large and not needed for the report.
  stats="$(helm_app_stats | jq -c 'del(.per_minute[]?.latencies_ms)' 2>/dev/null || true)"
  if [[ -z "${stats}" ]]; then
    rm -f "${file}"
    warn "search-demo /stats is not reachable — no app stats saved for '${label}'"
    return 0
  fi
  printf '%s\n' "${stats}" >"${file}"
  ok "App stats '${label}' saved: $(printf '%s' "${stats}" | jq -r '"ok \(.totals.ok // 0), retried-ok \(.totals["retried-ok"] // 0), failed \(.totals.failed // 0), mode \(.mode)"')"
}

# Error rate of the app between two saved /stats. Counters restart with the
# pod, so a lower total in the second file means the window starts at zero.
app_report() {
  local a="${1:-pre}" b="${2:-post}" dir fa fb report line over
  dir="$(helm_run_dir)"
  fa="${dir}/app-stats-${a}.json"
  fb="${dir}/app-stats-${b}.json"
  if [[ ! -s "${fb}" ]]; then
    helm_step_detail "No app stats for '${b}' — error rate not measured"
    return 0
  fi
  [[ -s "${fa}" ]] || echo '{"totals": {}}' >"${fa}"
  report="$(jq -n --slurpfile a "${fa}" --slurpfile b "${fb}" --argjson max "${APP_MAX_FAIL_PCT}" '
    def tot($s): {ok: ($s.totals.ok // 0), retried: ($s.totals["retried-ok"] // 0), failed: ($s.totals.failed // 0)};
    def sum($t): $t.ok + $t.retried + $t.failed;
    def pct($f; $n): if $n == 0 then 0 else (($f / $n) * 10000 | round) / 100 end;
    tot($a[0]) as $pre | tot($b[0]) as $post
    | (sum($post) < sum($pre)) as $restarted
    | (if $restarted then $post
       else {ok: ($post.ok - $pre.ok), retried: ($post.retried - $pre.retried), failed: ($post.failed - $pre.failed)} end) as $win
    | {
        before: {operations: sum($pre), failed: $pre.failed, fail_pct: pct($pre.failed; sum($pre))},
        window: {operations: sum($win), ok: $win.ok, retried_ok: $win.retried, failed: $win.failed,
                 fail_pct: pct($win.failed; sum($win))},
        after: {operations: sum($post), failed: $post.failed, fail_pct: pct($post.failed; sum($post))},
        app_restarted_in_window: $restarted,
        error_classes_after: ($b[0].error_classes // {}),
        p95_ms_before: ($a[0].latency_ms.p95 // null), p95_ms_after: ($b[0].latency_ms.p95 // null),
        max_fail_pct: $max
      }')"
  printf '%s\n' "${report}" >"${dir}/app-report-${a}-to-${b}.json"
  line="$(printf '%s' "${report}" | jq -r '
    "App error rate: before \(.before.fail_pct)% (\(.before.failed) failed of \(.before.operations)); "
    + "during the run \(.window.fail_pct)% (\(.window.failed) failed, \(.window.retried_ok) succeeded after a retry, of \(.window.operations))"
    + (if .app_restarted_in_window then "; the app pod restarted in between, so the window counts from its start" else "" end)')"
  over="$(printf '%s' "${report}" | jq -r 'if .window.fail_pct > .max_fail_pct then 1 else 0 end')"
  if [[ "${over}" == "1" ]]; then
    if [[ "${APP_ENFORCE_FAIL_PCT:-0}" == "1" ]]; then
      helm_die_detail "${line} — above APP_MAX_FAIL_PCT=${APP_MAX_FAIL_PCT}%"
    fi
    warn "${line} — above APP_MAX_FAIL_PCT=${APP_MAX_FAIL_PCT}% (not enforced for this run)"
    helm_step_detail_quiet "${line} — above APP_MAX_FAIL_PCT=${APP_MAX_FAIL_PCT}% (not enforced)"
    return 0
  fi
  helm_step_detail "${line} (limit ${APP_MAX_FAIL_PCT}%)"
}

case "${1:-install}" in
  install) app_install ;;
  start)
    HELM_APP_REPLICAS="${HELM_APP_REPLICAS:-1}"
    [[ "${HELM_APP_REPLICAS}" != "0" ]] || HELM_APP_REPLICAS=1
    app_install
    ;;
  stop) app_stop ;;
  traffic) app_traffic "${2:-}" ;;
  stats) app_stats "${2:-}" ;;
  report) app_report "${2:-pre}" "${3:-post}" ;;
  *) die "Usage: $0 [install|start|stop|traffic <peak|offpeak|pause>|stats <label>|report <a> <b>]" ;;
esac
