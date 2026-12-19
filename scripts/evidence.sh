#!/usr/bin/env bash
# Shared evidence helpers for failure/upgrade scenario scripts (source, do not execute).
set -euo pipefail

_EVIDENCE_SOURCED=1
EVIDENCE_DIR="${EVIDENCE_DIR:-}"

evidence_timestamp() {
  date -u +"%Y-%m-%dT%H:%M:%SZ"
}

evidence_init() {
  local run_id="$1" scenario_slug="$2" title="${3:-}"
  EVIDENCE_DIR="${REPO_ROOT}/docs/runs/${run_id}/scenario-${scenario_slug}"
  mkdir -p "${EVIDENCE_DIR}"
  export EVIDENCE_DIR
  {
    echo "# Scenario ${scenario_slug}"
    echo
    echo "- run_id: ${run_id}"
    echo "- started: $(evidence_timestamp)"
    [[ -n "$title" ]] && echo "- title: ${title}"
    echo
  } >"${EVIDENCE_DIR}/scenario-${scenario_slug}.md"
  evidence_log "initialized evidence at ${EVIDENCE_DIR}"
}

evidence_log() {
  local msg="$1"
  local line
  line="[$(evidence_timestamp)] ${msg}"
  echo "$line"
  if [[ -n "${EVIDENCE_DIR:-}" ]]; then
    echo "$line" >>"${EVIDENCE_DIR}/scenario.log"
  fi
}

evidence_append_md() {
  local block="$1"
  local md
  [[ -n "${EVIDENCE_DIR:-}" ]] || return 0
  md=$(find "${EVIDENCE_DIR}" -maxdepth 1 -name 'scenario-*.md' -print -quit)
  [[ -n "$md" ]] || return 0
  printf '%s\n' "$block" >>"$md"
}

evidence_write_meta() {
  local scenario_id="$1" name="$2"
  local out="${EVIDENCE_DIR}/run-meta.json"
  jq -n \
    --arg run_id "${RUN_ID}" \
    --arg scenario_id "$scenario_id" \
    --arg name "$name" \
    --arg ts "$(evidence_timestamp)" \
    --arg git_sha "$(git -C "${REPO_ROOT}" rev-parse HEAD 2>/dev/null || echo unknown)" \
    --arg branch "$(git -C "${REPO_ROOT}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)" \
    '{run_id: $run_id, scenario_id: $scenario_id, name: $name, captured_at: $ts, git_sha: $git_sha, branch: $branch}' \
    >"$out"
  ok "Wrote ${out}"
}

evidence_capture_kubectl() {
  local out="${EVIDENCE_DIR}/kubectl-stack.txt"
  {
    echo "=== $(evidence_timestamp) ==="
    kctl get elasticsearch,kibana,pods -n "${STACK_NAMESPACE:-elastic-stack}" -o wide 2>&1 || true
    echo ""
    kctl get applications.argoproj.io -n "${ARGOCD_NAMESPACE:-argocd}" 2>&1 || true
    echo ""
    kctl get pods -n "${STACK_NAMESPACE:-elastic-stack}" -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.phase}{"\t"}{.status.containerStatuses[0].state}{"\n"}{end}' 2>&1 || true
  } >>"$out"
  evidence_log "appended kubectl snapshot to ${out}"
}

evidence_capture_es_health() {
  local out="${EVIDENCE_DIR}/es-health.json"
  if es_api GET "/_cluster/health?pretty" >"${out}.tmp" 2>/dev/null; then
    mv "${out}.tmp" "$out"
    es_api GET "/_nodes/version?filter_path=nodes.*.version" >"${EVIDENCE_DIR}/es-node-versions.json" 2>/dev/null || true
    evidence_log "captured ES health to ${out}"
  else
    rm -f "${out}.tmp"
    evidence_log "skipped ES health (API unreachable)"
  fi
}

evidence_capture_argocd() {
  local out="${EVIDENCE_DIR}/argocd-app.txt"
  local app="${ARGOCD_APP_NAME:-eck-gitops}"
  local argocd_bin="${ARGOCD_BIN:-argocd}"
  if command -v "$argocd_bin" >/dev/null 2>&1; then
    {
      echo "=== $(evidence_timestamp) ==="
      "$argocd_bin" app get "$app" 2>&1 || true
    } >>"$out"
    evidence_log "appended Argo CD app status to ${out}"
  fi
}

