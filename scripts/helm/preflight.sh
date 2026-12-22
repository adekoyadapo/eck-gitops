#!/usr/bin/env bash
# Helm path preflight: tools, Helm version, Docker memory, host ports, host IP.
# Writes generated/helm/runtime.env.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

MIN_DOCKER_GIB=12
RECOMMENDED_DOCKER_GIB=16

log "Running Helm path preflight checks…"

[[ -f "${REPO_ROOT}/.env" ]] || die ".env not found — run: cp .env.example .env"
ok ".env present"

for tool in k3d kubectl docker jq curl openssl python3; do
  command -v "${tool}" >/dev/null 2>&1 || die "Missing required tool: ${tool}"
  case "${tool}" in
    kubectl) tool_version="$(kubectl version --client 2>&1 | head -1)" ;;
    openssl) tool_version="$(openssl version 2>&1 | head -1)" ;;
    *) tool_version="$("${tool}" --version 2>&1 | head -1 || true)" ;;
  esac
  ok "${tool} found (${tool_version})"
done

# Helm 3.2+ or Helm 4. common.sh skips a `helm` on PATH that is not the
# Kubernetes Helm CLI and falls back to /opt/homebrew/bin/helm.
[[ -n "${HELM:-}" ]] ||
  die "No Kubernetes Helm CLI found: need Helm 3.2+ or 4 on PATH or at /opt/homebrew/bin/helm (or set HELM in .env)"
helm_version="$("${HELM}" version --short 2>/dev/null || true)"
if [[ "${helm_version}" =~ ^v([0-9]+)\.([0-9]+)\. ]]; then
  helm_major="${BASH_REMATCH[1]}"
  helm_minor="${BASH_REMATCH[2]}"
else
  die "Could not read a version from '${HELM} version --short' (got: ${helm_version:-nothing})"
fi
if [[ "${helm_major}" -eq 3 && "${helm_minor}" -lt 2 ]]; then
  die "Helm ${helm_version} is too old: the Helm path needs Helm 3.2+ or Helm 4"
elif [[ "${helm_major}" -ne 3 && "${helm_major}" -ne 4 ]]; then
  die "Helm ${helm_version} is not supported: the Helm path needs Helm 3.2+ or Helm 4"
fi
ok "Helm ${helm_version} in use (${HELM})"

docker info >/dev/null 2>&1 || die "Docker daemon is not reachable — start Docker Desktop"
docker_mem_bytes="$(docker system info --format '{{.MemTotal}}' 2>/dev/null || echo 0)"
docker_mem_gib=$((docker_mem_bytes / 1073741824))
if [[ "${docker_mem_gib}" -lt "${MIN_DOCKER_GIB}" ]]; then
  die "Docker has only ${docker_mem_gib}GiB RAM — the Helm path requests about 11GiB and needs ${MIN_DOCKER_GIB}GiB+"
elif [[ "${docker_mem_gib}" -lt "${RECOMMENDED_DOCKER_GIB}" ]]; then
  warn "Docker has ${docker_mem_gib}GiB RAM — ${RECOMMENDED_DOCKER_GIB}GiB+ recommended for six Elasticsearch nodes"
else
  ok "Docker memory: ${docker_mem_gib}GiB"
fi

# Every path publishes host ports 80 and 443, so only one cluster runs at a time.
if k3d cluster get eck-kubectl >/dev/null 2>&1; then
  die "k3d cluster 'eck-kubectl' (kubectl path) exists and holds host ports 80/443 — run 'make kubectl-teardown' first, then 'make helm-up'"
fi
for other in "${GITOPS_CLUSTER_NAME}" eck-gitops; do
  if [[ "${other}" != "${CLUSTER_NAME}" ]] && k3d cluster get "${other}" >/dev/null 2>&1; then
    die "k3d cluster '${other}' (GitOps path) exists and holds host ports 80/443 — run 'make teardown' first, then 'make helm-up'"
  fi
done
ok "No GitOps or kubectl cluster is running"

port_in_use() {
  (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

if helm_cluster_exists; then
  ok "k3d cluster '${CLUSTER_NAME}' already exists"
else
  for port in 80 443; do
    if port_in_use "${port}"; then
      holder="$(docker ps --format '{{.Names}} {{.Ports}}' 2>/dev/null |
        awk -v p=":${port}->" 'index($0, p) { print $1; exit }')"
      die "Host port ${port} is already in use${holder:+ by container ${holder}} — free it before creating '${CLUSTER_NAME}'"
    fi
  done
  ok "Host ports 80 and 443 are free"
fi

HOST_IP="$(detect_host_ip)"
[[ -n "${HOST_IP:-}" ]] || die "Could not detect host IP — set HOST_IP in .env"
HOST_IP_DASHED="${HOST_IP//./-}"
ok "Host IP: ${HOST_IP}  →  sslip.io suffix: ${HOST_IP_DASHED}"

baseline="$(catalog_baseline)"
ok "Catalog baseline: Elastic Stack ${baseline} (config/versions.yaml)"
ok "Chart pins: ingress-nginx ${HELM_INGRESS_NGINX_CHART_VERSION}, eck-operator ${HELM_ECK_OPERATOR_CHART_VERSION}, eck-stack ${HELM_ECK_STACK_CHART_VERSION}"

helm_gen_dirs
cat >"${HELM_GEN_DIR}/runtime.env" <<EOF
HOST_IP=${HOST_IP}
HOST_IP_DASHED=${HOST_IP_DASHED}
CLUSTER_NAME=${CLUSTER_NAME}
KUBECONTEXT=${KUBECONTEXT}
ES_URL=https://${ES_NAME}.${HOST_IP_DASHED}.sslip.io
KB_URL=https://${KB_NAME}.${HOST_IP_DASHED}.sslip.io
MINIO_CONSOLE_URL=https://minio.${HOST_IP_DASHED}.sslip.io
MINIO_S3_URL=https://s3.${HOST_IP_DASHED}.sslip.io
APP_URL=http://search.${HOST_IP_DASHED}.sslip.io
EOF
ok "Written generated/helm/runtime.env"

helm_step_detail "Helm ${helm_version}, Docker ${docker_mem_gib}GiB, host ${HOST_IP}, baseline ${baseline}"
