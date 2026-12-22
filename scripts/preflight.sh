#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_shared_begin gitops bootstrap "Bootstrap the GitOps stack" "command=make up" \
  "plan=$(flow_gitops_plan_bootstrap)"
flow_stage preflight

log "Running preflight checks…"

# .env must exist
if [[ ! -f "${REPO_ROOT}/.env" ]]; then
  die ".env not found — run: cp .env.example .env (then edit if needed)"
fi
ok ".env present"

# Required tools
for tool in k3d kubectl docker jq curl openssl; do
  command -v "$tool" &>/dev/null || die "Missing required tool: $tool"
  if [[ "$tool" == kubectl ]]; then
    tool_version=$("${tool}" version --client 2>&1 | head -1)
  else
    tool_version=$("${tool}" --version 2>&1 | head -1 || true)
  fi
  ok "$tool found ($tool_version)"
done

if k3d cluster get eck-helm >/dev/null 2>&1; then
  die "The eck-helm cluster already exists and uses ports 80/443 — run make helm-teardown before make up"
fi
if k3d cluster get eck-kubectl >/dev/null 2>&1; then
  die "The eck-kubectl cluster already exists and uses ports 80/443 — run make kubectl-teardown before make up"
fi

if ! HELM_RESOLVED="$(resolve_helm)"; then
  die "Missing supported Helm CLI: need helm v3/v4 on PATH or /opt/homebrew/bin/helm"
fi
HELM="$HELM_RESOLVED"
ok "helm found ($("${HELM}" version --short 2>/dev/null))"

# Docker memory check
DOCKER_MEM_BYTES=$(docker system info --format '{{.MemTotal}}' 2>/dev/null || echo 0)
DOCKER_MEM_GIB=$(( DOCKER_MEM_BYTES / 1073741824 ))
if [[ $DOCKER_MEM_GIB -lt 8 ]]; then
  die "Docker has only ${DOCKER_MEM_GIB}GiB RAM — minimum 8GiB required, 14GiB+ recommended for es01+es02"
elif [[ $DOCKER_MEM_GIB -lt 14 ]]; then
  warn "Docker has ${DOCKER_MEM_GIB}GiB RAM — 14GiB+ recommended for es01 (3 nodes) + es02 (2 nodes)"
else
  ok "Docker memory: ${DOCKER_MEM_GIB}GiB"
fi

# Host IP and sslip.io suffix
HOST_IP=$(detect_host_ip)
[[ -n "${HOST_IP:-}" ]] || die "Could not detect host IP — set HOST_IP in .env"
HOST_IP_DASHED="${HOST_IP//./-}"
ok "Host IP: $HOST_IP  →  sslip.io suffix: $HOST_IP_DASHED"

# Write generated/runtime.env
mkdir -p "$REPO_ROOT/generated"
cat > "$REPO_ROOT/generated/runtime.env" <<EOF
HOST_IP=${HOST_IP}
HOST_IP_DASHED=${HOST_IP_DASHED}
CLUSTER_NAME=${CLUSTER_NAME:-eck-gitops}
KUBECONTEXT=k3d-${CLUSTER_NAME:-eck-gitops}
ES_URL=https://es01.${HOST_IP_DASHED}.sslip.io
ES02_URL=https://es02.${HOST_IP_DASHED}.sslip.io
KB_URL=https://kb01.${HOST_IP_DASHED}.sslip.io
ARGOCD_URL=https://argocd.${HOST_IP_DASHED}.sslip.io
GITEA_URL=http://gitea.${HOST_IP_DASHED}.sslip.io
MINIO_CONSOLE_URL=https://minio.${HOST_IP_DASHED}.sslip.io
MINIO_S3_URL=https://s3.${HOST_IP_DASHED}.sslip.io
APP_URL=http://search.${HOST_IP_DASHED}.sslip.io
EOF
ok "Written generated/runtime.env"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
