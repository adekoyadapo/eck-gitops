#!/usr/bin/env bash
# Shared setup for the Helm path (see docs/helm/README.md and docs/flow/CONTRACT.md).
#
# Source this file from a scripts/helm/*.sh stage. It reuses the GitOps path's
# helpers (log/ok/warn/die, retry, resolve_helm, detect_host_ip, catalog_*) and
# then points everything at the Helm path's own cluster and state directory:
#
#   cluster  eck-helm            kube context  k3d-eck-helm
#   state    generated/helm/     events        generated/flow/events.jsonl
#
# Every kubectl and helm call goes through kctl / hctl, which always pass the
# Helm path's context. Nothing here reads or changes the current kube context.
# shellcheck disable=SC2034

HELM_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "${HELM_LIB_DIR}/../common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${HELM_LIB_DIR}/../lib/flow_events.sh"

# ── Fixed names (docs/flow/CONTRACT.md) ──────────────────────────────────────

# common.sh resolves the GitOps cluster name from .env / generated/runtime.env.
# It is exported so stage scripts started by up.sh (which inherit the Helm
# path's CLUSTER_NAME below) still know which cluster the GitOps path uses.
if [[ -z "${GITOPS_CLUSTER_NAME:-}" ]]; then
  GITOPS_CLUSTER_NAME="${CLUSTER_NAME:-eck-gitops}"
  if [[ "${GITOPS_CLUSTER_NAME}" == "eck-helm" ]]; then
    GITOPS_CLUSTER_NAME="eck-gitops"
  fi
fi

CLUSTER_NAME="eck-helm"
KUBECONTEXT="k3d-${CLUSTER_NAME}"
export CLUSTER_NAME KUBECONTEXT GITOPS_CLUSTER_NAME

INGRESS_NS="ingress-nginx"
INGRESS_RELEASE="ingress-nginx"
OPERATOR_NS="elastic-system"
OPERATOR_RELEASE="elastic-operator"
STACK_NS="elastic-stack"
STACK_RELEASE="eck-stack"
MINIO_NS="minio"
MINIO_RELEASE="minio"
APP_NS="search-demo"
APP_RELEASE="search-demo"
ES_NAME="es01"
KB_NAME="kb01"
ES_MASTER_COUNT=3
ES_DATA_COUNT=3

# ── Chart pins (defaults; recorded in the Helm section of .env.example) ──────

INGRESS_NGINX_CHART_REPO="https://kubernetes.github.io/ingress-nginx"
ELASTIC_CHART_REPO="https://helm.elastic.co"
HELM_INGRESS_NGINX_CHART_VERSION_DEFAULT="4.15.1"
HELM_ECK_OPERATOR_CHART_VERSION_DEFAULT="3.6.0"
HELM_ECK_STACK_CHART_VERSION_DEFAULT="0.21.0"
HELM_INGRESS_NGINX_CHART_VERSION="${HELM_INGRESS_NGINX_CHART_VERSION:-${HELM_INGRESS_NGINX_CHART_VERSION_DEFAULT}}"
HELM_ECK_OPERATOR_CHART_VERSION="${HELM_ECK_OPERATOR_CHART_VERSION:-${HELM_ECK_OPERATOR_CHART_VERSION_DEFAULT}}"
HELM_ECK_STACK_CHART_VERSION="${HELM_ECK_STACK_CHART_VERSION:-${HELM_ECK_STACK_CHART_VERSION_DEFAULT}}"

# ── Paths ────────────────────────────────────────────────────────────────────

HELM_DIR="${REPO_ROOT}/helm"
HELM_CHARTS_DIR="${HELM_DIR}/charts"
HELM_VALUES_DIR="${HELM_DIR}/values"
HELM_GEN_DIR="${REPO_ROOT}/generated/helm"
HELM_GEN_VALUES_DIR="${HELM_GEN_DIR}/values"
HELM_GEN_CERTS_DIR="${HELM_GEN_DIR}/certs"
HELM_GEN_CHARTS_DIR="${HELM_GEN_DIR}/charts"

# ── Runtime environment (written by scripts/helm/preflight.sh) ───────────────

