#!/usr/bin/env bash
# Snapshots to MinIO for the kubectl path. Elasticsearch API calls through ingress.
#
#   snapshot.sh setup      register repository minio-s3, verify it, ensure the SLM policy
#   snapshot.sh take       take a snapshot and wait for it (SNAPSHOT_NAME optional)
#   snapshot.sh verify     check a snapshot is SUCCESS (SNAPSHOT_NAME, default: latest)
#   snapshot.sh baseline   reuse the baseline snapshot of the running version, or take one
#   snapshot.sh list       list snapshots in the repository
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

SNAPSHOT_TIMEOUT="${SNAPSHOT_TIMEOUT:-600}"
SNAPSHOT_INDICES='["logs-*", "orders-*", ".kibana*"]'
SNAPSHOT_NAME="${SNAPSHOT_NAME:-}"

require_es() {
  kc_require_cluster
  # take and baseline record the snapshot name under generated/kubectl; the
  # directory is gone when that state was deleted while the cluster kept running.
  kc_gen_dirs
  es GET "/_cluster/health?wait_for_status=yellow&timeout=60s" | jq -e '.status' >/dev/null 2>&1 ||
    die "Elasticsearch is not reachable at ${ES_URL} — run: make kubectl-stack"
}

snapshot_setup() {
  local body resp nodes
  require_es

  body="$(jq -n --arg bucket "${MINIO_BUCKET}" --arg client "${S3_CLIENT_NAME}" \
    --arg endpoint "${MINIO_ENDPOINT_URL}" --arg region "${S3_REGION}" \
    '{type: "s3", settings: {bucket: $bucket, client: $client, endpoint: $endpoint, region: $region, path_style_access: true}}')"
  log "Registering snapshot repository ${SNAPSHOT_REPO} (repository-s3 → ${MINIO_ENDPOINT_URL}/${MINIO_BUCKET})…"
  resp="$(es_must "register repository ${SNAPSHOT_REPO}" PUT "/_snapshot/${SNAPSHOT_REPO}" "${body}")"
  printf '%s' "${resp}" | jq -e '.acknowledged == true' >/dev/null ||
    die "Repository ${SNAPSHOT_REPO} was not acknowledged: ${resp}"

  resp="$(es_must "verify repository ${SNAPSHOT_REPO}" POST "/_snapshot/${SNAPSHOT_REPO}/_verify")"
  nodes="$(printf '%s' "${resp}" | jq -r '.nodes | length')"
  [[ "${nodes}" -ge 1 ]] || die "Repository verify returned no nodes: ${resp}"
  ok "Repository ${SNAPSHOT_REPO} verified by ${nodes} nodes"

  body="$(jq -n --arg repo "${SNAPSHOT_REPO}" --argjson indices "${SNAPSHOT_INDICES}" '{
    schedule: "0 30 1 * * ?",
    name: "<eck-kubectl-{now/d}>",
    repository: $repo,
    config: {indices: $indices, ignore_unavailable: true, include_global_state: true},
    retention: {expire_after: "30d", min_count: 5, max_count: 50}
  }')"
  log "Ensuring SLM policy ${KUBECTL_SLM_POLICY}…"
  resp="$(es_must "SLM policy ${KUBECTL_SLM_POLICY}" PUT "/_slm/policy/${KUBECTL_SLM_POLICY}" "${body}")"
  printf '%s' "${resp}" | jq -e '.acknowledged == true' >/dev/null ||
    die "SLM policy ${KUBECTL_SLM_POLICY} was not acknowledged: ${resp}"

  kc_step_detail "Repository ${SNAPSHOT_REPO} verified by ${nodes} nodes; SLM policy ${KUBECTL_SLM_POLICY} (daily 01:30, keep 30d)"
}

# snapshot_state <name>: SUCCESS | IN_PROGRESS | PARTIAL | FAILED | "" (missing)
snapshot_state() {
  es GET "/_snapshot/${SNAPSHOT_REPO}/$1" 2>/dev/null | jq -r '.snapshots[0].state // empty' 2>/dev/null || true
}

# snapshot_take_named <name>: start a snapshot and poll until it finishes.
snapshot_take_named() {
  local name="$1" body resp state start now
  body="$(jq -n --argjson indices "${SNAPSHOT_INDICES}" \
    '{indices: $indices, ignore_unavailable: true, include_global_state: true}')"
  log "Taking snapshot ${name} in repository ${SNAPSHOT_REPO}…"
  resp="$(es_must "snapshot ${name}" PUT "/_snapshot/${SNAPSHOT_REPO}/${name}?wait_for_completion=false" "${body}")"
  printf '%s' "${resp}" | jq -e '.accepted == true' >/dev/null || die "Snapshot ${name} was not accepted: ${resp}"

  start="$(date +%s)"
  while true; do
    state="$(snapshot_state "${name}")"
    case "${state}" in
      SUCCESS) break ;;
      FAILED | PARTIAL | INCOMPATIBLE) die "Snapshot ${name} finished in state ${state}" ;;
      *) ;;
    esac
    now="$(date +%s)"
    if [[ $((now - start)) -ge "${SNAPSHOT_TIMEOUT}" ]]; then
      die "Timed out after ${SNAPSHOT_TIMEOUT}s waiting for snapshot ${name} (state ${state:-unknown})"
    fi
    sleep 3
  done
  ok "Snapshot ${name} SUCCESS"
}

