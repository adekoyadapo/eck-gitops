#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

# shellcheck source=scripts/common.sh disable=SC1091
source "${REPO_ROOT}/scripts/common.sh"

STACK_NS="${STACK_NAMESPACE:-elastic-stack}"
ES_NAME="${ES_NAME:-es01}"
ES02_NAME="${ES02_NAME:-es02}"
KB_NAME="${KB_NAME:-kb01}"
ARGOCD_NS="${ARGOCD_NAMESPACE:-argocd}"
ARGOCD_APP="${ARGOCD_APP_NAME:-eck-gitops}"
APP_NS="${APP_NAMESPACE:-search-demo}"
APP_SVC="${APP_SERVICE:-search-demo}"
CM_NAME="${APP_TRAFFIC_CONFIGMAP:-search-app-traffic}"

HOST_IP_DASHED_VAL="${HOST_IP_DASHED:-127-0-0-1}"
ES_ENDPOINT="${ES_URL:-https://es01.${HOST_IP_DASHED_VAL}.sslip.io}"
ES02_ENDPOINT="${ES02_URL:-https://es02.${HOST_IP_DASHED_VAL}.sslip.io}"
KB_ENDPOINT="${KB_URL:-https://kb01.${HOST_IP_DASHED_VAL}.sslip.io}"

cluster_reachable=false
es_cr_json="{}"
es02_cr_json="{}"
kb_cr_json="{}"
argo_app_json="{}"
es_root_json="{}"
es_health_json="{}"
es_nodes_json="{}"
es02_root_json="{}"
es02_health_json="{}"
es02_nodes_json="{}"
kb_status_json="{}"
app_stats_json="{}"
app_mode_raw=""

if command -v kubectl >/dev/null 2>&1 && kctl --request-timeout=2s get --raw=/readyz </dev/null >/dev/null 2>&1; then
  cluster_reachable=true
  es_cr_json=$(kctl --request-timeout=2s -n "${STACK_NS}" get elasticsearch "${ES_NAME}" -o json </dev/null 2>/dev/null || echo "{}")
  es02_cr_json=$(kctl --request-timeout=2s -n "${STACK_NS}" get elasticsearch "${ES02_NAME}" -o json </dev/null 2>/dev/null || echo "{}")
  kb_cr_json=$(kctl --request-timeout=2s -n "${STACK_NS}" get kibana "${KB_NAME}" -o json </dev/null 2>/dev/null || echo "{}")
  argo_app_json=$(kctl --request-timeout=2s -n "${ARGOCD_NS}" get application "${ARGOCD_APP}" -o json </dev/null 2>/dev/null || echo "{}")
  app_mode_raw=$(kctl --request-timeout=2s -n "${APP_NS}" get configmap "${CM_NAME}" -o jsonpath='{.data.mode}' </dev/null 2>/dev/null || true)

  if [[ -n "${APP_URL:-}" ]]; then
    app_stats_json=$(curl -sf --connect-timeout 1 --max-time 2 "${APP_URL%/}/stats" 2>/dev/null || echo "{}")
  else
    app_stats_json=$(kctl --request-timeout=2s -n "${APP_NS}" get --raw \
      "/api/v1/namespaces/${APP_NS}/services/${APP_SVC}:8080/proxy/stats" </dev/null 2>/dev/null || echo "{}")
    if [[ "${app_stats_json}" == "{}" ]]; then
      app_stats_json=$(curl -sf --connect-timeout 1 --max-time 2 \
        "http://127.0.0.1:${APP_LOCAL_PORT:-18080}/stats" 2>/dev/null || echo "{}")
    fi
  fi

  es_pass=""
  if [[ -f "${REPO_ROOT}/generated/es_pass" ]]; then
    es_pass="$(<"${REPO_ROOT}/generated/es_pass")"
  else
    es_pass="$(kctl --request-timeout=2s -n "${STACK_NS}" get secret "${ES_NAME}-es-elastic-user" \
      -o jsonpath='{.data.elastic}' </dev/null 2>/dev/null | base64 -d 2>/dev/null || true)"
  fi

  if [[ -n "${es_pass}" ]]; then
    es_root_json=$(curl -sk --connect-timeout 1 --max-time 2 -u "elastic:${es_pass}" "${ES_ENDPOINT}/" 2>/dev/null || echo "{}")
    es_health_json=$(curl -sk --connect-timeout 1 --max-time 2 -u "elastic:${es_pass}" "${ES_ENDPOINT}/_cluster/health" 2>/dev/null || echo "{}")
    es_nodes_json=$(curl -sk --connect-timeout 1 --max-time 2 -u "elastic:${es_pass}" "${ES_ENDPOINT}/_nodes?filter_path=nodes.*.version" 2>/dev/null || echo "{}")
    kb_status_json=$(curl -sk --connect-timeout 1 --max-time 2 -u "elastic:${es_pass}" -H "kbn-xsrf: true" "${KB_ENDPOINT}/api/status" 2>/dev/null || echo "{}")
  fi
  es_pass=""

  es02_pass=""
  if [[ -f "${REPO_ROOT}/generated/es02_pass" ]]; then
    es02_pass="$(<"${REPO_ROOT}/generated/es02_pass")"
  else
    es02_pass="$(kctl --request-timeout=2s -n "${STACK_NS}" get secret "${ES02_NAME}-es-elastic-user" \
      -o jsonpath='{.data.elastic}' </dev/null 2>/dev/null | base64 -d 2>/dev/null || true)"
  fi

  if [[ -n "${es02_pass}" ]]; then
    es02_root_json=$(curl -sk --connect-timeout 1 --max-time 2 -u "elastic:${es02_pass}" "${ES02_ENDPOINT}/" 2>/dev/null || echo "{}")
    es02_health_json=$(curl -sk --connect-timeout 1 --max-time 2 -u "elastic:${es02_pass}" "${ES02_ENDPOINT}/_cluster/health" 2>/dev/null || echo "{}")
    es02_nodes_json=$(curl -sk --connect-timeout 1 --max-time 2 -u "elastic:${es02_pass}" "${ES02_ENDPOINT}/_nodes?filter_path=nodes.*.version" 2>/dev/null || echo "{}")
  fi
  es02_pass=""