# common.sh may have loaded the GitOps path's generated/runtime.env; the Helm
# path's own file wins, and the URLs are always derived from the host IP.
if [[ -f "${HELM_GEN_DIR}/runtime.env" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "${HELM_GEN_DIR}/runtime.env"
  set +a
  CLUSTER_NAME="eck-helm"
  KUBECONTEXT="k3d-${CLUSTER_NAME}"
fi
HOST_IP="${HOST_IP:-$(detect_host_ip)}"
HOST_IP_DASHED="${HOST_IP//./-}"
ES_HOST="${ES_NAME}.${HOST_IP_DASHED}.sslip.io"
KB_HOST="${KB_NAME}.${HOST_IP_DASHED}.sslip.io"
MINIO_CONSOLE_HOST="minio.${HOST_IP_DASHED}.sslip.io"
MINIO_S3_HOST="s3.${HOST_IP_DASHED}.sslip.io"
APP_HOST="search.${HOST_IP_DASHED}.sslip.io"
ES_URL="https://${ES_HOST}"
KB_URL="https://${KB_HOST}"
MINIO_CONSOLE_URL="https://${MINIO_CONSOLE_HOST}"
MINIO_S3_URL="https://${MINIO_S3_HOST}"
APP_URL="http://${APP_HOST}"
export HOST_IP HOST_IP_DASHED ES_URL KB_URL MINIO_CONSOLE_URL MINIO_S3_URL APP_URL

# ── Snapshot repository and demo workload settings ───────────────────────────

MINIO_ENDPOINT_URL="https://minio.${MINIO_NS}.svc.cluster.local:9000"
MINIO_BUCKET="${MINIO_BUCKET:-eck-snapshots}"
MINIO_IMAGE="${MINIO_IMAGE:-alpine/minio:RELEASE.2025-10-15T17-29-55Z}"
MC_IMAGE="${MC_IMAGE:-bitnamilegacy/minio-client:2025.7.21-debian-12-r3}"
SNAPSHOT_REPO="${SNAPSHOT_REPO:-minio-s3}"
S3_CLIENT_NAME="minio"
S3_REGION="${S3_REGION:-us-east-1}"
HELM_SLM_POLICY="${HELM_SLM_POLICY:-eck-helm-critical}"

APP_IMAGE="${APP_IMAGE:-search-demo:local}"
APP_ES_USER="${APP_ES_USER:-search_demo}"
APP_ES_ROLE="search_demo_app"
APP_ORDERS_ALIAS="${APP_ORDERS_ALIAS:-orders}"
APP_ORDERS_WRITE_INDEX="${APP_ORDERS_WRITE_INDEX:-orders-000001}"
APP_LOGS_DATA_STREAM="${APP_LOGS_DATA_STREAM:-logs-search-demo}"

# ── kubectl / helm wrappers ──────────────────────────────────────────────────

# kctl is defined by common.sh and reads KUBECONTEXT at call time. On the Helm
# path it is used for reading and waiting only (get, wait, rollout status, logs).

hctl() {
  "${HELM}" --kube-context "${KUBECONTEXT}" "$@"
}

helm_require_helm() {
  [[ -n "${HELM:-}" ]] || die "No supported Helm CLI found (need Helm 3.2+ or 4; set HELM in .env)"
}

# helm_list [args ...]: `helm list` including failed and pending releases.
# Helm 3 needs --all for that; Helm 4 lists them by default and dropped the flag.
helm_list() {
  local version
  version="$("${HELM}" version --short 2>/dev/null || true)"
  if [[ "${version}" == v3.* ]]; then
    hctl list --all "$@"
  else
    hctl list "$@"
  fi
}

helm_cluster_exists() {
  k3d cluster get "${CLUSTER_NAME}" >/dev/null 2>&1
}

helm_require_cluster() {
  helm_require_helm
  helm_cluster_exists || die "k3d cluster '${CLUSTER_NAME}' does not exist — run: make helm-cluster"
  kctl get --raw /readyz >/dev/null 2>&1 ||
    die "Kubernetes API for context '${KUBECONTEXT}' is not reachable — run: make helm-cluster"
}

# helm_chart_path <repo-url> <chart> <version>
# Prints the path of the pinned chart archive, downloading it once into
# generated/helm/charts/ so later installs and upgrades need no repo access.
helm_chart_path() {
  local repo="$1" chart="$2" version="$3" archive
  archive="${HELM_GEN_CHARTS_DIR}/${chart}-${version}.tgz"
  if [[ ! -s "${archive}" ]]; then
    mkdir -p "${HELM_GEN_CHARTS_DIR}"
    log "Downloading chart ${chart} ${version} from ${repo}…" >&2
    "${HELM}" pull "${chart}" --repo "${repo}" --version "${version}" \
      --destination "${HELM_GEN_CHARTS_DIR}" >&2 ||
      die "Could not download chart ${chart} ${version} from ${repo}"
  fi
  printf '%s' "${archive}"
}

# helm_release_json <release> <namespace>: `helm status` as JSON, empty when absent.
helm_release_json() {
  hctl status "$1" --namespace "$2" --output json 2>/dev/null || true
}

# helm_release_value <release> <namespace> <jq filter>: a user-supplied value of
# the deployed release, or empty when the release or the value does not exist.
helm_release_value() {
  hctl get values "$1" --namespace "$2" --output json 2>/dev/null |
    jq -r "${3} // empty" 2>/dev/null || true
}

# A release left in a pending state by an interrupted run blocks every later
# operation; put it back into a state `helm upgrade --install` accepts.
helm_clear_pending() {
  local release="$1" namespace="$2" status
  status="$(helm_release_json "${release}" "${namespace}" | jq -r '.info.status // empty' 2>/dev/null || true)"
  case "${status}" in
    pending-install)
      warn "Release ${release} is stuck in ${status}; uninstalling it before reinstalling"
      hctl uninstall "${release}" --namespace "${namespace}" >/dev/null
      ;;
    pending-upgrade | pending-rollback)
      warn "Release ${release} is stuck in ${status}; rolling back to the last deployed revision"
      hctl rollback "${release}" --namespace "${namespace}" >/dev/null
      ;;
    *) ;;
  esac
}

