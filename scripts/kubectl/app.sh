#!/usr/bin/env bash
# The search-demo workload, from the manifests in kubectl/manifests/search-demo/.
#
#   app.sh [install]        kubectl apply the manifests (make kubectl-app)
#   app.sh start            same, with at least one replica (make kubectl-app-start)
#   app.sh stop             kubectl scale to zero replicas (make kubectl-app-stop)
#   app.sh traffic <mode>   peak | offpeak | pause (make kubectl-traffic-<mode>)
#   app.sh stats <label>    save the app's /stats to the run directory
#   app.sh report <a> <b>   error rate between two saved /stats (make kubectl-app-report)
#
# install and start read Elasticsearch's CA and the app password again, so they
# also repair the app after the stack was reinstalled. stop and traffic change
# one object each and do not need Elasticsearch.
#
# KUBECTL_TRAFFIC_MODE=peak|offpeak|pause sets the mode for install and start; when
# unset, the running app keeps its mode and a new install starts in peak.
# KUBECTL_APP_REPLICAS sets the replica count for install and start (default 1).
# APP_MAX_FAIL_PCT (default 1) is the error rate report accepts when
# APP_ENFORCE_FAIL_PCT=1.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

APP_MAX_FAIL_PCT="${APP_MAX_FAIL_PCT:-1}"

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
  kc_note "Image ${APP_IMAGE} was gone from ${missing} (kubelet image garbage collection); imported again" \
    actor=make "target=${APP_IMAGE}"
}

app_install() {
  local image_id es_ca traffic_mode replicas dir app_ca ca_print secrets_sha
  kc_require_cluster
  kc_service_ready "${STACK_NS}" "${ES_NAME}-es-http" ||
    die "Elasticsearch ${ES_NAME} has no ready nodes — run: make kubectl-stack"
  es GET "/_alias/${APP_ORDERS_ALIAS}" 2>/dev/null |
    jq -e 'type == "object" and (has("error") | not) and length > 0' >/dev/null 2>&1 ||
    die "Orders alias ${APP_ORDERS_ALIAS} is missing — run: make kubectl-seed"

  kc_ensure_app_password

  image_id="$(docker image inspect --format '{{.Id}}' "${APP_IMAGE}" 2>/dev/null || true)"
  [[ -n "${image_id}" ]] || die "Image ${APP_IMAGE} not found — run: make kubectl-app-build"

  # The app verifies Elasticsearch's certificate against the CA ECK generated.
  es_ca="$(kc_secret_value "${STACK_NS}" "${ES_NAME}-es-http-certs-public" ca.crt)"
  [[ "${es_ca}" == *BEGIN* ]] || die "Could not read ca.crt from secret ${STACK_NS}/${ES_NAME}-es-http-certs-public"

  traffic_mode="${KUBECTL_TRAFFIC_MODE:-}"
  if [[ -z "${traffic_mode}" ]]; then
    traffic_mode="$(kc_app_traffic_mode)"
  fi
  traffic_mode="${traffic_mode:-peak}"
  case "${traffic_mode}" in
    peak | offpeak | pause) ;;
    *) die "KUBECTL_TRAFFIC_MODE must be peak, offpeak or pause (got '${traffic_mode}')" ;;
  esac
  replicas="${KUBECTL_APP_REPLICAS:-1}"
  [[ "${replicas}" =~ ^[0-9]+$ ]] || die "KUBECTL_APP_REPLICAS must be a number (got '${replicas}')"

  # The pod annotations change when the image was rebuilt under the same tag,
  # or when the CA or the password changed, so the apply rolls the pod then.
  secrets_sha="$(kc_sha256 "${es_ca}" "${APP_ES_PASSWORD}")"
  dir="$(kc_render search-demo \
    "APP_IMAGE=${APP_IMAGE}" \
    "APP_IMAGE_ID=${image_id}" \
    "APP_REPLICAS=${replicas}" \
    "APP_SECRETS_SHA256=${secrets_sha}" \
    "APP_HOST=${APP_HOST}" \
    "TRAFFIC_MODE=${traffic_mode}")"

  [[ "${replicas}" == "0" ]] || app_ensure_image_on_nodes
  log "Installing search-demo (namespace ${APP_NS}, ${replicas} replica(s), traffic ${traffic_mode})…"
  kc_run apply -f "${dir}/00-namespace.yaml" | sed 's/^/    /'
  log "  kubectl create secret … --dry-run=client -o yaml | kubectl apply -f -   (search-demo-es-credentials, search-demo-es-ca)"
  kc_apply_secret "${APP_NS}" search-demo-es-credentials \
    --from-file=username=<(printf '%s' "${APP_ES_USER}") \
    --from-file=password=<(printf '%s' "${APP_ES_PASSWORD}")
  kc_apply_secret "${APP_NS}" search-demo-es-ca \
    --from-file=tls.crt=<(printf '%s\n' "${es_ca}")
  kc_run apply -f "${dir}" | sed 's/^/    /'

  # The app verifies Elasticsearch against its own copy of the CA. The operator
  # issues a new CA when the stack is reinstalled, so prove the copy is current.
  app_ca="$(kc_secret_value "${APP_NS}" search-demo-es-ca tls.crt)"
  es_ca="$(kc_secret_value "${STACK_NS}" "${ES_NAME}-es-http-certs-public" ca.crt)"
  [[ -n "${app_ca}" && "$(printf '%s' "${app_ca}" | tr -d '[:space:]')" == "$(printf '%s' "${es_ca}" | tr -d '[:space:]')" ]] ||
    die "Secret ${APP_NS}/search-demo-es-ca does not hold the CA of ${ES_NAME} — run make kubectl-app-start again"
  ca_print="$(printf '%s\n' "${es_ca}" | openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//; s/://g' | cut -c1-16)"
  ok "the app's copy of the Elasticsearch CA matches ${ES_NAME} (sha256 ${ca_print:-?}…)"

  if [[ "${replicas}" == "0" ]]; then
    kctl -n "${APP_NS}" wait --for=delete pod -l app.kubernetes.io/name=search-demo --timeout=120s >/dev/null 2>&1 || true
    kc_step_detail "search-demo applied with 0 replicas (stopped), CA of ${ES_NAME} current (sha256 ${ca_print:-?}…)"
    return 0
  fi
  log "Waiting for the search-demo rollout…"
  kctl -n "${APP_NS}" rollout status deployment/search-demo --timeout=300s
  log "Checking the app through ingress (${APP_URL}/healthz)…"
  retry 24 5 app_healthy
  kc_step_detail "search-demo healthy at ${APP_URL} (traffic ${traffic_mode}), CA of ${ES_NAME} current (sha256 ${ca_print:-?}…)"
}

