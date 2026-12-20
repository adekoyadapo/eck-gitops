#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_stage access last

URLS_ONLY=false
case "${1:-}" in
  "")
    ;;
  --urls-only)
    URLS_ONLY=true
    ;;
  *)
    die "Usage: $0 [--urls-only]"
    ;;
esac

HOST_IP_DASHED="${HOST_IP_DASHED:-127-0-0-1}"
ES_URL="${ES_URL:-https://es01.${HOST_IP_DASHED}.sslip.io}"
ES02_URL="${ES02_URL:-https://es02.${HOST_IP_DASHED}.sslip.io}"
KB_URL="${KB_URL:-https://kb01.${HOST_IP_DASHED}.sslip.io}"
ARGOCD_URL="${ARGOCD_URL:-https://argocd.${HOST_IP_DASHED}.sslip.io}"
GITEA_URL="${GITEA_URL:-http://gitea.${HOST_IP_DASHED}.sslip.io}"
MINIO_CONSOLE_URL="${MINIO_CONSOLE_URL:-https://minio.${HOST_IP_DASHED}.sslip.io}"
MINIO_S3_URL="${MINIO_S3_URL:-https://s3.${HOST_IP_DASHED}.sslip.io}"
APP_URL="${APP_URL:-http://search.${HOST_IP_DASHED}.sslip.io}"

if [[ -f "${REPO_ROOT}/generated/gitea.env" ]]; then
  # shellcheck source=/dev/null
  source "${REPO_ROOT}/generated/gitea.env"
fi

secret_value() {
  local namespace="$1" name="$2" key="$3"
  local encoded=""
  if command -v kubectl >/dev/null 2>&1; then
    encoded="$(kctl -n "$namespace" get secret "$name" \
      -o "jsonpath={.data.${key}}" 2>/dev/null || true)"
  fi
  if [[ -n "$encoded" ]]; then
    printf '%s' "$encoded" | base64 -d
  fi
}

print_url_table() {
  printf '%-24s  %s\n' "SERVICE" "URL"
  printf '%-24s  %s\n' "------------------------" "-----------------------------------------------------------------"
  printf '%-24s  %s\n' "Elasticsearch" "$ES_URL"
  printf '%-24s  %s\n' "Elasticsearch (es02)" "$ES02_URL"
  printf '%-24s  %s\n' "Kibana" "$KB_URL"
  printf '%-24s  %s\n' "Argo CD" "$ARGOCD_URL"
  printf '%-24s  %s\n' "Gitea" "$GITEA_URL"
  printf '%-24s  %s\n' "MinIO console" "$MINIO_CONSOLE_URL"
  printf '%-24s  %s\n' "MinIO S3 API" "$MINIO_S3_URL"
  printf '%-24s  %s\n' "Search app stats" "${APP_URL}/stats"
  printf '%-24s  %s\n' "Search app health" "${APP_URL}/healthz"
}

if [[ "$URLS_ONLY" == true ]]; then
  print_url_table
  exit 0
fi

ES_PASSWORD="$(secret_value "${STACK_NAMESPACE:-elastic-stack}" "${ES_NAME:-es01}-es-elastic-user" "elastic")"
if [[ -z "$ES_PASSWORD" && -f "${REPO_ROOT}/generated/es_pass" ]]; then
  ES_PASSWORD="$(<"${REPO_ROOT}/generated/es_pass")"
fi

ES02_PASSWORD="$(secret_value "${STACK_NAMESPACE:-elastic-stack}" "${ES02_NAME:-es02}-es-elastic-user" "elastic")"
if [[ -z "$ES02_PASSWORD" && -f "${REPO_ROOT}/generated/es02_pass" ]]; then
  ES02_PASSWORD="$(<"${REPO_ROOT}/generated/es02_pass")"
fi

ARGOCD_PASSWORD="$(secret_value "${ARGOCD_NAMESPACE:-argocd}" "argocd-initial-admin-secret" "password")"

GITEA_ADMIN_USER="${GITEA_ADMIN_USER:-gitea_admin}"
GITEA_ADMIN_PASSWORD="${GITEA_ADMIN_PASSWORD:-}"

