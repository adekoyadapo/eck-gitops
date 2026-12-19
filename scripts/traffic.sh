#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

APP_NS="${APP_NAMESPACE:-search-demo}"
APP_SERVICE="${APP_SERVICE:-search-demo}"
CM_NAME="${APP_TRAFFIC_CONFIGMAP:-search-app-traffic}"
if [[ -z "${RUN_ID:-}" ]]; then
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
  if [[ "$base" == http://127.0.0.1:* ]]; then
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
  if [[ "$base" == http://127.0.0.1:* ]]; then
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
    jq -n \
      --slurpfile before "$fa" \
      --slurpfile after "$fb" \
      '{
        window: { from: $before[0], to: $after[0] },
        failures_delta: (
          ($after[0].totals.failed // 0) - ($before[0].totals.failed // 0)
        ),
        retried_ok_delta: (
          ($after[0].totals["retried-ok"] // 0) - ($before[0].totals["retried-ok"] // 0)
        ),
        p95_after_ms: ($after[0].latency_ms.p95),
        p95_before_ms: ($before[0].latency_ms.p95)
      }' | tee "${RUNS_DIR}/app-stats-report-${a}-to-${b}.json"
    ;;
  -h|--help|"")
    usage
    [[ -n "$cmd" ]] || exit 1
    ;;
  *)
    die "unknown command: ${cmd}"
    ;;
esac