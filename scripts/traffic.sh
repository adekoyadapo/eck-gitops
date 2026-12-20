#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_TRAFFIC_RUN_ID="${RUN_ID:-}"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"
# Flow events (docs/flow/CONTRACT.md): one step of `make up`; does nothing anywhere else.
flow_stage traffic

APP_NS="${APP_NAMESPACE:-search-demo}"
APP_SERVICE="${APP_SERVICE:-search-demo}"
CM_NAME="${APP_TRAFFIC_CONFIGMAP:-search-app-traffic}"
if [[ -n "${_TRAFFIC_RUN_ID}" ]]; then
  RUN_ID="${_TRAFFIC_RUN_ID}"
elif [[ -z "${RUN_ID:-}" ]]; then
  RUN_ID="$(date +%Y%m%d-%H%M%S)"
fi
export RUN_ID
RUNS_DIR="${REPO_ROOT}/docs/runs/${RUN_ID}"

usage() {
  cat <<EOF
Usage: $(basename "$0") <peak|offpeak|pause|status|snapshot|report> [args]

  peak|offpeak|pause  Patch traffic ConfigMap mode
  status              Show current mode from ConfigMap and app /mode
  snapshot <label>    Save /stats to docs/runs/\$RUN_ID/app-stats-<label>.json
  report <a> <b>      Compare two snapshot labels (failures, retried-ok, p95)
EOF
}

patch_mode() {
  local mode="$1"
  case "$mode" in
    peak|offpeak|pause) ;;
    *) die "invalid mode: ${mode}" ;;
  esac
  if ! kctl cluster-info &>/dev/null 2>&1; then
    die "kubectl context unavailable"
  fi
  kctl -n "$APP_NS" patch configmap "$CM_NAME" --type merge \
    -p "$(jq -n --arg mode "$mode" '{data: {mode: ("mode: " + $mode + "\n")}}')"
  ok "Traffic mode patched to ${mode}"
}

app_base_url() {
  if [[ -n "${APP_URL:-}" ]]; then
    echo "${APP_URL%/}"
    return 0
  fi
  if kctl cluster-info &>/dev/null 2>&1; then
    echo "http://${APP_SERVICE}.${APP_NS}.svc.cluster.local:8080"
    return 0
  fi
  echo "http://127.0.0.1:${APP_LOCAL_PORT:-18080}"
}

fetch_stats() {
  local url base
  base=$(app_base_url)
  url="${base}/stats"
  if [[ "$base" != *".svc.cluster.local"* ]]; then
    curl -sf "$url"
    return 0
  fi
  kctl -n "$APP_NS" run "traffic-curl-$$" \
    --restart=Never --rm -i --quiet \
    --image=curlimages/curl:8.11.1 \
    --command -- curl -sf "$url"
}

fetch_mode() {
  local url base
  base=$(app_base_url)
  url="${base}/mode"
  if [[ "$base" != *".svc.cluster.local"* ]]; then
    curl -sf "$url"
    return 0
  fi
  kctl -n "$APP_NS" run "traffic-mode-$$" \
    --restart=Never --rm -i --quiet \
    --image=curlimages/curl:8.11.1 \
    --command -- curl -sf "$url"
}

cmd="${1:-}"
shift || true

case "$cmd" in
  peak|offpeak|pause)
    patch_mode "$cmd"
    ;;
  status)
    if kctl cluster-info &>/dev/null 2>&1; then
      log "ConfigMap ${CM_NAME}:"
      kctl -n "$APP_NS" get configmap "$CM_NAME" -o jsonpath='{.data.mode}{"\n"}' 2>/dev/null || warn "ConfigMap missing"
    fi
    if fetch_mode 2>/dev/null; then
      :
    else
      warn "Could not reach app /mode"
    fi
    ;;
  snapshot)
    label="${1:-}"
    [[ -n "$label" ]] || die "snapshot requires a label"
    mkdir -p "$RUNS_DIR"
    outfile="${RUNS_DIR}/app-stats-${label}.json"
    fetch_stats >"$outfile"
    ok "Wrote ${outfile}"
    ;;
  report)
    a="${1:-}" b="${2:-}"
    [[ -n "$a" && -n "$b" ]] || die "report requires two labels"
    fa="${RUNS_DIR}/app-stats-${a}.json"
    fb="${RUNS_DIR}/app-stats-${b}.json"
    [[ -f "$fa" && -f "$fb" ]] || die "missing snapshot file(s)"
    python3 - "$fa" "$fb" "${RUNS_DIR}/app-stats-report-${a}-to-${b}.json" <<'PY'
