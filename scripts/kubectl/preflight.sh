#!/usr/bin/env bash
# kubectl path preflight: tools, Docker memory, host ports, host IP.
# Writes generated/kubectl/runtime.env.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

MIN_DOCKER_GIB=12
RECOMMENDED_DOCKER_GIB=16

log "Running kubectl path preflight checks…"

[[ -f "${REPO_ROOT}/.env" ]] || die ".env not found — run: cp .env.example .env"
ok ".env present"

for tool in k3d kubectl docker jq curl openssl python3 diff; do
  command -v "${tool}" >/dev/null 2>&1 || die "Missing required tool: ${tool}"
  case "${tool}" in
    kubectl) tool_version="$(kubectl version --client 2>&1 | head -1)" ;;
    openssl) tool_version="$(openssl version 2>&1 | head -1)" ;;
    # `kubectl diff` runs the diff program; only its presence matters.
    diff) tool_version="used by kubectl diff" ;;
    *) tool_version="$("${tool}" --version 2>&1 | head -1 || true)" ;;
  esac
  ok "${tool} found (${tool_version})"
done

docker info >/dev/null 2>&1 || die "Docker daemon is not reachable — start Docker Desktop"
docker_mem_bytes="$(docker system info --format '{{.MemTotal}}' 2>/dev/null || echo 0)"
docker_mem_gib=$((docker_mem_bytes / 1073741824))
if [[ "${docker_mem_gib}" -lt "${MIN_DOCKER_GIB}" ]]; then
  die "Docker has only ${docker_mem_gib}GiB RAM — the kubectl path requests about 11GiB and needs ${MIN_DOCKER_GIB}GiB+"
elif [[ "${docker_mem_gib}" -lt "${RECOMMENDED_DOCKER_GIB}" ]]; then
  warn "Docker has ${docker_mem_gib}GiB RAM — ${RECOMMENDED_DOCKER_GIB}GiB+ recommended for six Elasticsearch nodes"
else
  ok "Docker memory: ${docker_mem_gib}GiB"
fi

# All three paths publish host ports 80 and 443, so only one cluster runs at a time.
for other in "${GITOPS_CLUSTER_NAME}" eck-gitops; do
  if [[ "${other}" != "${CLUSTER_NAME}" ]] && k3d cluster get "${other}" >/dev/null 2>&1; then
    die "k3d cluster '${other}' (GitOps path) exists and holds host ports 80/443 — run 'make teardown' first, then 'make kubectl-up'"
  fi
done
if k3d cluster get eck-helm >/dev/null 2>&1; then
  die "k3d cluster 'eck-helm' (Helm path) exists and holds host ports 80/443 — run 'make helm-teardown' first, then 'make kubectl-up'"
fi
ok "No GitOps or Helm cluster is running"

port_in_use() {
  (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

if kc_cluster_exists; then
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
ok "Manifest pins: ECK operator ${KUBECTL_ECK_VERSION}, ingress-nginx controller ${KUBECTL_INGRESS_NGINX_VERSION}"

kc_gen_dirs
cat >"${KUBECTL_GEN_DIR}/runtime.env" <<EOF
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
ok "Written generated/kubectl/runtime.env"

kubectl_version="$(kubectl version --client -o json 2>/dev/null | jq -r '.clientVersion.gitVersion // empty' 2>/dev/null || true)"
kc_step_detail "kubectl ${kubectl_version:-found}, Docker ${docker_mem_gib}GiB, host ${HOST_IP}, baseline ${baseline}"