app_require_installed() {
  kc_require_cluster
  kctl -n "${APP_NS}" get deployment search-demo -o name >/dev/null 2>&1 ||
    die "search-demo is not installed — run: make kubectl-app"
}

# Stop: one imperative command. The manifest still says one replica, so the
# next `make kubectl-app-start` (a kubectl apply) starts it again.
app_stop() {
  app_require_installed
  log "Stopping search-demo:"
  kc_run -n "${APP_NS}" scale deployment/search-demo --replicas=0 | sed 's/^/    /'
  kctl -n "${APP_NS}" wait --for=delete pod -l app.kubernetes.io/name=search-demo --timeout=120s >/dev/null 2>&1 || true
  kc_step_detail "search-demo stopped (kubectl scale --replicas=0)"
}

# Traffic: apply the one ConfigMap that holds the mode. The app re-reads the
# mounted file, so no pod restarts.
app_traffic() {
  local mode="${1:-}" attempt seen="" dir
  case "${mode}" in
    peak | offpeak | pause) ;;
    *) die "Usage: $0 traffic <peak|offpeak|pause>" ;;
  esac
  app_require_installed
  # Only 11-traffic.yaml is applied; the other placeholders are not used here.
  dir="$(kc_render search-demo \
    "APP_IMAGE=${APP_IMAGE}" "APP_IMAGE_ID=unused" "APP_REPLICAS=1" "APP_SECRETS_SHA256=unused" \
    "APP_HOST=${APP_HOST}" "TRAFFIC_MODE=${mode}")"
  log "Setting traffic to ${mode}:"
  kc_run apply -f "${dir}/11-traffic.yaml" | sed 's/^/    /'
  if [[ "$(kc_app_replicas)" == "0" ]]; then
    kc_step_detail "Traffic mode set to ${mode}; search-demo is stopped (0 replicas)"
    return 0
  fi
  # The app re-reads the mounted ConfigMap; the kubelet can take a minute to refresh it.
  log "Waiting for the app to report mode ${mode}…"
  for attempt in $(seq 1 60); do
    seen="$(kc_app_mode)"
    [[ "${seen}" == "${mode}" ]] && break
    sleep 3
  done
  [[ "${seen}" == "${mode}" ]] || die "The app still reports traffic mode '${seen:-unreachable}' after 180s, expected ${mode}"
  kc_step_detail "Traffic ${mode}: the app reports mode ${mode} (after $((attempt * 3 - 3))s)"
}

app_stats() {
  local label="${1:-}" file stats
  [[ -n "${label}" ]] || die "Usage: $0 stats <label>"
  file="$(kc_run_dir)/app-stats-${label}.json"
  # The per-minute latency samples are large and not needed for the report.
  stats="$(kc_app_stats | jq -c 'del(.per_minute[]?.latencies_ms)' 2>/dev/null || true)"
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
  dir="$(kc_run_dir)"
  fa="${dir}/app-stats-${a}.json"
  fb="${dir}/app-stats-${b}.json"
  if [[ ! -s "${fb}" ]]; then
    kc_step_detail "No app stats for '${b}' — error rate not measured"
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
      kc_die_detail "${line} — above APP_MAX_FAIL_PCT=${APP_MAX_FAIL_PCT}%"
    fi
    warn "${line} — above APP_MAX_FAIL_PCT=${APP_MAX_FAIL_PCT}% (not enforced for this run)"
    kc_step_detail_quiet "${line} — above APP_MAX_FAIL_PCT=${APP_MAX_FAIL_PCT}% (not enforced)"
    return 0
  fi
  kc_step_detail "${line} (limit ${APP_MAX_FAIL_PCT}%)"
}

case "${1:-install}" in
  install) app_install ;;
  start)
    KUBECTL_APP_REPLICAS="${KUBECTL_APP_REPLICAS:-1}"
    [[ "${KUBECTL_APP_REPLICAS}" != "0" ]] || KUBECTL_APP_REPLICAS=1
    app_install
    ;;
  stop) app_stop ;;
  traffic) app_traffic "${2:-}" ;;
  stats) app_stats "${2:-}" ;;
  report) app_report "${2:-pre}" "${3:-post}" ;;
  *) die "Usage: $0 [install|start|stop|traffic <peak|offpeak|pause>|stats <label>|report <a> <b>]" ;;
esac
