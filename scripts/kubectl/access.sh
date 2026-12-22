#!/usr/bin/env bash
# Print the kubectl path's ingress URLs and credentials.
#
#   access.sh              URLs and credentials; writes generated/kubectl/access.txt (mode 600)
#   access.sh --urls-only  URLs only; writes generated/kubectl/urls.txt
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

URLS_ONLY=false
case "${1:-}" in
  "") ;;
  --urls-only) URLS_ONLY=true ;;
  *) die "Usage: $0 [--urls-only]" ;;
esac

print_url_table() {
  printf '%-20s  %s\n' "SERVICE" "URL"
  printf '%-20s  %s\n' "--------------------" "--------------------------------------------------"
  printf '%-20s  %s\n' "Elasticsearch" "${ES_URL}"
  printf '%-20s  %s\n' "Kibana" "${KB_URL}"
  printf '%-20s  %s\n' "MinIO console" "${MINIO_CONSOLE_URL}"
  printf '%-20s  %s\n' "MinIO S3 API" "${MINIO_S3_URL}"
  printf '%-20s  %s\n' "Search app stats" "${APP_URL}/stats"
  printf '%-20s  %s\n' "Search app health" "${APP_URL}/healthz"
}

kc_gen_dirs

if [[ "${URLS_ONLY}" == true ]]; then
  print_url_table | tee "${KUBECTL_GEN_DIR}/urls.txt"
  printf '\nSaved to generated/kubectl/urls.txt.\n'
  exit 0
fi

missing="<not found>"
ES_PASSWORD=""
MINIO_ROOT_USER=""
MINIO_ROOT_PASSWORD=""
APP_USER=""
APP_PASSWORD=""
if kc_cluster_exists && kctl get --raw /readyz >/dev/null 2>&1; then
  ES_PASSWORD="$(kc_es_password)"
  MINIO_ROOT_USER="$(kc_secret_value "${MINIO_NS}" minio-credentials MINIO_ROOT_USER)"
  MINIO_ROOT_PASSWORD="$(kc_secret_value "${MINIO_NS}" minio-credentials MINIO_ROOT_PASSWORD)"
  APP_USER="$(kc_secret_value "${APP_NS}" search-demo-es-credentials username)"
  APP_PASSWORD="$(kc_secret_value "${APP_NS}" search-demo-es-credentials password)"
else
  warn "k3d cluster '${CLUSTER_NAME}' is not reachable — credentials cannot be read"
fi
ES_PASSWORD="${ES_PASSWORD:-${missing}}"
MINIO_ROOT_USER="${MINIO_ROOT_USER:-${missing}}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-${missing}}"
APP_USER="${APP_USER:-${APP_ES_USER}}"
APP_PASSWORD="${APP_PASSWORD:-${missing}}"

print_access_table() {
  local fmt='%-20s  %-50s  %-18s  %s\n'
  # shellcheck disable=SC2059
  {
    printf "${fmt}" "SERVICE" "URL" "USERNAME" "PASSWORD"
    printf "${fmt}" "--------------------" "--------------------------------------------------" \
      "------------------" "--------------------------------"
    printf "${fmt}" "Elasticsearch" "${ES_URL}" "elastic" "${ES_PASSWORD}"
    printf "${fmt}" "Kibana" "${KB_URL}" "elastic" "${ES_PASSWORD}"
    printf "${fmt}" "MinIO console" "${MINIO_CONSOLE_URL}" "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}"
    printf "${fmt}" "MinIO S3 API" "${MINIO_S3_URL}" "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}"
    printf "${fmt}" "Search app stats" "${APP_URL}/stats" "-" "-"
    printf "${fmt}" "Search app health" "${APP_URL}/healthz" "-" "-"
    printf "${fmt}" "Search app ES user" "${ES_URL}" "${APP_USER}" "${APP_PASSWORD}"
  }
}

print_url_table >"${KUBECTL_GEN_DIR}/urls.txt"
ACCESS_FILE="${KUBECTL_GEN_DIR}/access.txt"
(
  umask 077
  print_access_table >"${ACCESS_FILE}"
)
chmod 600 "${ACCESS_FILE}"
cat "${ACCESS_FILE}"
printf '\nKube context: %s (pass --context; the current context is not changed)\n' "${KUBECONTEXT}"
printf 'Saved to generated/kubectl/access.txt (mode 600) and generated/kubectl/urls.txt.\n'
kc_step_detail_quiet "Access table written to generated/kubectl/access.txt (${ES_URL}, ${KB_URL})"