# helm_apply <release> <namespace> <chart> [helm args ...]
# Idempotent install-or-upgrade; the release namespace is created by Helm.
helm_apply() {
  local release="$1" namespace="$2" chart="$3"
  shift 3
  helm_clear_pending "${release}" "${namespace}"
  # Chart NOTES are long and written for other setups; keep Helm's summary only.
  hctl upgrade --install "${release}" "${chart}" \
    --namespace "${namespace}" --create-namespace "$@" | sed '/^NOTES:/,$d'
}

# helm_release_summary <release> <namespace>: "eck-stack-0.21.0 revision 3 (deployed)"
helm_release_summary() {
  helm_list --namespace "$2" --filter "^${1}\$" --output json 2>/dev/null |
    jq -r '.[0] | "\(.chart) revision \(.revision) (\(.status))"' 2>/dev/null || true
}

# helm_service_ready <namespace> <service>: true once the Service has a ready endpoint.
helm_service_ready() {
  local ready
  ready="$(kctl -n "$1" get endpointslices -l "kubernetes.io/service-name=$2" \
    -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}{"\n"}{end}' 2>/dev/null || true)"
  [[ "${ready}" == *true* ]]
}

# ── Step results for the flow events ─────────────────────────────────────────

# helm_step_detail <text>: print the stage's one-line result and hand it to
# scripts/helm/up.sh, which attaches it to the step.end event.
helm_step_detail() {
  ok "$*"
  helm_step_detail_quiet "$*"
}

# Same, without printing (for stages whose output already says it).
helm_step_detail_quiet() {
  if [[ -n "${HELM_STEP_DETAIL_FILE:-}" ]]; then
    printf '%s\n' "$*" >"${HELM_STEP_DETAIL_FILE}" 2>/dev/null || true
  fi
}

# ── Generated secrets (kept under generated/helm, never committed) ───────────

helm_gen_dirs() {
  mkdir -p "${HELM_GEN_DIR}" "${HELM_GEN_VALUES_DIR}" "${HELM_GEN_CERTS_DIR}" "${HELM_GEN_CHARTS_DIR}"
  chmod 700 "${HELM_GEN_DIR}" "${HELM_GEN_VALUES_DIR}" "${HELM_GEN_CERTS_DIR}" 2>/dev/null || true
}

helm_random_token() {
  local length="${1:-24}"
  openssl rand -base64 48 | tr -d '/+=\n' | cut -c "1-${length}"
}