MINIO_ROOT_USER="$(secret_value "${MINIO_NAMESPACE:-minio}" "minio-credentials" "MINIO_ROOT_USER")"
MINIO_ROOT_PASSWORD="$(secret_value "${MINIO_NAMESPACE:-minio}" "minio-credentials" "MINIO_ROOT_PASSWORD")"
if [[ -f "${REPO_ROOT}/generated/minio-credentials.env" ]]; then
  # shellcheck source=/dev/null
  source "${REPO_ROOT}/generated/minio-credentials.env"
  MINIO_ROOT_USER="${MINIO_ROOT_USER:-${MINIO_ACCESS_KEY:-}}"
  MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-${MINIO_SECRET_KEY:-}}"
fi

APP_USER="$(secret_value "${APP_NAMESPACE:-search-demo}" "search-demo-es-credentials" "username")"
APP_PASSWORD="$(secret_value "${APP_NAMESPACE:-search-demo}" "search-demo-es-credentials" "password")"
APP_USER="${APP_USER:-${APP_ES_USER:-search_demo}}"
if [[ -z "$APP_PASSWORD" && -f "${REPO_ROOT}/generated/search_demo_es_password" ]]; then
  APP_PASSWORD="$(<"${REPO_ROOT}/generated/search_demo_es_password")"
fi

missing="<not found>"
ES_PASSWORD="${ES_PASSWORD:-$missing}"
ES02_PASSWORD="${ES02_PASSWORD:-$missing}"
ARGOCD_PASSWORD="${ARGOCD_PASSWORD:-$missing}"
GITEA_ADMIN_PASSWORD="${GITEA_ADMIN_PASSWORD:-$missing}"
MINIO_ROOT_USER="${MINIO_ROOT_USER:-$missing}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-$missing}"
APP_PASSWORD="${APP_PASSWORD:-$missing}"

print_access_table() {
  printf '%-24s  %-65s  %-18s  %s\n' "SERVICE" "URL" "USERNAME" "PASSWORD"
  printf '%-24s  %-65s  %-18s  %s\n' \
    "------------------------" "-----------------------------------------------------------------" \
    "------------------" "------------------------"
  printf '%-24s  %-65s  %-18s  %s\n' "Elasticsearch" "$ES_URL" "elastic" "$ES_PASSWORD"
  printf '%-24s  %-65s  %-18s  %s\n' "Elasticsearch (es02)" "$ES02_URL" "elastic" "$ES02_PASSWORD"
  printf '%-24s  %-65s  %-18s  %s\n' "Kibana" "$KB_URL" "elastic" "$ES_PASSWORD"
  printf '%-24s  %-65s  %-18s  %s\n' "Argo CD" "$ARGOCD_URL" "admin" "$ARGOCD_PASSWORD"
  printf '%-24s  %-65s  %-18s  %s\n' "Gitea" "$GITEA_URL" "$GITEA_ADMIN_USER" "$GITEA_ADMIN_PASSWORD"
  printf '%-24s  %-65s  %-18s  %s\n' "MinIO console" "$MINIO_CONSOLE_URL" "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD"
  printf '%-24s  %-65s  %-18s  %s\n' "MinIO S3 API" "$MINIO_S3_URL" "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD"
  printf '%-24s  %-65s  %-18s  %s\n' "Search app stats" "${APP_URL}/stats" "-" "-"
  printf '%-24s  %-65s  %-18s  %s\n' "Search app health" "${APP_URL}/healthz" "-" "-"
  printf '%-24s  %-65s  %-18s  %s\n' "Search app ES user" "$ES_URL" "$APP_USER" "$APP_PASSWORD"
}

mkdir -p "${REPO_ROOT}/generated"
umask 077
ACCESS_FILE="${REPO_ROOT}/generated/access.txt"
print_access_table >"$ACCESS_FILE"
chmod 600 "$ACCESS_FILE"
cat "$ACCESS_FILE"
printf '\nSaved to generated/access.txt (mode 600).\n'

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
