#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_stage argocd-cli

ARGOCD_VERSION="${ARGOCD_VERSION:-v2.14.2}"
IMAGE_TAG="${ARGOCD_VERSION#v}"
WRAP_BIN="${REPO_ROOT}/generated/bin/argocd"
ARGOCD_IMAGE="quay.io/argoproj/argocd:${IMAGE_TAG}"

if command -v argocd &>/dev/null; then
  ok "argocd CLI already on PATH ($(argocd version --client --short 2>/dev/null || argocd version --client 2>/dev/null | head -1))"
  exit 0
fi

if command -v brew &>/dev/null; then
  log "Installing argocd CLI via Homebrew…"
  brew install argocd
  ok "argocd CLI installed ($(argocd version --client --short 2>/dev/null || true))"
  exit 0
fi

log "Homebrew not available — creating container wrapper at generated/bin/argocd"
mkdir -p "${REPO_ROOT}/generated/bin"
cat > "${WRAP_BIN}" <<EOF
#!/usr/bin/env bash
set -euo pipefail
exec docker run --rm -i \\
  -v "\${HOME}/.kube:/home/argocd/.kube:ro" \\
  -v "\${HOME}/.config/argocd:/home/argocd/.config/argocd" \\
  -e ARGOCD_SERVER="\${ARGOCD_SERVER:-}" \\
  --add-host=host.docker.internal:host-gateway \\
  ${ARGOCD_IMAGE} \\
  "\$@"
EOF
chmod +x "${WRAP_BIN}"
ok "Wrote ${WRAP_BIN} (image ${ARGOCD_IMAGE})"
warn "Add to PATH: export PATH=\"${REPO_ROOT}/generated/bin:\$PATH\""
warn "Or: export ARGOCD_BIN=\"${WRAP_BIN}\""

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