# helm_secret_value <namespace> <secret> <key>: decoded value, empty when absent.
helm_secret_value() {
  local namespace="$1" name="$2" key="$3" encoded=""
  encoded="$(kctl -n "${namespace}" get secret "${name}" \
    -o "go-template={{ index .data \"${key}\" }}" 2>/dev/null || true)"
  if [[ -n "${encoded}" && "${encoded}" != "<no value>" ]]; then
    printf '%s' "${encoded}" | base64 -d
  fi
}

# MinIO root credentials: .env values when they are real, otherwise whatever the
# running cluster already uses, otherwise freshly generated ones.
helm_ensure_minio_credentials() {
  local file="${HELM_GEN_DIR}/minio-credentials.env" access="" secret=""
  helm_gen_dirs
  if [[ -n "${MINIO_ACCESS_KEY:-}" && "${MINIO_ACCESS_KEY}" != replace-with-* &&
    -n "${MINIO_SECRET_KEY:-}" && "${MINIO_SECRET_KEY}" != replace-with-* ]]; then
    access="${MINIO_ACCESS_KEY}"
    secret="${MINIO_SECRET_KEY}"
  elif [[ -f "${file}" ]]; then
    access="$(sed -n 's/^MINIO_ACCESS_KEY=//p' "${file}")"
    secret="$(sed -n 's/^MINIO_SECRET_KEY=//p' "${file}")"
  fi
  if [[ -z "${access}" || -z "${secret}" ]]; then
    access="$(helm_secret_value "${MINIO_NS}" minio-credentials MINIO_ROOT_USER)"
    secret="$(helm_secret_value "${MINIO_NS}" minio-credentials MINIO_ROOT_PASSWORD)"
  fi
  if [[ -z "${access}" || -z "${secret}" ]]; then
    access="eckhelm$(helm_random_token 8)"
    secret="$(helm_random_token 32)"
    log "Generated MinIO credentials (MINIO_ACCESS_KEY / MINIO_SECRET_KEY are unset in .env)"
  fi
  [[ "${#access}" -ge 3 && "${#secret}" -ge 8 ]] ||
    die "MinIO needs an access key of 3+ and a secret key of 8+ characters"
  MINIO_ACCESS_KEY="${access}"
  MINIO_SECRET_KEY="${secret}"
  (
    umask 077
    printf 'MINIO_ENDPOINT=%s\nMINIO_BUCKET=%s\nMINIO_ACCESS_KEY=%s\nMINIO_SECRET_KEY=%s\n' \
      "${MINIO_ENDPOINT_URL}" "${MINIO_BUCKET}" "${access}" "${secret}" >"${file}"
  )
}

# Demo CA and MinIO server certificate. Elasticsearch trusts the CA, so an
# existing cluster's certificate is reused rather than replaced.
helm_ensure_minio_certs() {
  local dir="${HELM_GEN_CERTS_DIR}" pem
  helm_gen_dirs
  if [[ -s "${dir}/minio-ca.crt" && -s "${dir}/minio.crt" && -s "${dir}/minio.key" ]]; then
    return 0
  fi
  pem="$(helm_secret_value "${MINIO_NS}" minio-tls ca.crt)"
  if [[ "${pem}" == *BEGIN* ]]; then
    log "Restoring MinIO certificates from the running cluster into generated/helm/certs/…"
    (
      umask 077
      printf '%s\n' "${pem}" >"${dir}/minio-ca.crt"
      helm_secret_value "${MINIO_NS}" minio-tls public.crt >"${dir}/minio.crt"
      helm_secret_value "${MINIO_NS}" minio-tls private.key >"${dir}/minio.key"
    )
    [[ -s "${dir}/minio.crt" && -s "${dir}/minio.key" ]] ||
      die "Could not restore the MinIO certificate from secret ${MINIO_NS}/minio-tls"
    return 0
  fi

  log "Generating demo CA and MinIO HTTPS certificate into generated/helm/certs/…"
  (
    umask 077
    openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
      -keyout "${dir}/minio-ca.key" -out "${dir}/minio-ca.crt" \
      -subj "/CN=MinIO-Demo-CA/O=ECK-Helm" 2>/dev/null
    openssl req -newkey rsa:2048 -nodes \
      -keyout "${dir}/minio.key" -out "${dir}/minio.csr" \
      -subj "/CN=minio.${MINIO_NS}.svc.cluster.local/O=ECK-Helm" 2>/dev/null
    cat >"${dir}/minio-ext.cnf" <<EOF
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth, clientAuth
subjectAltName = @alt_names

[alt_names]
DNS.1 = minio
DNS.2 = minio.${MINIO_NS}
DNS.3 = minio.${MINIO_NS}.svc
DNS.4 = minio.${MINIO_NS}.svc.cluster.local
DNS.5 = localhost
IP.1 = 127.0.0.1
EOF
    openssl x509 -req -days 365 -in "${dir}/minio.csr" \
      -CA "${dir}/minio-ca.crt" -CAkey "${dir}/minio-ca.key" -CAcreateserial \
      -out "${dir}/minio.crt" -extfile "${dir}/minio-ext.cnf" 2>/dev/null
  )
  [[ -s "${dir}/minio.crt" ]] || die "openssl did not produce the MinIO certificate"
  ok "Demo CA and MinIO certificate created"
}

# Password of the search_demo Elasticsearch user (file realm, owned by the
# eck-stack release). The running cluster's password wins over a new one.
helm_ensure_app_password() {
  local file="${HELM_GEN_DIR}/search_demo_es_password" password=""
  helm_gen_dirs
  if [[ -s "${file}" ]]; then
    APP_ES_PASSWORD="$(<"${file}")"
    return 0
  fi
  password="$(helm_secret_value "${STACK_NS}" search-demo-es-user password)"
  if [[ -z "${password}" ]]; then
    password="$(helm_random_token 24)"
  fi
  (
    umask 077
    printf '%s' "${password}" >"${file}"
  )
  APP_ES_PASSWORD="${password}"
}

# ── Elasticsearch and Kibana through ingress ─────────────────────────────────

HELM_ES_PASSWORD_CACHE=""

helm_es_password() {
  if [[ -z "${HELM_ES_PASSWORD_CACHE}" ]]; then
    HELM_ES_PASSWORD_CACHE="$(helm_secret_value "${STACK_NS}" "${ES_NAME}-es-elastic-user" elastic)"
  fi
  printf '%s' "${HELM_ES_PASSWORD_CACHE}"
}

# common.sh's es_api / kb_api call this; never fall back to the GitOps path's
# generated/es_pass.
get_es_pass() {
  helm_es_password
}

# es <METHOD> <path> [json body]: Elasticsearch API through ingress.
es() {
  local method="$1" path="$2" body="${3:-}" password
  password="$(helm_es_password)"
  [[ -n "${password}" ]] || die "Secret ${STACK_NS}/${ES_NAME}-es-elastic-user not found — is the stack installed?"
  local args=(-sk --connect-timeout 5 --max-time "${ES_API_TIMEOUT:-120}"
    -u "elastic:${password}" -X "${method}" -H "Content-Type: application/json")
  if [[ -n "${body}" ]]; then
    args+=(-d "${body}")
  fi
  curl "${args[@]}" "${ES_URL}${path}"
}

# kb <METHOD> <path> [json body]: Kibana API through ingress.
kb() {
  local method="$1" path="$2" body="${3:-}" password
  password="$(helm_es_password)"
  local args=(-sk --connect-timeout 5 --max-time "${KB_API_TIMEOUT:-60}"
    -u "elastic:${password}" -X "${method}" -H "Content-Type: application/json" -H "kbn-xsrf: true")
  if [[ -n "${body}" ]]; then
    args+=(-d "${body}")
  fi
  curl "${args[@]}" "${KB_URL}${path}"
}

# es_must <label> <METHOD> <path> [body]: run a request, fail on an error payload.
es_must() {
  local label="$1" method="$2" path="$3" body="${4:-}" resp
  resp="$(es "${method}" "${path}" "${body}")" || die "${label}: request failed"
  if ! printf '%s' "${resp}" | jq -e 'type == "object" and (has("error") | not)' >/dev/null 2>&1; then
    die "${label}: $(printf '%s' "${resp}" | head -c 600)"
  fi
  printf '%s' "${resp}"
}

# Version the Elasticsearch resource should run: an explicit HELM_ES_VERSION,
# else what the eck-stack release already asks for, else the catalog baseline.
# Rerunning a stage therefore never moves a live cluster to another version.
helm_desired_es_version() {
  local version="${HELM_ES_VERSION:-}"
  if [[ -z "${version}" ]]; then
    version="$(helm_release_value "${STACK_RELEASE}" "${STACK_NS}" '."eck-elasticsearch".version')"
  fi
  if [[ -z "${version}" ]]; then
    version="$(catalog_baseline)"
  fi
  printf '%s' "${version}"
}

helm_desired_kb_version() {
  local version="${HELM_KB_VERSION:-}"
  if [[ -z "${version}" && -z "${HELM_ES_VERSION:-}" ]]; then
    version="$(helm_release_value "${STACK_RELEASE}" "${STACK_NS}" '."eck-kibana".version')"
  fi
  if [[ -z "${version}" ]]; then
    version="$(helm_desired_es_version)"
  fi
  printf '%s' "${version}"
}

# helm_fmt_duration <seconds>: "4m07s"
helm_fmt_duration() {
  local total="${1:-0}"
  printf '%dm%02ds' "$((total / 60))" "$((total % 60))"
}