fi

python3 - \
  "${cluster_reachable}" \
  "${CLUSTER_NAME:-eck-gitops}" \
  "${KUBECONTEXT}" \
  "${es_cr_json}" \
  "${es02_cr_json}" \
  "${kb_cr_json}" \
  "${argo_app_json}" \
  "${es_root_json}" \
  "${es_health_json}" \
  "${es_nodes_json}" \
  "${es02_root_json}" \
  "${es02_health_json}" \
  "${es02_nodes_json}" \
  "${kb_status_json}" \
  "${app_stats_json}" \
  "${app_mode_raw}" <<'PY'
import json
import sys
from datetime import datetime, timezone


def load_json(raw: str) -> dict:
    try:
        data = json.loads(raw)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


(
    reachable_raw,
    cluster_name,
    kubecontext,
    es_cr_raw,
    es02_cr_raw,
    kb_cr_raw,
    argo_raw,
    es_root_raw,
    es_health_raw,
    es_nodes_raw,
    es02_root_raw,
    es02_health_raw,
    es02_nodes_raw,
    kb_status_raw,
    app_stats_raw,
    app_mode_raw,
) = sys.argv[1:17]

cluster_reachable = reachable_raw == "true"


def build_es_summary(
    name: str,
    cr_raw: str,
    root_raw: str,
    health_raw: str,
    nodes_raw: str,
    *,
    has_kibana: bool,
) -> dict:
    cr = load_json(cr_raw)
    root = load_json(root_raw)
    health = load_json(health_raw)
    nodes = load_json(nodes_raw)

    node_versions: dict[str, int] = {}
    for node in (nodes.get("nodes") or {}).values():
        if isinstance(node, dict) and node.get("version"):
            v = str(node["version"])
            node_versions[v] = node_versions.get(v, 0) + 1

    version = (
        (root.get("version") or {}).get("number")
        or (cr.get("status") or {}).get("version")
        or (cr.get("spec") or {}).get("version")
        or "unknown"
    )
    raw_health = health.get("status")
    if not isinstance(raw_health, str):
        raw_health = None
    health_state = (
        raw_health
        or (cr.get("status") or {}).get("health")
        or ("unreachable" if not cluster_reachable else "unknown")
    )
    node_count = health.get("number_of_nodes") or (cr.get("status") or {}).get("availableNodes")
    return {
        "name": name,
        "health": health_state,
        "version": version,
        "nodes": node_count,
        "node_versions": node_versions,
        "has_kibana": has_kibana,
    }


