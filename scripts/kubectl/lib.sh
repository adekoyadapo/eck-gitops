#!/usr/bin/env bash
# Shared setup for the kubectl path (see docs/kubectl/README.md and docs/flow/CONTRACT.md).
#
# Source this file from a scripts/kubectl/*.sh stage. It reuses the GitOps path's
# helpers (log/ok/warn/die, retry, detect_host_ip, catalog_*) and
# then points everything at the kubectl path's own cluster and state directory:
#
#   cluster  eck-kubectl            kube context  k3d-eck-kubectl
#   state    generated/kubectl/     events        generated/flow/events.jsonl
#
# Every kubectl call goes through kctl, which always passes the kubectl path's
# context. Nothing here reads or changes the current kube context.
# shellcheck disable=SC2034

KUBECTL_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "${KUBECTL_LIB_DIR}/../common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${KUBECTL_LIB_DIR}/../lib/flow_events.sh"

# ── Fixed names (docs/flow/CONTRACT.md) ──────────────────────────────────────

# common.sh resolves the GitOps cluster name from .env / generated/runtime.env.
# It is exported so stage scripts started by up.sh (which inherit the kubectl
# path's CLUSTER_NAME below) still know which cluster the GitOps path uses.
if [[ -z "${GITOPS_CLUSTER_NAME:-}" ]]; then
  GITOPS_CLUSTER_NAME="${CLUSTER_NAME:-eck-gitops}"
  if [[ "${GITOPS_CLUSTER_NAME}" == "eck-kubectl" ]]; then
    GITOPS_CLUSTER_NAME="eck-gitops"
  fi
fi

CLUSTER_NAME="eck-kubectl"
KUBECONTEXT="k3d-${CLUSTER_NAME}"
export CLUSTER_NAME KUBECONTEXT GITOPS_CLUSTER_NAME

INGRESS_NS="ingress-nginx"
OPERATOR_NS="elastic-system"
# Service of the operator's admission webhook, as named by the upstream
# operator.yaml (the Helm chart calls it elastic-operator-webhook).
OPERATOR_WEBHOOK_SERVICE="elastic-webhook-server"
STACK_NS="elastic-stack"
MINIO_NS="minio"
APP_NS="search-demo"
ES_NAME="es01"
KB_NAME="kb01"
ES_MASTER_COUNT=3
ES_DATA_COUNT=3

# ── Version pins (defaults; recorded in the kubectl section of .env.example) ──

KUBECTL_ECK_VERSION_DEFAULT="3.6.0"
KUBECTL_INGRESS_NGINX_VERSION_DEFAULT="1.15.1"
KUBECTL_ECK_VERSION="${KUBECTL_ECK_VERSION:-${KUBECTL_ECK_VERSION_DEFAULT}}"
KUBECTL_INGRESS_NGINX_VERSION="${KUBECTL_INGRESS_NGINX_VERSION:-${KUBECTL_INGRESS_NGINX_VERSION_DEFAULT}}"
ECK_MANIFEST_BASE_URL="https://download.elastic.co/downloads/eck/${KUBECTL_ECK_VERSION}"
INGRESS_NGINX_MANIFEST_URL="https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v${KUBECTL_INGRESS_NGINX_VERSION}/deploy/static/provider/cloud/deploy.yaml"

# ── Paths ────────────────────────────────────────────────────────────────────

KUBECTL_DIR="${REPO_ROOT}/kubectl"
KUBECTL_MANIFESTS_DIR="${KUBECTL_DIR}/manifests"
KUBECTL_GEN_DIR="${REPO_ROOT}/generated/kubectl"
KUBECTL_GEN_MANIFESTS_DIR="${KUBECTL_GEN_DIR}/manifests"
KUBECTL_GEN_CERTS_DIR="${KUBECTL_GEN_DIR}/certs"
KUBECTL_GEN_VENDOR_DIR="${KUBECTL_GEN_DIR}/vendor"
KUBECTL_APPLIED_DIR="${KUBECTL_GEN_DIR}/applied"
KUBECTL_APPLIED_LOG="${KUBECTL_GEN_DIR}/applied.tsv"

# ── Runtime environment (written by scripts/kubectl/preflight.sh) ───────────────

