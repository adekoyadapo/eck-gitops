#!/usr/bin/env bash
# shellcheck disable=SC2034
set -euo pipefail

# Output styling
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
RESET='\033[0m'

log()  { echo -e "${CYAN}[$(date +%H:%M:%S)]${RESET} $*"; }
ok()   { echo -e "${GREEN}[$(date +%H:%M:%S)] ✓${RESET} $*"; }
warn() { echo -e "${YELLOW}[$(date +%H:%M:%S)] ⚠${RESET} $*"; }
die()  { echo -e "${RED}[$(date +%H:%M:%S)] ✗${RESET} $*" >&2; exit 1; }

helm_is_supported() {
  local candidate="$1" version
  [[ -n "$candidate" ]] || return 1
  if [[ "$candidate" != */* ]]; then
    command -v "$candidate" >/dev/null 2>&1 || return 1
  else
    [[ -x "$candidate" ]] || return 1
  fi
  version=$("$candidate" version --short 2>/dev/null || true)
  [[ "$version" =~ ^v[34]\. ]]
}

resolve_helm() {
  local candidate
  if [[ -n "${HELM:-}" ]]; then
    if helm_is_supported "$HELM"; then
      echo "$HELM"
      return 0
    fi
    return 1
  fi

  candidate="$(command -v helm 2>/dev/null || true)"
  if helm_is_supported "$candidate"; then
    echo "$candidate"
    return 0
  fi

  candidate="/opt/homebrew/bin/helm"
  if helm_is_supported "$candidate"; then
    echo "$candidate"
    return 0
  fi

  return 1
}

retry() {
  local attempts="$1" delay="$2"; shift 2
  local i
  for ((i = 1; i <= attempts; i++)); do
    if "$@"; then
      return 0
    fi
    if [[ $i -lt $attempts ]]; then
      warn "Attempt $i/$attempts failed, retrying in ${delay}s…"
      sleep "$delay"
    fi
  done
  die "Command failed after $attempts attempts: $*"
}

# Resolve repository root
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO_ROOT

# Load environment configuration if present (do not clobber non-empty caller overrides)
if [[ -f "${REPO_ROOT}/.env" ]]; then
  while IFS= read -r _line || [[ -n "$_line" ]]; do
    [[ "$_line" =~ ^[[:space:]]*# || -z "${_line// }" ]] && continue
    if [[ "$_line" == *=* ]]; then
      _key="${_line%%=*}"
      _key="${_key#"${_key%%[![:space:]]*}"}"
      _key="${_key%"${_key##*[![:space:]]}"}"
      if [[ "$_key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && [[ -z "${!_key:-}" ]]; then
        export "${_line?}" 2>/dev/null || true
      fi
    fi
  done < "${REPO_ROOT}/.env"
fi

if [[ -f "${REPO_ROOT}/generated/runtime.env" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "${REPO_ROOT}/generated/runtime.env"
  set +a
fi

CLUSTER_NAME="${CLUSTER_NAME:-eck-gitops}"
KUBECONTEXT="k3d-${CLUSTER_NAME}"
if [[ -z "${REPO_URL:-}" && -n "${GITHUB_REPO_URL:-}" ]]; then
  REPO_URL="${GITHUB_REPO_URL}"
fi
if [[ -z "${HELM:-}" ]]; then
  HELM="$(resolve_helm 2>/dev/null || true)"
fi
export CLUSTER_NAME KUBECONTEXT REPO_URL HELM

kctl() {
  kubectl --context "$KUBECONTEXT" "$@"
}

detect_host_ip() {
  if [[ -n "${HOST_IP:-}" ]]; then
    echo "$HOST_IP"
    return 0
  fi
  # Docker Desktop on macOS publishes k3d load-balancer ports on loopback only;
  # sslip.io hostnames must resolve to an address where :80/:443 reach ingress.
  if [[ "$(uname -s)" == "Darwin" ]]; then
    echo "127.0.0.1"
    return 0
  fi
  local ip=""
  if command -v ip &>/dev/null; then
    ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1);exit}}')
  elif command -v route &>/dev/null; then
    local iface
    iface=$(route -n get default 2>/dev/null | awk '/interface:/{print $2; exit}')
    if [[ -n "$iface" ]]; then
      ip=$(ifconfig "${iface}" 2>/dev/null | awk '/inet /{print $2; exit}')
    fi
  fi
  if [[ -z "$ip" ]] && command -v hostname &>/dev/null; then
    ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  fi
  if [[ -z "$ip" ]]; then
    ip="127.0.0.1"
  fi
  echo "$ip"
}

normalize_cluster() {
  local c="${1:-${CLUSTER:-es01}}"
  case "$c" in
    es01|es02) echo "$c" ;;
    *) die "Unsupported CLUSTER='${c}' (expected es01 or es02)" ;;
  esac
}

cluster_es_name() {
  local c
  c="$(normalize_cluster "${1:-${CLUSTER:-es01}}")"
  if [[ "$c" == "es01" ]]; then
    echo "${ES_NAME:-es01}"
  else
    echo "${ES02_NAME:-es02}"
  fi
}

cluster_es_url() {
  local c host_ip_dashed
  c="$(normalize_cluster "${1:-${CLUSTER:-es01}}")"
  host_ip_dashed="${HOST_IP_DASHED:-127-0-0-1}"
  if [[ "$c" == "es01" ]]; then
    echo "${ES_URL:-https://es01.${host_ip_dashed}.sslip.io}"
  else
    echo "${ES02_URL:-https://es02.${host_ip_dashed}.sslip.io}"
  fi
}

cluster_minio_bucket() {
  local c
  c="$(normalize_cluster "${1:-${CLUSTER:-es01}}")"
  if [[ "$c" == "es01" ]]; then
    echo "${MINIO_BUCKET:-eck-snapshots}"
  else
    echo "${MINIO_BUCKET_ES02:-eck-snapshots-es02}"
  fi
}

cluster_has_kibana() {
  local c
  c="$(normalize_cluster "${1:-${CLUSTER:-es01}}")"
  [[ "$c" == "es01" ]]
}

cluster_has_app() {
  local c
  c="$(normalize_cluster "${1:-${CLUSTER:-es01}}")"
  [[ "$c" == "es01" ]]
}

get_es_pass() {
  local name="${1:-$(cluster_es_name)}" ns="${2:-${STACK_NAMESPACE:-elastic-stack}}"
  if [[ -n "${ES_PASS:-}" && "$name" == "$(cluster_es_name)" ]]; then
    echo "$ES_PASS"
  elif [[ "$name" == "es01" && -f "${REPO_ROOT}/generated/es_pass" ]]; then
    cat "${REPO_ROOT}/generated/es_pass"
  elif [[ "$name" == "es02" && -f "${REPO_ROOT}/generated/es02_pass" ]]; then
    cat "${REPO_ROOT}/generated/es02_pass"
  else
    kctl -n "$ns" get secret "${name}-es-elastic-user" -o jsonpath='{.data.elastic}' 2>/dev/null | base64 -d || true
  fi
}

es_api() {
  local method="$1" path="$2" body="${3:-}"
  local name pass url
  name="$(cluster_es_name)"
  pass="$(get_es_pass "$name")"
  url="$(cluster_es_url)"
  local args=(-sk -u "elastic:${pass}" -X "$method" -H "Content-Type: application/json")
  [[ -n "${ES_API_CONNECT_TIMEOUT:-}" ]] && args+=(--connect-timeout "${ES_API_CONNECT_TIMEOUT}")
  [[ -n "${ES_API_MAX_TIME:-}" ]] && args+=(--max-time "${ES_API_MAX_TIME}")
  [[ -n "$body" ]] && args+=(-d "$body")
  curl "${args[@]}" "${url}${path}"
}

kb_api() {
  local method="$1" path="$2" body="${3:-}"
  local pass host_ip_dashed url
  pass=$(get_es_pass "es01")
  host_ip_dashed="${HOST_IP_DASHED:-127-0-0-1}"
  url="${KB_URL:-https://kb01.${host_ip_dashed}.sslip.io}"
  local args=(-sk -u "elastic:${pass}" -X "$method" -H "Content-Type: application/json" -H "kbn-xsrf: true")
  [[ -n "$body" ]] && args+=(-d "$body")
  curl "${args[@]}" "${url}${path}"
}

wait_for_es() {
  local name="${1:-elasticsearch}" ns="${2:-elastic-stack}"
  log "Waiting for Elasticsearch $name (ns=$ns) health=green…"
  retry 60 5 bash -c \
    "kubectl --context \"${KUBECONTEXT}\" -n \"$ns\" \
     wait \"elasticsearch/$name\" --for=jsonpath='{.status.health}'=green --timeout=10s 2>/dev/null"
  ok "Elasticsearch $name is green"
}

wait_for_kibana() {
  local name="${1:-kibana}" ns="${2:-elastic-stack}"
  log "Waiting for Kibana $name (ns=$ns) health=green…"
  retry 60 5 bash -c \
    "kubectl --context \"${KUBECONTEXT}\" -n \"$ns\" \
     wait \"kibana/$name\" --for=jsonpath='{.status.health}'=green --timeout=10s 2>/dev/null"
  ok "Kibana $name is ready"
}

catalog_baseline() {
  python3 "${REPO_ROOT}/scripts/version_catalog.py" baseline
}

catalog_validate() {
  local current="$1" target="$2" mode="${3:-upgrade}"
  python3 "${REPO_ROOT}/scripts/version_catalog.py" validate "$current" "$target" --mode "$mode"
}

catalog_default_target() {
  local current="$1" mode="${2:-upgrade}"
  python3 "${REPO_ROOT}/scripts/version_catalog.py" default-target "$current" "$mode"
}

values_version() {
  local cluster="${1:-es01}"
  python3 "${REPO_ROOT}/scripts/version_catalog.py" values-version "${REPO_ROOT}/charts/eck-stack/values.yaml" "$cluster"
}

current_es_version() {
  local cluster="${1:-es01}" ver=""
  ver="$(CLUSTER="$cluster" es_api GET "/" 2>/dev/null | jq -r '.version.number // empty' 2>/dev/null || true)"
  if [[ -z "$ver" ]]; then
    ver="$(kctl -n "${STACK_NAMESPACE:-elastic-stack}" get elasticsearch "$cluster" \
      -o jsonpath='{.status.version}' 2>/dev/null || true)"
  fi
  if [[ -z "$ver" ]]; then
    ver="$(values_version "$cluster" 2>/dev/null || true)"
  fi
  echo "$ver"
}

argo_current_revision() {
  local rev="" remote_ref
  rev="$(kctl -n "${ARGOCD_NAMESPACE:-argocd}" get application "${ARGOCD_APP_NAME:-eck-gitops}" \
    -o jsonpath='{.spec.source.targetRevision}' 2>/dev/null || true)"
  remote_ref="refs/remotes/gitea/${rev}"
  # Argo follows Gitea, where a feature checkout may have published a different main.
  if [[ -n "$rev" ]] && git -C "${REPO_ROOT}" show-ref --verify --quiet "$remote_ref"; then
    echo "$remote_ref"
    return 0
  fi
  if [[ -n "$rev" ]] && git -C "${REPO_ROOT}" rev-parse --verify "${rev}^{commit}" >/dev/null 2>&1; then
    echo "$rev"
    return 0
  fi
  if git -C "${REPO_ROOT}" show-ref --verify --quiet refs/heads/main; then
    echo "main"
  else
    echo "HEAD"
  fi
}