evidence_capture_all() {
  evidence_capture_kubectl
  evidence_capture_es_health
  evidence_capture_argocd
}

evidence_traffic_offpeak() {
  if [[ -x "${REPO_ROOT}/scripts/traffic.sh" ]]; then
  RUN_ID="${RUN_ID}" "${REPO_ROOT}/scripts/traffic.sh" offpeak
    evidence_log "traffic mode: offpeak"
  fi
}

evidence_traffic_peak() {
  if [[ -x "${REPO_ROOT}/scripts/traffic.sh" ]]; then
    RUN_ID="${RUN_ID}" "${REPO_ROOT}/scripts/traffic.sh" peak
    evidence_log "traffic mode: peak"
  fi
}

evidence_traffic_pause() {
  if [[ -x "${REPO_ROOT}/scripts/traffic.sh" ]]; then
    RUN_ID="${RUN_ID}" "${REPO_ROOT}/scripts/traffic.sh" pause
    evidence_log "traffic mode: pause"
  fi
}

evidence_traffic_snapshot() {
  local label="$1"
  local stats_file="${REPO_ROOT}/docs/runs/${RUN_ID}/app-stats-${label}.json"
  local snapshot_log="${EVIDENCE_DIR}/traffic-snapshot-${label}.log"
  if [[ -n "${APP_URL:-}" ]]; then
    mkdir -p "$(dirname "$stats_file")"
    if curl -sf "${APP_URL%/}/stats" >"$stats_file"; then
      printf 'Wrote %s\n' "$stats_file" >"$snapshot_log"
    else
      printf 'Failed to fetch %s/stats\n' "${APP_URL%/}" >"$snapshot_log"
    fi
    return 0
  fi
  if [[ -x "${REPO_ROOT}/scripts/traffic.sh" ]]; then
    RUN_ID="${RUN_ID}" "${REPO_ROOT}/scripts/traffic.sh" snapshot "$label" \
      >"$snapshot_log" 2>&1 || true
  fi
}

evidence_traffic_report() {
  local a="$1" b="$2"
  local report="${EVIDENCE_DIR}/traffic-report-${a}-to-${b}.txt"
  if [[ -x "${REPO_ROOT}/scripts/traffic.sh" ]]; then
    RUN_ID="${RUN_ID}" "${REPO_ROOT}/scripts/traffic.sh" report "$a" "$b" | tee "$report" || true
  fi
}

evidence_install_traffic_trap() {
  local mode="${1:-peak}"
  trap '_evidence_trap_restore_traffic' EXIT
  evidence_log "installed traffic trap (restore: ${mode})"
  _EVIDENCE_TRAFFIC_RESTORE_MODE="$mode"
}

_evidence_trap_restore_traffic() {
  local mode="${_EVIDENCE_TRAFFIC_RESTORE_MODE:-peak}"
  case "$mode" in
    peak) evidence_traffic_peak || true ;;
    offpeak) evidence_traffic_offpeak || true ;;
    pause) evidence_traffic_pause || true ;;
    *) evidence_traffic_peak || true ;;
  esac
}

resolve_argocd_bin() {
  local argocd_bin="${ARGOCD_BIN:-argocd}"
  if command -v "$argocd_bin" >/dev/null 2>&1; then
    echo "$argocd_bin"
    return 0
  fi
  if [[ -x "${REPO_ROOT}/generated/bin/argocd" ]]; then
    echo "${REPO_ROOT}/generated/bin/argocd"
    return 0
  fi
  die "Argo CD CLI not found (make tools-argocd)"
}

scenario_resolve_run_id() {
  local from_arg="${1:-}"
  if [[ -n "$from_arg" ]]; then
    echo "${from_arg#scratch/}"
  elif [[ -n "${RUN_ID:-}" ]]; then
    echo "${RUN_ID#scratch/}"
  else
    date +%Y%m%d-%H%M%S
  fi
}