# snapshot_describe <name>: "name SUCCESS: 7 indices, 12 shards, version 8.19.5"
snapshot_describe() {
  es GET "/_snapshot/${SNAPSHOT_REPO}/$1" | jq -r '.snapshots[0] |
    "\(.snapshot) \(.state): \(.indices | length) indices, \(.shards.successful)/\(.shards.total) shards, version \(.version)"'
}

snapshot_take() {
  local name="${SNAPSHOT_NAME}"
  require_es
  if [[ -z "${name}" ]]; then
    name="eck-kubectl-manual-$(date -u +%Y%m%dt%H%M%Sz)"
  fi
  snapshot_take_named "${name}"
  printf '%s' "${name}" >"${KUBECTL_GEN_DIR}/last_snapshot"
  kc_step_detail "$(snapshot_describe "${name}")"
}

snapshot_verify() {
  local name="${SNAPSHOT_NAME}" resp state failed
  require_es
  if [[ -z "${name}" ]]; then
    name="$(es GET "/_snapshot/${SNAPSHOT_REPO}/_all" |
      jq -r '[.snapshots[]?] | sort_by(.end_time_in_millis // .start_time_in_millis // 0) | last | .snapshot // empty')"
  fi
  [[ -n "${name}" ]] || die "No snapshots found in repository ${SNAPSHOT_REPO}"
  resp="$(es GET "/_snapshot/${SNAPSHOT_REPO}/${name}")"
  state="$(printf '%s' "${resp}" | jq -r '.snapshots[0].state // empty')"
  failed="$(printf '%s' "${resp}" | jq -r '.snapshots[0].shards.failed // 0')"
  [[ "${state}" == "SUCCESS" ]] || die "Snapshot ${name} state is ${state:-unknown}"
  [[ "${failed}" == "0" ]] || die "Snapshot ${name} has ${failed} failed shards"
  kc_step_detail "$(snapshot_describe "${name}")"
}

snapshot_baseline() {
  local version existing name
  require_es
  version="$(es GET "/" | jq -r '.version.number')"
  [[ -n "${version}" && "${version}" != "null" ]] || die "Could not read the Elasticsearch version"

  existing="$(es GET "/_snapshot/${SNAPSHOT_REPO}/baseline-${version}-*?ignore_unavailable=true" |
    jq -r '[.snapshots[]? | select(.state == "SUCCESS")] | sort_by(.start_time_in_millis) | last | .snapshot // empty')"
  if [[ -n "${existing}" && "${FORCE_SNAPSHOT:-0}" != "1" ]]; then
    printf '%s' "${existing}" >"${KUBECTL_GEN_DIR}/baseline_snapshot"
    kc_step_detail "Baseline already present — $(snapshot_describe "${existing}")"
    return 0
  fi

  # Give the workload a moment to index, so the baseline is not empty.
  wait_for_docs() {
    local count
    count="$(es GET "/${APP_ORDERS_ALIAS}/_count" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo 0)"
    [[ "${count}" =~ ^[0-9]+$ && "${count}" -gt 0 ]]
  }
  local attempt
  for attempt in 1 2 3 4 5 6 7 8 9 10 11 12; do
    wait_for_docs && break
    if [[ "${attempt}" -eq 12 ]]; then
      warn "No orders indexed yet — taking the baseline snapshot anyway"
    fi
    sleep 5
  done
  es POST "/${APP_ORDERS_ALIAS},${APP_LOGS_DATA_STREAM}/_refresh" >/dev/null 2>&1 || true

  name="baseline-${version}-$(date -u +%Y%m%dt%H%M%Sz)"
  snapshot_take_named "${name}"
  printf '%s' "${name}" >"${KUBECTL_GEN_DIR}/baseline_snapshot"
  printf '%s' "${name}" >"${KUBECTL_GEN_DIR}/last_snapshot"
  kc_step_detail "Baseline taken — $(snapshot_describe "${name}")"
}

snapshot_list() {
  require_es
  es GET "/_cat/snapshots/${SNAPSHOT_REPO}?v&h=id,status,start_time,duration,indices,successful_shards,failed_shards&s=start_epoch"
}

case "${1:-}" in
  setup) snapshot_setup ;;
  take) snapshot_take ;;
  verify) snapshot_verify ;;
  baseline) snapshot_baseline ;;
  list) snapshot_list ;;
  *) die "Usage: $0 <setup|take|verify|baseline|list>" ;;
esac