# common.sh may have loaded the GitOps path's generated/runtime.env; the kubectl
# path's own file wins, and the URLs are always derived from the host IP.
if [[ -f "${KUBECTL_GEN_DIR}/runtime.env" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "${KUBECTL_GEN_DIR}/runtime.env"
  set +a
  CLUSTER_NAME="eck-kubectl"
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
KUBECTL_SLM_POLICY="${KUBECTL_SLM_POLICY:-eck-kubectl-critical}"

APP_IMAGE="${APP_IMAGE:-search-demo:local}"
APP_ES_USER="${APP_ES_USER:-search_demo}"
APP_ES_ROLE="search_demo_app"
APP_ORDERS_ALIAS="${APP_ORDERS_ALIAS:-orders}"
APP_ORDERS_WRITE_INDEX="${APP_ORDERS_WRITE_INDEX:-orders-000001}"
APP_LOGS_DATA_STREAM="${APP_LOGS_DATA_STREAM:-logs-search-demo}"

# ── kubectl wrapper, manifests, secrets ──────────────────────────────────────

# kctl is defined by common.sh and reads KUBECONTEXT at call time, so every
# kubectl call of this path names the context k3d-eck-kubectl.

# kc_run <kubectl args ...>: print the command the way you would type it, then
# run it against the kubectl path's cluster.
kc_run() {
  local shown="$*"
  shown="${shown//${REPO_ROOT}\//}"
  log "  kubectl --context ${KUBECONTEXT} ${shown}"
  kctl "$@"
}

kc_cluster_exists() {
  k3d cluster get "${CLUSTER_NAME}" >/dev/null 2>&1
}

kc_require_cluster() {
  kc_cluster_exists || die "k3d cluster '${CLUSTER_NAME}' does not exist — run: make kubectl-cluster"
  kctl get --raw /readyz >/dev/null 2>&1 ||
    die "Kubernetes API for context '${KUBECONTEXT}' is not reachable — run: make kubectl-cluster"
}

# kc_fetch_manifest <url> <file name>
# Prints the path of a pinned upstream manifest, downloading it once into
# generated/kubectl/vendor/ so later runs apply the same file without network.
kc_fetch_manifest() {
  local url="$1" file="${KUBECTL_GEN_VENDOR_DIR}/$2" tmp
  if [[ ! -s "${file}" ]]; then
    mkdir -p "${KUBECTL_GEN_VENDOR_DIR}"
    log "Downloading ${url}…" >&2
    tmp="$(mktemp "${file}.XXXXXX")"
    if ! curl -fsSL --retry 3 --connect-timeout 10 --max-time 180 "${url}" -o "${tmp}"; then
      rm -f "${tmp}"
      die "Could not download ${url}"
    fi
    if ! grep -q '^kind:' "${tmp}"; then
      rm -f "${tmp}"
      die "${url} did not return a Kubernetes manifest"
    fi
    mv "${tmp}" "${file}"
  fi
  printf '%s' "${file}"
}

# kc_render <component> [KEY=value ...]
# Copies kubectl/manifests/<component>/*.yaml to
# generated/kubectl/manifests/<component>/ with every ${KEY} placeholder filled
# in, and prints that directory. Fails when a placeholder is left over. The
# rendered files are what `kubectl apply -f` gets; they hold no credentials.
kc_render() {
  local component="$1"
  shift
  local src="${KUBECTL_MANIFESTS_DIR}/${component}" out="${KUBECTL_GEN_MANIFESTS_DIR}/${component}"
  [[ -d "${src}" ]] || die "No manifests at ${src#"${REPO_ROOT}"/}"
  rm -rf "${out}"
  mkdir -p "${out}"
  python3 "${KUBECTL_LIB_DIR}/render.py" "${src}" "${out}" "$@" >&2 ||
    die "Could not render the ${component} manifests"
  printf '%s' "${out}"
}

# kc_patch_manifest <file> <json merge patch>
# Changes a rendered manifest on disk with `kubectl patch --local`: nothing is
# sent to the cluster. Used for one-off changes (another image, a fault for a
# scenario) so that they are part of the file that is applied, and go away
# when the previous file is applied again.
kc_patch_manifest() {
  local file="$1" patch="$2" tmp
  tmp="$(mktemp "${file}.XXXXXX")"
  if ! kubectl patch --local -f "${file}" --type merge -p "${patch}" -o yaml >"${tmp}"; then
    rm -f "${tmp}"
    die "Could not patch ${file#"${REPO_ROOT}"/}"
  fi
  mv "${tmp}" "${file}"
}

# kc_apply_secret <namespace> <name> <kubectl create secret args ...>
# Creates or updates a Secret without writing it into a manifest file:
#   kubectl create secret ... --dry-run=client -o yaml | kubectl apply -f -
# Pass values with --from-file=key=<(printf ...) so they stay out of the
# process list.
kc_apply_secret() {
  local namespace="$1" name="$2"
  shift 2
  kctl -n "${namespace}" create secret generic "${name}" "$@" --dry-run=client -o yaml |
    kctl apply -f - >/dev/null || die "Could not apply Secret ${namespace}/${name}"
}

# kc_sha256 <text ...>: fingerprint used in pod annotations to roll a pod when
# a Secret it reads has changed.
kc_sha256() {
  printf '%s' "$*" | openssl dgst -sha256 | awk '{print $NF}'
}

# kc_service_ready <namespace> <service>: true once the Service has a ready endpoint.
kc_service_ready() {
  local ready
  ready="$(kctl -n "$1" get endpointslices -l "kubernetes.io/service-name=$2" \
    -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}{"\n"}{end}' 2>/dev/null || true)"
  [[ "${ready}" == *true* ]]
}

# ── Step results for the flow events ─────────────────────────────────────────

# kc_step_detail <text>: print the stage's one-line result and hand it to
# scripts/kubectl/up.sh, which attaches it to the step.end event.
kc_step_detail() {
  ok "$*"
  kc_step_detail_quiet "$*"
}

# Same, without printing (for stages whose output already says it).
kc_step_detail_quiet() {
  if [[ -n "${KUBECTL_STEP_DETAIL_FILE:-}" ]]; then
    printf '%s\n' "$*" >"${KUBECTL_STEP_DETAIL_FILE}" 2>/dev/null || true
  fi
}

# ── Generated secrets (kept under generated/kubectl, never committed) ───────────

kc_gen_dirs() {
  mkdir -p "${KUBECTL_GEN_DIR}" "${KUBECTL_GEN_MANIFESTS_DIR}" "${KUBECTL_GEN_CERTS_DIR}" \
    "${KUBECTL_GEN_VENDOR_DIR}" "${KUBECTL_APPLIED_DIR}"
  chmod 700 "${KUBECTL_GEN_DIR}" "${KUBECTL_GEN_CERTS_DIR}" 2>/dev/null || true
}

kc_random_token() {
  local length="${1:-24}"
  openssl rand -base64 48 | tr -d '/+=\n' | cut -c "1-${length}"
}

# kc_secret_value <namespace> <secret> <key>: decoded value, empty when absent.
kc_secret_value() {
  local namespace="$1" name="$2" key="$3" encoded=""
  encoded="$(kctl -n "${namespace}" get secret "${name}" \
    -o "go-template={{ index .data \"${key}\" }}" 2>/dev/null || true)"
  if [[ -n "${encoded}" && "${encoded}" != "<no value>" ]]; then
    printf '%s' "${encoded}" | base64 -d
  fi
}

# MinIO root credentials: .env values when they are real, otherwise whatever the
# running cluster already uses, otherwise freshly generated ones.
kc_ensure_minio_credentials() {
  local file="${KUBECTL_GEN_DIR}/minio-credentials.env" access="" secret=""
  kc_gen_dirs
  if [[ -n "${MINIO_ACCESS_KEY:-}" && "${MINIO_ACCESS_KEY}" != replace-with-* &&
    -n "${MINIO_SECRET_KEY:-}" && "${MINIO_SECRET_KEY}" != replace-with-* ]]; then
    access="${MINIO_ACCESS_KEY}"
    secret="${MINIO_SECRET_KEY}"
  elif [[ -f "${file}" ]]; then
    access="$(sed -n 's/^MINIO_ACCESS_KEY=//p' "${file}")"
    secret="$(sed -n 's/^MINIO_SECRET_KEY=//p' "${file}")"
  fi
  if [[ -z "${access}" || -z "${secret}" ]]; then
    access="$(kc_secret_value "${MINIO_NS}" minio-credentials MINIO_ROOT_USER)"
    secret="$(kc_secret_value "${MINIO_NS}" minio-credentials MINIO_ROOT_PASSWORD)"
  fi
  if [[ -z "${access}" || -z "${secret}" ]]; then
    access="eckkubectl$(kc_random_token 8)"
    secret="$(kc_random_token 32)"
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
kc_ensure_minio_certs() {
  local dir="${KUBECTL_GEN_CERTS_DIR}" pem
  kc_gen_dirs
  if [[ -s "${dir}/minio-ca.crt" && -s "${dir}/minio.crt" && -s "${dir}/minio.key" ]]; then
    return 0
  fi
  pem="$(kc_secret_value "${MINIO_NS}" minio-tls ca.crt)"
  if [[ "${pem}" == *BEGIN* ]]; then
    log "Restoring MinIO certificates from the running cluster into generated/kubectl/certs/…"
    (
      umask 077
      printf '%s\n' "${pem}" >"${dir}/minio-ca.crt"
      kc_secret_value "${MINIO_NS}" minio-tls public.crt >"${dir}/minio.crt"
      kc_secret_value "${MINIO_NS}" minio-tls private.key >"${dir}/minio.key"
    )
    [[ -s "${dir}/minio.crt" && -s "${dir}/minio.key" ]] ||
      die "Could not restore the MinIO certificate from secret ${MINIO_NS}/minio-tls"
    return 0
  fi

  log "Generating demo CA and MinIO HTTPS certificate into generated/kubectl/certs/…"
  (
    umask 077
    openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
      -keyout "${dir}/minio-ca.key" -out "${dir}/minio-ca.crt" \
      -subj "/CN=MinIO-Demo-CA/O=ECK-Kubectl" 2>/dev/null
    openssl req -newkey rsa:2048 -nodes \
      -keyout "${dir}/minio.key" -out "${dir}/minio.csr" \
      -subj "/CN=minio.${MINIO_NS}.svc.cluster.local/O=ECK-Kubectl" 2>/dev/null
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

# Password of the search_demo Elasticsearch user (file realm, Secret
# search-demo-es-user). The running cluster's password wins over a new one.
kc_ensure_app_password() {
  local file="${KUBECTL_GEN_DIR}/search_demo_es_password" password=""
  kc_gen_dirs
  if [[ -s "${file}" ]]; then
    APP_ES_PASSWORD="$(<"${file}")"
    return 0
  fi
  password="$(kc_secret_value "${STACK_NS}" search-demo-es-user password)"
  if [[ -z "${password}" ]]; then
    password="$(kc_random_token 24)"
  fi
  (
    umask 077
    printf '%s' "${password}" >"${file}"
  )
  APP_ES_PASSWORD="${password}"
}

# ── Elasticsearch and Kibana through ingress ─────────────────────────────────

# Read from the cluster on every call: the operator issues a new password when
# the stack is reinstalled (make kubectl-rollback-restore).
kc_es_password() {
  kc_secret_value "${STACK_NS}" "${ES_NAME}-es-elastic-user" elastic
}

# kc_curl_auth <password>: a curl config line with the elastic user's
# credentials, for `curl --config <(kc_curl_auth ...)`. Keeps the password
# out of the process list, where `curl -u` would put it.
kc_curl_auth() {
  local password="$1"
  password="${password//\\/\\\\}"
  password="${password//\"/\\\"}"
  printf 'user = "elastic:%s"\n' "${password}"
}

# common.sh's es_api / kb_api call this; never fall back to the GitOps path's
# generated/es_pass.
get_es_pass() {
  kc_es_password
}

# es <METHOD> <path> [json body]: Elasticsearch API through ingress.
es() {
  local method="$1" path="$2" body="${3:-}" password
  password="$(kc_es_password)"
  [[ -n "${password}" ]] || die "Secret ${STACK_NS}/${ES_NAME}-es-elastic-user not found — is the stack installed?"
  local args=(-sk --connect-timeout 5 --max-time "${ES_API_TIMEOUT:-120}"
    -X "${method}" -H "Content-Type: application/json")
  if [[ -n "${body}" ]]; then
    args+=(-d "${body}")
  fi
  curl --config <(kc_curl_auth "${password}") "${args[@]}" "${ES_URL}${path}"
}

# kb <METHOD> <path> [json body]: Kibana API through ingress.
kb() {
  local method="$1" path="$2" body="${3:-}" password
  password="$(kc_es_password)"
  [[ -n "${password}" ]] || die "Secret ${STACK_NS}/${ES_NAME}-es-elastic-user not found — is the stack installed?"
  local args=(-sk --connect-timeout 5 --max-time "${KB_API_TIMEOUT:-60}"
    -X "${method}" -H "Content-Type: application/json" -H "kbn-xsrf: true")
  if [[ -n "${body}" ]]; then
    args+=(-d "${body}")
  fi
  curl --config <(kc_curl_auth "${password}") "${args[@]}" "${KB_URL}${path}"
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

# Version the Elasticsearch resource should run: an explicit KUBECTL_ES_VERSION,
# else what the live resource already asks for, else the catalog baseline.
# Rerunning a stage therefore never moves a live cluster to another version.
kc_desired_es_version() {
  local version="${KUBECTL_ES_VERSION:-}"
  if [[ -z "${version}" ]]; then
    version="$(kc_live_es_version)"
  fi
  if [[ -z "${version}" ]]; then
    version="$(catalog_baseline)"
  fi
  printf '%s' "${version}"
}

kc_desired_kb_version() {
  local version="${KUBECTL_KB_VERSION:-}"
  if [[ -z "${version}" && -z "${KUBECTL_ES_VERSION:-}" ]]; then
    version="$(kc_live_kb_version)"
  fi
  if [[ -z "${version}" ]]; then
    version="$(kc_desired_es_version)"
  fi
  printf '%s' "${version}"
}

# kc_fmt_duration <seconds>: "4m07s"
kc_fmt_duration() {
  local total="${1:-0}"
  printf '%dm%02ds' "$((total / 60))" "$((total % 60))"
}

# kc_version_cmp <a> <b>: prints -1, 0 or 1 comparing x.y.z numerically.
# A suffix such as -SNAPSHOT is ignored.
kc_version_cmp() {
  local a="${1%%-*}" b="${2%%-*}" i x y
  local IFS=.
  # shellcheck disable=SC2206
  local pa=(${a}) pb=(${b})
  for i in 0 1 2; do
    x="${pa[i]:-0}"
    y="${pb[i]:-0}"
    [[ "${x}" =~ ^[0-9]+$ ]] || x=0
    [[ "${y}" =~ ^[0-9]+$ ]] || y=0
    if ((10#${x} > 10#${y})); then
      echo 1
      return 0
    fi
    if ((10#${x} < 10#${y})); then
      echo -1
      return 0
    fi
  done
  echo 0
}

# ── Lifecycle state (generated/kubectl) ─────────────────────────────────────────
#
#   upgrade.env          the upgrade being run, or the last one: versions,
#                        snapshot, revisions, how the app was handled
#   applied/, applied.tsv  every set of stack manifests that was applied
#   rollback_point.env   the last revision seen healthy
#   good_revisions.tsv   every revision seen healthy (revision, versions, time)
#   runs/<run id>/       what each run recorded: document counts, app stats,
#                        the operator's status while rolling, the history

KUBECTL_RUNS_DIR="${KUBECTL_GEN_DIR}/runs"
KUBECTL_UPGRADE_STATE="${KUBECTL_GEN_DIR}/upgrade.env"
KUBECTL_ROLLBACK_POINT="${KUBECTL_GEN_DIR}/rollback_point.env"
KUBECTL_GOOD_REVISIONS="${KUBECTL_GEN_DIR}/good_revisions.tsv"

# Directory for the files of the current run. The step runner exports
# KUBECTL_RUN_DIR; a step run by hand writes to runs/manual.
kc_run_dir() {
  local dir="${KUBECTL_RUN_DIR:-${KUBECTL_RUNS_DIR}/manual}"
  mkdir -p "${dir}"
  printf '%s' "${dir}"
}

# kc_state_get <file> <KEY>: value of KEY, empty when the file or key is missing.
kc_state_get() {
  [[ -f "$1" ]] || return 0
  sed -n "s/^$2=//p" "$1" | tail -n 1
}

# kc_state_set <file> <KEY> <value>
kc_state_set() {
  local file="$1" key="$2" value="$3" tmp
  mkdir -p "$(dirname "${file}")"
  tmp="$(mktemp "${file}.XXXXXX")"
  if [[ -f "${file}" ]]; then
    grep -v "^${key}=" "${file}" >"${tmp}" || true
  fi
  printf '%s=%s\n' "${key}" "${value}" >>"${tmp}"
  mv "${tmp}" "${file}"
}

# kc_die_detail <message>: record the message as the step result, then fail.
kc_die_detail() {
  kc_step_detail_quiet "$*"
  die "$*"
}

# kc_note <detail> [key=value ...]: add a note to the running flow step.
# Only inside a run started by the step runner; a stage run by hand just logs.
kc_note() {
  local detail="$1"
  shift
  if [[ -n "${KUBECTL_FLOW_STEP:-}" && -n "${FLOW_RUN_ID:-}" ]]; then
    flow_note "${KUBECTL_FLOW_STEP}" "${detail}" "$@"
  fi
}

# ── Elasticsearch facts used by the upgrade, rollback and scenario steps ─────

# kc_es_nodes: one "name version" line per node that has joined the cluster.
kc_es_nodes() {
  es GET "/_nodes/_all/none" 2>/dev/null |
    jq -r '.nodes // {} | to_entries | map(.value) | sort_by(.name) | .[] | "\(.name) \(.version)"' 2>/dev/null || true
}

# kc_es_versions: the distinct versions of the joined nodes, oldest first.
kc_es_versions() {
  local versions="" version lowest
  versions="$(kc_es_nodes | awk '{print $2}' | sort -u)"
  # Oldest first without relying on sort -V.
  while [[ -n "${versions}" ]]; do
    lowest=""
    while IFS= read -r version; do
      if [[ -z "${lowest}" || "$(kc_version_cmp "${version}" "${lowest}")" == "-1" ]]; then
        lowest="${version}"
      fi
    done <<<"${versions}"
    printf '%s\n' "${lowest}"
    versions="$(printf '%s\n' "${versions}" | grep -vx "${lowest}" || true)"
  done
}

# kc_es_nodes_table: the node table shown before and after an upgrade.
kc_es_nodes_table() {
  es GET "/_cat/nodes?v&h=name,node.role,master,version&s=name" 2>/dev/null || true
}

# What the demo workload owns: the orders indices and the logs data stream.
# The same patterns select what a snapshot takes (scripts/kubectl/snapshot.sh).
KUBECTL_WORKLOAD_INDICES="${KUBECTL_WORKLOAD_INDICES:-logs-*,orders-*}"

# kc_user_doc_counts: JSON array [{index, docs}] of the workload's indices,
# data stream backing indices included.
#
# ILM shrinks each orders index a few minutes after rollover: orders-000002
# becomes shrink-<id>-orders-000002 and keeps the old name as an alias. The
# documents are the same, so the counts are keyed by the original name; while
# both exist during the shrink, the larger count is the index's count.
kc_user_doc_counts() {
  es POST "/_refresh" >/dev/null 2>&1 || true
  es GET "/_cat/indices/${KUBECTL_WORKLOAD_INDICES}?format=json&h=index,docs.count&expand_wildcards=all" |
    jq -c 'if type != "array" then [] else . end
      | [.[] | {index: (.index | sub("^shrink-[a-z0-9]+-"; "")), docs: ((.["docs.count"] // "0") | tonumber)}]
      | group_by(.index) | map({index: .[0].index, docs: (map(.docs) | max)}) | sort_by(.index)'
}

# kc_doc_totals <counts json>: "orders 7065, logs 7146"
kc_doc_totals() {
  printf '%s' "$1" | jq -r '
    ([.[] | select(.index | startswith("orders-")) | .docs] | add // 0) as $orders
    | ([.[] | select(.index | startswith(".ds-logs-") or startswith("logs-")) | .docs] | add // 0) as $logs
    | "orders \($orders), logs \($logs)"'
}

# kc_compare_doc_counts <baseline file> <current file> <exact|at-least>
# Prints one line per index and returns non-zero when documents are missing.
kc_compare_doc_counts() {
  local baseline="$1" current="$2" mode="${3:-at-least}"
  jq -rn --slurpfile b "${baseline}" --slurpfile c "${current}" --arg mode "${mode}" '
    ($c[0] | map({key: .index, value: .docs}) | from_entries) as $now
    | [ $b[0][] | . as $row | ($now[$row.index]) as $have
        | if $have == null then "MISSING \($row.index): baseline \($row.docs), index not found"
          elif $have < $row.docs then "LOST \($row.index): baseline \($row.docs), now \($have)"
          elif $mode == "exact" and $have != $row.docs then "DIFF \($row.index): baseline \($row.docs), now \($have)"
          else "OK \($row.index): baseline \($row.docs), now \($have)" end ] | .[]' >"${current}.compare"
  cat "${current}.compare"
  ! grep -q -E '^(MISSING|LOST|DIFF) ' "${current}.compare"
}

# ── search-demo facts ────────────────────────────────────────────────────────

# kc_app_replicas: replicas the search-demo Deployment asks for, empty when absent.
kc_app_replicas() {
  kctl -n "${APP_NS}" get deployment search-demo -o jsonpath='{.spec.replicas}' 2>/dev/null || true
}

# kc_app_traffic_mode: the mode in the search-app-traffic ConfigMap (what the
# cluster was told), empty when the app is not installed.
kc_app_traffic_mode() {
  kctl -n "${APP_NS}" get configmap search-app-traffic -o jsonpath='{.data.mode}' 2>/dev/null |
    sed -n 's/^mode:[[:space:]]*//p' | head -n 1 | tr -d '[:space:]' || true
}

# kc_app_stats: the app's /stats JSON through ingress, empty when unreachable.
kc_app_stats() {
  curl -s --connect-timeout 5 --max-time 15 "${APP_URL}/stats" 2>/dev/null |
    jq -c 'select(type == "object" and has("totals"))' 2>/dev/null || true
}

# kc_app_mode: traffic mode the running app reports, empty when unreachable.
kc_app_mode() {
  curl -s --connect-timeout 5 --max-time 10 "${APP_URL}/mode" 2>/dev/null | jq -r '.mode // empty' 2>/dev/null || true
}

# ── Applied manifests: the history of the stack ──────────────────────────────
#
# Helm keeps every revision of a release in the cluster. kubectl keeps nothing:
# after `kubectl apply` only the live objects exist. So the kubectl path keeps
# the history itself, on disk:
#
#   generated/kubectl/applied/<NNN>/   the manifests of revision NNN, exactly as applied
#   generated/kubectl/applied.tsv      one line per revision: when, result, versions, why
#
# A rollback is `kubectl apply -f generated/kubectl/applied/<NNN>/`.

# kc_revision_dir <revision>: directory that holds the manifests of a revision.
kc_revision_dir() {
  printf '%s/%03d' "${KUBECTL_APPLIED_DIR}" "$((10#${1}))"
}

# kc_revision_meta <revision> <KEY>: ES_VERSION, KB_VERSION (empty when Kibana
# was left out), ES_IMAGE, KB_IMAGE, DESCRIPTION, APPLIED_AT.
kc_revision_meta() {
  kc_state_get "$(kc_revision_dir "$1")/meta.env" "$2"
}

# kc_revision_exists <revision>: true when its manifests are still on disk.
kc_revision_exists() {
  [[ "$1" =~ ^[0-9]+$ ]] && [[ -f "$(kc_revision_dir "$1")/meta.env" ]]
}

# kc_stack_revision: number of the revision applied last, empty when the
# Elasticsearch resource does not exist (nothing installed).
kc_stack_revision() {
  kctl -n "${STACK_NS}" get elasticsearch "${ES_NAME}" -o name >/dev/null 2>&1 || return 0
  awk -F'\t' '$3 == "applied" {r = $1} END {if (r != "") print r}' "${KUBECTL_APPLIED_LOG}" 2>/dev/null || true
}

# kc_record_revision <applied|rejected> <manifest dir> <description>
#                    <es version> <kb version or ""> [es image] [kb image] [note]
# Saves the manifests as the next revision and prints its number. "rejected"
# is an apply the API server refused; it is kept so the history shows it.
kc_record_revision() {
  local result="$1" src="$2" description="$3" es_version="$4" kb_version="${5:-}"
  local es_image="${6:-}" kb_image="${7:-}" note="${8:-}"
  local revision dir now es_col kb_col
  kc_gen_dirs
  revision="$(awk -F'\t' 'END {print $1 + 1}' "${KUBECTL_APPLIED_LOG}" 2>/dev/null || echo 1)"
  [[ "${revision}" =~ ^[0-9]+$ ]] || revision=1
  dir="$(kc_revision_dir "${revision}")"
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  rm -rf "${dir}"
  mkdir -p "${dir}"
  cp "${src}"/*.yaml "${dir}/"
  {
    printf 'REVISION=%s\n' "${revision}"
    printf 'RESULT=%s\n' "${result}"
    printf 'ES_VERSION=%s\n' "${es_version}"
    printf 'KB_VERSION=%s\n' "${kb_version}"
    printf 'ES_IMAGE=%s\n' "${es_image}"
    printf 'KB_IMAGE=%s\n' "${kb_image}"
    printf 'NOTE=%s\n' "${note}"
    printf 'DESCRIPTION=%s\n' "${description}"
    printf 'APPLIED_AT=%s\n' "${now}"
  } >"${dir}/meta.env"
  es_col="${es_version}${es_image:+ (image :${es_image##*:})}"
  kb_col="${kb_version:-left out}${kb_image:+ (image :${kb_image##*:})}${note:+ (${note})}"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "${revision}" "${now}" "${result}" "${es_col}" "${kb_col}" "${description}" >>"${KUBECTL_APPLIED_LOG}"
  printf '%s' "${revision}"
}

# kc_record_removal <description>: the stack was deleted. The history keeps a
# line for it; the earlier revisions can no longer be rolled back to, because
# their data volumes are gone.
kc_record_removal() {
  local revision
  kc_gen_dirs
  revision="$(awk -F'\t' 'END {print $1 + 1}' "${KUBECTL_APPLIED_LOG}" 2>/dev/null || echo 1)"
  [[ "${revision}" =~ ^[0-9]+$ ]] || revision=1
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "${revision}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" removed "-" "-" "$1" >>"${KUBECTL_APPLIED_LOG}"
  kc_forget_rollback_points
}

# kc_live_es_version / kc_live_kb_version: spec.version the live resources ask
# for, empty when the resource does not exist.
kc_live_es_version() {
  kctl -n "${STACK_NS}" get elasticsearch "${ES_NAME}" -o jsonpath='{.spec.version}' 2>/dev/null || true
}

kc_live_kb_version() {
  kctl -n "${STACK_NS}" get kibana "${KB_NAME}" -o jsonpath='{.spec.version}' 2>/dev/null || true
}

# kc_stack_healthy: true when es01 is Ready and green, kb01 is green, and the
# operator has seen the latest spec of both. This is what "a good revision"
# means for a rollback.
kc_stack_healthy() {
  kctl -n "${STACK_NS}" get elasticsearch "${ES_NAME}" -o json 2>/dev/null |
    jq -e '.status.phase == "Ready" and .status.health == "green"
           and (.status.observedGeneration != null and .status.observedGeneration == .metadata.generation)' >/dev/null 2>&1 || return 1
  kctl -n "${STACK_NS}" get kibana "${KB_NAME}" -o json 2>/dev/null |
    jq -e '.status.health == "green"
           and (.status.observedGeneration != null and .status.observedGeneration == .metadata.generation)' >/dev/null 2>&1
}

# kc_record_rollback_point: remember the revision applied last as one
# `make kubectl-rollback` may return to. Called only while the stack is healthy:
# just before a change is applied, and after a verification that passed.
# rollback_point.env holds the latest one, good_revisions.tsv all of them.
kc_record_rollback_point() {
  local revision es_version kb_version
  kc_stack_healthy || return 0
  revision="$(kc_stack_revision)"
  [[ -n "${revision}" ]] || return 0
  kc_gen_dirs
  es_version="$(kc_live_es_version)"
  kb_version="$(kc_live_kb_version)"
  {
    printf 'REVISION=%s\n' "${revision}"
    printf 'ES_VERSION=%s\n' "${es_version}"
    printf 'KB_VERSION=%s\n' "${kb_version}"
    printf 'RECORDED_AT=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } >"${KUBECTL_ROLLBACK_POINT}"
  if [[ "$(tail -n 1 "${KUBECTL_GOOD_REVISIONS}" 2>/dev/null | cut -f1)" != "${revision}" ]]; then
    printf '%s\t%s\t%s\t%s\n' "${revision}" "${es_version}" "${kb_version}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"${KUBECTL_GOOD_REVISIONS}"
  fi
}

# kc_forget_rollback_points: the stack was removed; there is nothing to return to.
kc_forget_rollback_points() {
  rm -f "${KUBECTL_ROLLBACK_POINT}" "${KUBECTL_GOOD_REVISIONS}"
}

# kc_stack_history [max]: the applied manifests as a table, newest last.
# RESULT is "healthy" for a revision that was seen healthy (a rollback target),
# otherwise what the apply returned: applied, rejected or removed.
kc_stack_history() {
  local max="${1:-10}" current
  if [[ ! -s "${KUBECTL_APPLIED_LOG}" ]]; then
    if kctl -n "${STACK_NS}" get elasticsearch "${ES_NAME}" -o name >/dev/null 2>&1; then
      warn "Elasticsearch ${ES_NAME} is running in the cluster, but generated/kubectl/applied.tsv is missing; make kubectl-stack-apply records a new revision"
    else
      echo "  No manifest has been applied yet (generated/kubectl/applied.tsv is empty)"
    fi
    return 0
  fi
  current="$(kc_stack_revision)"
  {
    printf 'REVISION\tAPPLIED\tRESULT\tELASTICSEARCH\tKIBANA\tDESCRIPTION\n'
    tail -n "${max}" "${KUBECTL_APPLIED_LOG}" |
      awk -F'\t' -v OFS='\t' -v good="${KUBECTL_GOOD_REVISIONS}" -v cur="${current}" '
        BEGIN { while ((getline line < good) > 0) { split(line, f, "\t"); healthy[f[1]] = 1 } }
        {
          result = $3
          if ($1 in healthy) result = "healthy"
          if ($1 == cur) result = result " (current)"
          desc = $6
          if (length(desc) > 78) desc = substr(desc, 1, 75) "..."
          print $1, substr($2, 1, 19), result, $4, $5, desc
        }'
  } | column -t -s "$(printf '\t')" | sed 's/^/  /'
}
