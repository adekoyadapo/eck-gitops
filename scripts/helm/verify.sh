#!/usr/bin/env bash
# Verify the Helm path end to end, through ingress: releases, Elasticsearch
# version and topology, Kibana, the search-demo app and the latest snapshot.
# Read-only against the cluster; exits non-zero if any check fails. When every
# check passes, the eck-stack revision is recorded as the rollback point.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

helm_require_cluster

failures=0
pass() { ok "$*"; }
fail() {
  echo -e "${RED}[$(date +%H:%M:%S)] ✗${RESET} $*" >&2
  failures=$((failures + 1))
}

# 1. Helm releases
releases_json="$(helm_list --all-namespaces --output json 2>/dev/null || echo '[]')"
for pair in \
  "${INGRESS_RELEASE}:${INGRESS_NS}" "${OPERATOR_RELEASE}:${OPERATOR_NS}" "${MINIO_RELEASE}:${MINIO_NS}" \
  "${STACK_RELEASE}:${STACK_NS}" "${APP_RELEASE}:${APP_NS}"; do
  release="${pair%%:*}"
  namespace="${pair##*:}"
  status="$(printf '%s' "${releases_json}" | jq -r --arg r "${release}" --arg n "${namespace}" \
    '.[] | select(.name == $r and .namespace == $n) | "\(.status) \(.chart)"')"
  if [[ "${status}" == deployed* ]]; then
    pass "release ${release} (${namespace}): ${status}"
  else
    fail "release ${release} (${namespace}): ${status:-not installed}"
  fi
done

# 2. Elasticsearch version, health and topology
desired_es="$(helm_desired_es_version)"
es_root="$(es GET "/" 2>/dev/null || true)"
es_version="$(printf '%s' "${es_root}" | jq -r '.version.number // empty' 2>/dev/null || true)"
if [[ "${es_version}" == "${desired_es}" ]]; then
  pass "Elasticsearch ${ES_URL} answers with version ${es_version}"
else
  fail "Elasticsearch version through ingress is '${es_version:-unreachable}', expected ${desired_es}"
fi

health="$(es GET "/_cluster/health" 2>/dev/null | jq -r '"\(.status) \(.number_of_nodes)"' 2>/dev/null || true)"
if [[ "${health}" == "green $((ES_MASTER_COUNT + ES_DATA_COUNT))" ]]; then
  pass "cluster health green with $((ES_MASTER_COUNT + ES_DATA_COUNT)) nodes"
else
  fail "cluster health is '${health:-unknown}', expected 'green $((ES_MASTER_COUNT + ES_DATA_COUNT))'"
fi

nodes_json="$(es GET "/_nodes/_all/none" 2>/dev/null || echo '{}')"
topology="$(printf '%s' "${nodes_json}" | jq -r --arg v "${desired_es}" '
  [.nodes[]?] as $n
  | {
      master: ([$n[] | select(.roles == ["master"])] | length),
      data: ([$n[] | select((.roles | sort) == ["data", "ingest"])] | length),
      stale: ([$n[] | select(.version != $v)] | length)
    }
  | "\(.master) \(.data) \(.stale)"' 2>/dev/null || echo "0 0 0")"
read -r master_nodes data_nodes stale_nodes <<<"${topology}"
if [[ "${master_nodes}" == "${ES_MASTER_COUNT}" && "${data_nodes}" == "${ES_DATA_COUNT}" ]]; then
  pass "topology: ${master_nodes} master-only nodes, ${data_nodes} data+ingest nodes"
else
  fail "topology: ${master_nodes} master-only and ${data_nodes} data+ingest nodes, expected ${ES_MASTER_COUNT} and ${ES_DATA_COUNT}"
fi
if [[ "${stale_nodes}" == "0" ]]; then
  pass "every Elasticsearch node runs ${desired_es}"
else
  fail "${stale_nodes} Elasticsearch node(s) are not on ${desired_es}"
fi

# 3. Kibana
desired_kb="$(helm_desired_kb_version)"
kb_status="$(kb GET "/api/status" 2>/dev/null | jq -r '"\(.status.overall.level) \(.version.number)"' 2>/dev/null || true)"
if [[ "${kb_status}" == "available ${desired_kb}" ]]; then
  pass "Kibana ${KB_URL} is available on ${desired_kb}"
else
  fail "Kibana status is '${kb_status:-unreachable}', expected 'available ${desired_kb}'"
fi

# 4. search-demo (skipped when the app was stopped on purpose: 0 replicas)
app_replicas="$(helm_app_replicas)"
app_summary="app ok"
if [[ "${app_replicas}" == "0" ]]; then
  warn "search-demo is stopped (0 replicas) — app check skipped; start it with: make helm-app-start"
  app_summary="app stopped"
else
  app_status="$(curl -s --connect-timeout 5 --max-time 15 "${APP_URL}/healthz" 2>/dev/null | jq -r '.status // empty' 2>/dev/null || true)"
  if [[ "${app_status}" == "ok" ]]; then
    pass "search-demo ${APP_URL}/healthz is ok (traffic $(helm_app_mode))"
  else
    fail "search-demo health is '${app_status:-unreachable}'"
  fi
fi

# 5. Latest snapshot
snapshot="$(es GET "/_snapshot/${SNAPSHOT_REPO}/_all" 2>/dev/null |
  jq -r '[.snapshots[]?] | sort_by(.end_time_in_millis // .start_time_in_millis // 0) | last
         | if . == null then empty else "\(.snapshot) \(.state)" end' 2>/dev/null || true)"
if [[ "${snapshot}" == *" SUCCESS" ]]; then
  pass "latest snapshot in ${SNAPSHOT_REPO}: ${snapshot}"
else
  fail "latest snapshot in ${SNAPSHOT_REPO}: ${snapshot:-none}"
fi

if [[ "${failures}" -gt 0 ]]; then
  die "Verification failed: ${failures} check(s) did not pass"
fi
# A stack that passes is a revision worth returning to (make helm-rollback).
helm_record_rollback_point
helm_step_detail "Verified through ingress: Elasticsearch ${es_version} green (${master_nodes} master + ${data_nodes} data), Kibana available, ${app_summary}, snapshot ${snapshot}"
