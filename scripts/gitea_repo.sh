#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_stage gitea-repo

GITEA_ENV="${REPO_ROOT}/generated/gitea.env"
[[ -f "${GITEA_ENV}" ]] || die "Missing ${GITEA_ENV} — run: make gitea"

# shellcheck source=/dev/null
source "${GITEA_ENV}"

GITEA_REPO_NAME="${GITEA_REPO_NAME:-eck-gitops}"
GITEA_NAMESPACE="${GITEA_NAMESPACE:-gitea}"
GITEA_RELEASE="${GITEA_RELEASE:-gitea}"
ARGOCD_NAMESPACE="${ARGOCD_NAMESPACE:-argocd}"
SECRET_NAME="${ARGOCD_REPO_SECRET_NAME:-repo-eck-gitops}"

: "${GITEA_ADMIN_USER:?}"
: "${GITEA_ADMIN_PASSWORD:?}"
: "${GITEA_URL:?}"

REPO_HTTP_URL="${GITEA_URL%/}/${GITEA_ADMIN_USER}/${GITEA_REPO_NAME}.git"
REPO_CLUSTER_URL="http://${GITEA_RELEASE}-http.${GITEA_NAMESPACE}.svc.cluster.local:3000/${GITEA_ADMIN_USER}/${GITEA_REPO_NAME}.git"

gitea_api() {
  local method="$1" path="$2" body="${3:-}"
  local args=(-fsS -u "${GITEA_ADMIN_USER}:${GITEA_ADMIN_PASSWORD}" -X "$method" \
    -H "Content-Type: application/json")
  [[ -n "$body" ]] && args+=(-d "$body")
  curl "${args[@]}" "${GITEA_URL%/}/api/v1${path}"
}

log "Ensuring Gitea repository ${GITEA_ADMIN_USER}/${GITEA_REPO_NAME}…"
if gitea_api GET "/repos/${GITEA_ADMIN_USER}/${GITEA_REPO_NAME}" >/dev/null 2>&1; then
  ok "Repository ${GITEA_REPO_NAME} already exists"
else
  gitea_api POST /user/repos \
    "$(jq -nc --arg name "$GITEA_REPO_NAME" '{name: $name, private: true, auto_init: false}')" >/dev/null
  ok "Created repository ${GITEA_REPO_NAME}"
fi

log "Configuring Argo CD repository Secret (${SECRET_NAME}) for in-cluster Git…"
kctl create namespace "${ARGOCD_NAMESPACE}" --dry-run=client -o yaml | kctl apply -f -
cat <<EOF | kctl apply -f -
apiVersion: v1
kind: Secret
metadata:
  name: ${SECRET_NAME}
  namespace: ${ARGOCD_NAMESPACE}
  labels:
    argocd.argoproj.io/secret-type: repository
type: Opaque
stringData:
  type: git
  url: "${REPO_CLUSTER_URL}"
  username: "${GITEA_ADMIN_USER}"
  password: "${GITEA_ADMIN_PASSWORD}"
EOF
ok "Argo CD repository Secret ${SECRET_NAME} updated"

ASKPASS="${REPO_ROOT}/generated/gitea-git-askpass.sh"
cat >"${ASKPASS}" <<'ASKPASS_EOF'
#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "${REPO_ROOT}/generated/gitea.env"
case "${1:-}" in
  *Username*) printf '%s' "${GITEA_ADMIN_USER}" ;;
  *Password*) printf '%s' "${GITEA_ADMIN_PASSWORD}" ;;
  *) exit 1 ;;
esac
ASKPASS_EOF
chmod 700 "${ASKPASS}"

log "Configuring git remote 'gitea' and pushing main…"
cd "${REPO_ROOT}"
if git remote get-url gitea &>/dev/null; then
  git remote set-url gitea "${REPO_HTTP_URL}"
else
  git remote add gitea "${REPO_HTTP_URL}"
fi

export GIT_TERMINAL_PROMPT=0
export GIT_ASKPASS="${ASKPASS}"

push_gitea_main() {
  local branch="$1"
  if [[ "${branch}" != "main" ]]; then
    warn "Current branch is '${branch}', not main — pushing ${branch} to gitea/main"
    git push -u gitea "${branch}:main"
  else
    git push -u gitea main
  fi
}

current_branch="$(git rev-parse --abbrev-ref HEAD)"
attempt=1
until push_gitea_main "${current_branch}"; do
  if [[ $attempt -ge 5 ]]; then
    die "git push to Gitea failed after ${attempt} attempts (check generated/gitea.env credentials)"
  fi
  warn "git push to Gitea failed (attempt ${attempt}/5) — Gitea may still be initializing; retrying in 5s…"
  sleep 5
  attempt=$((attempt + 1))
done

ok "Git remote 'gitea' → ${REPO_HTTP_URL} (credentials via GIT_ASKPASS + generated/gitea.env)"

append_or_replace_env() {
  local key="$1" value="$2" file="$3"
  if grep -q "^${key}=" "${file}" 2>/dev/null; then
    local tmp
    tmp="$(mktemp)"
    sed "s|^${key}=.*|${key}=${value}|" "${file}" >"${tmp}"
    mv "${tmp}" "${file}"
  else
    echo "${key}=${value}" >>"${file}"
  fi
}

append_or_replace_env "GITOPS_REPO_URL" "${REPO_CLUSTER_URL}" "${GITEA_ENV}"
append_or_replace_env "REPO_HTTP_URL" "${REPO_HTTP_URL}" "${GITEA_ENV}"
ok "Wrote GITOPS_REPO_URL to generated/gitea.env (in-cluster Git for Argo CD)"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
