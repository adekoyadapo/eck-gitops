#!/usr/bin/env bash
# Static checks for the kubectl path; needs no cluster.
#
#   lint.sh             fill in the manifests with sample values and parse them,
#                       run bash -n and shellcheck on the scripts, and check
#                       the version pins in .env.example
#   lint.sh --template  print the manifests filled in with sample values
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

cd "${REPO_ROOT}"

# Sample values: every placeholder the manifests use.
SAMPLE=(
  "ES_VERSION=$(catalog_baseline)" "KB_VERSION=$(catalog_baseline)"
  "ES_HOST=es01.127-0-0-1.sslip.io" "KB_HOST=kb01.127-0-0-1.sslip.io"
  "MINIO_IMAGE=${MINIO_IMAGE}" "MC_IMAGE=${MC_IMAGE}" "MINIO_BUCKET=${MINIO_BUCKET}"
  "MINIO_S3_HOST=s3.127-0-0-1.sslip.io" "MINIO_CONSOLE_HOST=minio.127-0-0-1.sslip.io"
  "MINIO_SECRETS_SHA256=sample"
  "APP_IMAGE=${APP_IMAGE}" "APP_IMAGE_ID=sha256:sample" "APP_REPLICAS=1" "APP_SECRETS_SHA256=sample"
  "APP_HOST=search.127-0-0-1.sslip.io" "TRAFFIC_MODE=peak"
)
LINT_DIR="$(mktemp -d -t kubectl-lint.XXXXXX)"
trap 'rm -rf "${LINT_DIR}"' EXIT

render_all() {
  local component
  for component in kubectl/manifests/*/; do
    component="$(basename "${component}")"
    python3 "${SCRIPT_DIR}/render.py" "kubectl/manifests/${component}" "${LINT_DIR}/${component}" "${SAMPLE[@]}" || return 1
  done
}

if [[ "${1:-}" == "--template" ]]; then
  render_all
  for file in "${LINT_DIR}"/*/*.yaml; do
    echo "---"
    echo "# ── kubectl/manifests/${file#"${LINT_DIR}"/} ──"
    cat "${file}"
  done
  exit 0
fi

failures=0

log "Manifests: fill in the placeholders and parse every file (kubectl kustomize, no cluster needed)…"
if render_all; then
  for dir in "${LINT_DIR}"/*/; do
    component="$(basename "${dir}")"
    {
      echo "resources:"
      for file in "${dir}"*.yaml; do
        [[ "$(basename "${file}")" == "kustomization.yaml" ]] || echo "  - $(basename "${file}")"
      done
    } >"${dir}kustomization.yaml"
    if objects="$(kubectl kustomize "${dir}" 2>&1)"; then
      ok "kubectl/manifests/${component}: $(printf '%s\n' "${objects}" | grep -c '^kind:') objects parse"
    else
      printf '%s\n' "${objects}" >&2
      warn "kubectl/manifests/${component} does not parse"
      failures=$((failures + 1))
    fi
    rm -f "${dir}kustomization.yaml"
  done
  # The annotation a rollback to a lower version depends on.
  for file in stack/10-elasticsearch.yaml stack/20-kibana.yaml; do
    if grep -q 'eck.k8s.elastic.co/disable-downgrade-validation: "true"' "${LINT_DIR}/${file}"; then
      ok "kubectl/manifests/${file} carries the disable-downgrade-validation annotation"
    else
      warn "kubectl/manifests/${file} lacks the disable-downgrade-validation annotation (make kubectl-rollback needs it)"
      failures=$((failures + 1))
    fi
  done
else
  warn "the manifests could not be filled in"
  failures=$((failures + 1))
fi

log "bash -n under /bin/bash ($(/bin/bash -c 'echo "${BASH_VERSION}"'))…"
for script in scripts/kubectl/*.sh; do
  if ! /bin/bash -n "${script}"; then
    warn "syntax error in ${script}"
    failures=$((failures + 1))
  fi
done
ok "bash -n scripts/kubectl/*.sh"

if command -v shellcheck >/dev/null 2>&1; then
  log "shellcheck ($(shellcheck --version | sed -n 's/^version: //p'))…"
  if shellcheck scripts/kubectl/*.sh; then
    ok "shellcheck scripts/kubectl/*.sh"
  else
    warn "shellcheck reported problems"
    failures=$((failures + 1))
  fi
else
  warn "shellcheck not installed — skipped"
fi

log "Version pins in .env.example…"
for pin in \
  "KUBECTL_ECK_VERSION=${KUBECTL_ECK_VERSION_DEFAULT}" \
  "KUBECTL_INGRESS_NGINX_VERSION=${KUBECTL_INGRESS_NGINX_VERSION_DEFAULT}"; do
  if grep -qx "${pin}" .env.example; then
    ok ".env.example records ${pin}"
  else
    warn ".env.example does not record ${pin} (default in scripts/kubectl/lib.sh)"
    failures=$((failures + 1))
  fi
done

[[ "${failures}" -eq 0 ]] || die "${failures} check(s) failed"
ok "kubectl path lint passed"
