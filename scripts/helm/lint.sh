#!/usr/bin/env bash
# Static checks for the Helm path; needs no cluster.
#
#   lint.sh             helm lint the local charts, shellcheck and bash -n the
#                       scripts, and check the chart pins in .env.example
#   lint.sh --template  render the local charts with their sample values
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

helm_require_helm
cd "${REPO_ROOT}"

if [[ "${1:-}" == "--template" ]]; then
  for chart in helm/charts/*/; do
    chart="${chart%/}"
    echo "# ── ${chart} ──"
    "${HELM}" template "$(basename "${chart}")" "${chart}" \
      --namespace "$(basename "${chart}")" --values "${chart}/ci/lint-values.yaml"
  done
  exit 0
fi

failures=0

log "helm lint (${HELM}, $("${HELM}" version --short))…"
for chart in helm/charts/*/; do
  chart="${chart%/}"
  if "${HELM}" lint "${chart}" --strict --values "${chart}/ci/lint-values.yaml"; then
    ok "helm lint ${chart}"
  else
    warn "helm lint ${chart} failed"
    failures=$((failures + 1))
  fi
done

log "bash -n under /bin/bash ($(/bin/bash -c 'echo "${BASH_VERSION}"'))…"
for script in scripts/helm/*.sh; do
  if ! /bin/bash -n "${script}"; then
    warn "syntax error in ${script}"
    failures=$((failures + 1))
  fi
done
ok "bash -n scripts/helm/*.sh"

if command -v shellcheck >/dev/null 2>&1; then
  log "shellcheck ($(shellcheck --version | sed -n 's/^version: //p'))…"
  if shellcheck scripts/helm/*.sh; then
    ok "shellcheck scripts/helm/*.sh"
  else
    warn "shellcheck reported problems"
    failures=$((failures + 1))
  fi
else
  warn "shellcheck not installed — skipped"
fi

log "Chart pins in .env.example…"
for pin in \
  "HELM_INGRESS_NGINX_CHART_VERSION=${HELM_INGRESS_NGINX_CHART_VERSION_DEFAULT}" \
  "HELM_ECK_OPERATOR_CHART_VERSION=${HELM_ECK_OPERATOR_CHART_VERSION_DEFAULT}" \
  "HELM_ECK_STACK_CHART_VERSION=${HELM_ECK_STACK_CHART_VERSION_DEFAULT}"; do
  if grep -qx "${pin}" .env.example; then
    ok ".env.example records ${pin}"
  else
    warn ".env.example does not record ${pin} (default in scripts/helm/lib.sh)"
    failures=$((failures + 1))
  fi
done

[[ "${failures}" -eq 0 ]] || die "${failures} check(s) failed"
ok "Helm path lint passed"