es01_summary = build_es_summary(
    "es01", es_cr_raw, es_root_raw, es_health_raw, es_nodes_raw, has_kibana=True
)
es02_summary = build_es_summary(
    "es02", es02_cr_raw, es02_root_raw, es02_health_raw, es02_nodes_raw, has_kibana=False
)

kb_cr = load_json(kb_cr_raw)
argo = load_json(argo_raw)
kb_status = load_json(kb_status_raw)
app_stats = load_json(app_stats_raw)

kb_version = (
    (kb_status.get("version") or {}).get("number")
    or (kb_cr.get("status") or {}).get("version")
    or (kb_cr.get("spec") or {}).get("version")
    or "unknown"
)
kb_overall = (kb_status.get("status") or {}).get("overall") or {}
kb_health_state = (
    kb_overall.get("level")
    or kb_overall.get("state")
    or (kb_cr.get("status") or {}).get("health")
    or ("unreachable" if not cluster_reachable else "unknown")
)

argo_status = argo.get("status") or {}
argo_spec = argo.get("spec") or {}
argo_sync = (argo_status.get("sync") or {}).get("status") or ("unknown" if cluster_reachable else "unreachable")
argo_health = (argo_status.get("health") or {}).get("status") or ("unknown" if cluster_reachable else "unreachable")
argo_target_rev = (argo_spec.get("source") or {}).get("targetRevision") or "unknown"
argo_synced_rev = (argo_status.get("sync") or {}).get("revision") or ""

traffic_mode = app_stats.get("mode") or ""
if not traffic_mode and app_mode_raw:
    for line in app_mode_raw.splitlines():
        line = line.strip()
        if line.startswith("mode:"):
            traffic_mode = line.split(":", 1)[1].strip()
            break
if not traffic_mode:
    traffic_mode = "unknown"

by_op = app_stats.get("by_operation") or {}
totals = app_stats.get("totals") or {}
latency = app_stats.get("latency_ms") or {}


def op_success(op_names: tuple[str, ...]) -> int:
    total = 0
    for name in op_names:
        entry = by_op.get(name) or {}
        total += int(entry.get("ok", 0)) + int(entry.get("retried-ok", 0))
    return total


app_reachable = bool(app_stats)
writes = op_success(("orders_index", "logs_bulk_index")) if app_reachable else None
searches = op_success(("orders_search", "logs_search", "orders_get")) if app_reachable else None
failures = int(totals.get("failed", 0)) if app_reachable else None
retried_ok = int(totals.get("retried-ok", 0)) if app_reachable else None
p95 = latency.get("p95") if app_reachable else None
if isinstance(p95, (int, float)):
    p95 = round(float(p95), 2)

payload = {
    "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "cluster": {
        "name": cluster_name,
        "context": kubecontext,
        "reachable": cluster_reachable,
    },
    "elasticsearch": es01_summary,
    "es02": es02_summary,
    "clusters": {
        "es01": es01_summary,
        "es02": es02_summary,
    },
    "kibana": {
        "health": kb_health_state,
        "version": kb_version,
    },
    "argocd": {
        "sync": argo_sync,
        "health": argo_health,
        "target_revision": argo_target_rev,
        "synced_revision": argo_synced_rev[:12] if argo_synced_rev else "",
    },
    "app": {
        "reachable": app_reachable,
        "traffic_mode": traffic_mode,
        "writes": writes,
        "searches": searches,
        "failures": failures,
        "retried_ok": retried_ok,
        "p95_ms": p95,
    },
}
print(json.dumps(payload))
PY