import json
import math
import sys
from collections import defaultdict

before_path, after_path, out_path = sys.argv[1:4]
with open(before_path, encoding="utf-8") as fh:
    before = json.load(fh)
with open(after_path, encoding="utf-8") as fh:
    after = json.load(fh)


def total_delta(key: str) -> int:
    return int(after.get("totals", {}).get(key, 0)) - int(before.get("totals", {}).get(key, 0))


def by_op_delta(op: str, key: str) -> int:
    return int(after.get("by_operation", {}).get(op, {}).get(key, 0)) - int(
        before.get("by_operation", {}).get(op, {}).get(key, 0)
    )


def percentile(vals: list[float], p: float) -> float | None:
    if not vals:
        return None
    s = sorted(vals)
    k = (len(s) - 1) * (p / 100.0)
    f = math.floor(k)
    c = math.ceil(k)
    if f == c:
        return s[int(k)]
    return s[f] + (s[c] - s[f]) * (k - f)


def window_minutes(start_epoch: int, end_epoch: int) -> tuple[int, int]:
    return start_epoch // 60, end_epoch // 60


def aggregate_window(snaps: list[dict], start_min: int, end_min: int) -> dict:
    outcomes: dict[str, int] = defaultdict(int)
    err_classes: dict[str, int] = defaultdict(int)
    latencies: list[float] = []
    by_minute: list[dict] = []
    for snap in snaps:
        for bucket in snap.get("per_minute", []):
            m = int(bucket.get("minute_epoch", 0))
            if m <= start_min or m > end_min:
                continue
            row = {"minute_epoch": m}
            for k, v in bucket.items():
                if k == "minute_epoch":
                    continue
                if k == "latencies_ms" and isinstance(v, list):
                    latencies.extend(float(x) for x in v)
                    row["latency_samples"] = len(v)
                elif isinstance(k, str) and k.startswith("err:"):
                    err_classes[k[4:]] += int(v)
                    row[k] = int(v)
                elif k in ("ok", "retried-ok", "failed"):
                    outcomes[k] += int(v)
                    row[k] = int(v)
            by_minute.append(row)
    return {
        "outcomes": dict(outcomes),
        "error_classes": dict(err_classes),
        "latency_ms": {"p95": percentile(latencies, 95), "samples": len(latencies)},
        "per_minute": by_minute,
    }


t0 = int(before.get("captured_at_epoch") or 0)
t1 = int(after.get("captured_at_epoch") or 0)
start_min, end_min = window_minutes(t0, t1)
window = aggregate_window([after], start_min, end_min)

errors_before = before.get("error_classes") or {}
errors_after = after.get("error_classes") or {}
all_err_keys = set(errors_before) | set(errors_after)
error_classes_delta = {
    k: int(errors_after.get(k, 0)) - int(errors_before.get(k, 0)) for k in sorted(all_err_keys)
}

report = {
    "window": {
        "captured_at_before": t0,
        "captured_at_after": t1,
        "minute_epoch_exclusive_start": start_min,
        "minute_epoch_inclusive_end": end_min,
    },
    "failures_delta": total_delta("failed"),
    "retried_ok_delta": total_delta("retried-ok"),
    "retry_attempts_delta": total_delta("retry_attempts"),
    "error_classes_delta": error_classes_delta,
    "orders_get_failures_delta": by_op_delta("orders_get", "failed"),
    "p95_before_ms": before.get("latency_ms", {}).get("p95"),
    "p95_after_ms": after.get("latency_ms", {}).get("p95"),
    "p95_window_ms": window["latency_ms"]["p95"],
    "window_outcomes": window["outcomes"],
    "window_error_classes": window["error_classes"],
    "per_minute_in_window": window["per_minute"],
    "by_operation_delta": {
        op: {
            k: int(after.get("by_operation", {}).get(op, {}).get(k, 0))
            - int(before.get("by_operation", {}).get(op, {}).get(k, 0))
            for k in set(before.get("by_operation", {}).get(op, {}))
            | set(after.get("by_operation", {}).get(op, {}))
        }
        for op in set(before.get("by_operation", {})) | set(after.get("by_operation", {}))
    },
}
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(report, fh, indent=2)
    fh.write("\n")
print(json.dumps(report, indent=2))
PY
    ;;
  -h|--help|"")
    usage
    [[ -n "$cmd" ]] || exit 1
    ;;
  *)
    die "unknown command: ${cmd}"
    ;;
esac

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
