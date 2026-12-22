#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=scripts/evidence.sh disable=SC1091
source "${SCRIPT_DIR}/evidence.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"

# Bounded timeouts & progress reporting (all env-tunable, bash 3.2 compatible).
SCENARIO3_TIMEOUT="${SCENARIO3_TIMEOUT:-1200}"
SCENARIO3_STALL_TIMEOUT="${SCENARIO3_STALL_TIMEOUT:-180}"
SCENARIO3_RECOVER_TIMEOUT="${SCENARIO3_RECOVER_TIMEOUT:-600}"
SCENARIO3_RESTORE_TIMEOUT="${SCENARIO3_RESTORE_TIMEOUT:-600}"
SCENARIO3_STEP_TIMEOUT="${SCENARIO3_STEP_TIMEOUT:-180}"
SCENARIO3_PROGRESS_INTERVAL="${SCENARIO3_PROGRESS_INTERVAL:-30}"
SCENARIO3_CLEANUP_TIMEOUT="${SCENARIO3_CLEANUP_TIMEOUT:-120}"
FALLBACK_RESTORE="${SCENARIO3_FALLBACK_RESTORE:-1}"

scenario3_require_uint() {
  local name="$1" val="$2" allow_zero="${3:-0}"
  [[ "$val" =~ ^[0-9]+$ ]] || die "${name} must be a non-negative integer (got '${val}')"
  if [[ "$allow_zero" != "1" && "$val" -le 0 ]]; then
    die "${name} must be greater than 0 (got '${val}')"
  fi
}

scenario3_require_uint "SCENARIO3_TIMEOUT" "${SCENARIO3_TIMEOUT}"
scenario3_require_uint "SCENARIO3_STALL_TIMEOUT" "${SCENARIO3_STALL_TIMEOUT}"
scenario3_require_uint "SCENARIO3_RECOVER_TIMEOUT" "${SCENARIO3_RECOVER_TIMEOUT}"
scenario3_require_uint "SCENARIO3_RESTORE_TIMEOUT" "${SCENARIO3_RESTORE_TIMEOUT}"
scenario3_require_uint "SCENARIO3_STEP_TIMEOUT" "${SCENARIO3_STEP_TIMEOUT}"
scenario3_require_uint "SCENARIO3_PROGRESS_INTERVAL" "${SCENARIO3_PROGRESS_INTERVAL}" 1
scenario3_require_uint "SCENARIO3_CLEANUP_TIMEOUT" "${SCENARIO3_CLEANUP_TIMEOUT}"

SCENARIO3_START_EPOCH="$(date +%s)"
SCENARIO3_DEADLINE_EPOCH=$(( SCENARIO3_START_EPOCH + SCENARIO3_TIMEOUT ))
SCENARIO3_TIMED_OUT=0
SCENARIO3_ACTIVE_CMD_PID=""
SCENARIO3_THROTTLE_PUSHED=0
SCENARIO3_RECOVERY_PUSHED=0
SCENARIO3_ARGO_SYNC_STARTED=0
SCENARIO3_RECOVERED=0

export ES_API_CONNECT_TIMEOUT="${ES_API_CONNECT_TIMEOUT:-10}"
export ES_API_MAX_TIME="${ES_API_MAX_TIME:-60}"
export ARGOCD_VERIFY_PF="${ARGOCD_VERIFY_PF:-1}"

RUN_ID="$(scenario_resolve_run_id "${1:-}")"
export RUN_ID
ORIG_BRANCH="$(git -C "${REPO_ROOT}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)"
APP="${ARGOCD_APP_NAME:-eck-gitops}"
REV="scratch/${RUN_ID}"
VALUES_FILE="${REPO_ROOT}/charts/eck-stack/values.yaml"
PRE_THROTTLE_VALUES=""
ARGOCD_BIN=""

CURRENT_VER="$(current_es_version "es01")"
[[ -n "$CURRENT_VER" ]] || CURRENT_VER="$(catalog_baseline)"
export ES_VERSION_FROM="${ES_VERSION_FROM:-${CURRENT_VER}}"
TARGET_VER="${TARGET_VERSION:-${ES_VERSION_TO:-}}"
if [[ -z "${TARGET_VER}" ]]; then
  TARGET_VER="$(catalog_default_target "${CURRENT_VER}" upgrade)" || die "No valid upgrade target from ${CURRENT_VER}"
fi
export TARGET_VERSION="${TARGET_VER}"
export ES_VERSION_TO="${TARGET_VER}"

catalog_validate "${ES_VERSION_FROM}" "${ES_VERSION_TO}" upgrade >/dev/null \
  || die "Invalid upgrade path for Scenario 3: ${ES_VERSION_FROM} -> ${ES_VERSION_TO}"

scenario3_remaining_seconds() {
  local now rem
  now="$(date +%s)"
  rem=$(( SCENARIO3_DEADLINE_EPOCH - now ))
  if [[ "$rem" -lt 0 ]]; then
    rem=0
  fi
  printf '%s' "$rem"
}

scenario3_cap_timeout() {
  local requested="$1" rem
  rem="$(scenario3_remaining_seconds)"
  if [[ "$rem" -le 0 ]]; then
    printf '0'
  elif [[ "$rem" -lt "$requested" ]]; then
    printf '%s' "$rem"
  else
    printf '%s' "$requested"
  fi
}

scenario3_kill_tree() {
  local pid="${1:-}" child
  [[ -n "$pid" ]] || return 0
  if command -v pgrep >/dev/null 2>&1; then
    for child in $(pgrep -P "$pid" 2>/dev/null || true); do
      scenario3_kill_tree "$child"
    done
  fi
  kill -TERM "$pid" 2>/dev/null || true
  sleep 0.2 2>/dev/null || sleep 1
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
  fi
}

scenario3_emit_progress() {
  local label="$1" step_elapsed="$2" step_limit="$3"
  local total_elapsed total_rem argo_summary="" es_summary=""
  total_elapsed=$(( $(date +%s) - SCENARIO3_START_EPOCH ))
  total_rem="$(scenario3_remaining_seconds)"
  argo_summary="$(kctl --request-timeout=6s -n "${ARGOCD_NAMESPACE:-argocd}" get application "${APP}" \
    -o jsonpath='sync={.status.sync.status} health={.status.health.status} op={.status.operationState.phase}' 2>/dev/null || true)"
  es_summary="$(kctl --request-timeout=6s -n "${STACK_NAMESPACE:-elastic-stack}" get elasticsearch es01 \
    -o jsonpath='es01={.status.health}/{.status.phase}(v{.status.version})' 2>/dev/null || true)"
  log "Progress [${label}]: step=${step_elapsed}s/${step_limit}s total=${total_elapsed}s/${SCENARIO3_TIMEOUT}s (rem=${total_rem}s) ${argo_summary} ${es_summary}"
}

scenario3_argo_op_phase() {
  kctl --request-timeout=6s -n "${ARGOCD_NAMESPACE:-argocd}" get application "${APP}" \
    -o jsonpath='{.status.operationState.phase}' 2>/dev/null || true
}

scenario3_wait_argo_op_settled() {
  local limit="${1:-30}" waited=0 phase=""
  while [[ "$waited" -lt "$limit" ]]; do
    phase="$(scenario3_argo_op_phase)"
    case "$phase" in
      Running|Terminating)
        sleep 1
        waited=$(( waited + 1 ))
        ;;
      *)
        return 0
        ;;
    esac
  done
  warn "Argo CD operation on '${APP}' still in phase '${phase}' after ${limit}s"
  return 0
}

# Run a command bounded by both step budget and overall SCENARIO3_DEADLINE_EPOCH.
# Emits progress logs every SCENARIO3_PROGRESS_INTERVAL seconds while waiting.
scenario3_run_bounded() {
  local label="$1" budget="$2" capture_file="$3"
  shift 3

  local rem effective_timeout timed_out_reason="step"
  rem="$(scenario3_remaining_seconds)"
  if [[ "$rem" -le 0 ]]; then
    SCENARIO3_TIMED_OUT=1
    warn "Scenario 3 overall deadline (${SCENARIO3_TIMEOUT}s) reached before '${label}'"
    return 124
  fi
  effective_timeout="$budget"
  if [[ "$rem" -lt "$effective_timeout" ]]; then
    effective_timeout="$rem"
    timed_out_reason="scenario-deadline"
  fi

  local tmp_out="" cmd_pid rc=0 start_ts now elapsed next_progress printed_lines=0 total_lines phase
  start_ts="$(date +%s)"
  next_progress=$(( start_ts + SCENARIO3_PROGRESS_INTERVAL ))

  if [[ -n "$capture_file" ]]; then
    tmp_out="$(mktemp "${TMPDIR:-/tmp}/eck-s3-out.XXXXXX")"
    "$@" >"$tmp_out" 2>&1 &
    cmd_pid=$!
  else
    "$@" &
    cmd_pid=$!
  fi
  SCENARIO3_ACTIVE_CMD_PID="$cmd_pid"

  while kill -0 "$cmd_pid" 2>/dev/null; do
    if [[ -n "$tmp_out" && -f "$tmp_out" ]]; then
      total_lines="$(wc -l <"$tmp_out" | tr -d ' ')"
      if [[ "${total_lines:-0}" -gt "$printed_lines" ]]; then
        sed -n "$(( printed_lines + 1 )),${total_lines}p" "$tmp_out" | tee -a "$capture_file"
        printed_lines="$total_lines"
      fi
    fi

    now="$(date +%s)"
    elapsed=$(( now - start_ts ))
    if [[ "$elapsed" -ge "$effective_timeout" ]]; then
      if [[ "$timed_out_reason" == "scenario-deadline" ]]; then
        SCENARIO3_TIMED_OUT=1
        warn "Scenario 3 hard deadline (${SCENARIO3_TIMEOUT}s) exceeded during '${label}' after ${elapsed}s; terminating pid ${cmd_pid}"
      else
        warn "Step '${label}' reached time limit (${effective_timeout}s); terminating pid ${cmd_pid}"
      fi
      scenario3_kill_tree "$cmd_pid"
      wait "$cmd_pid" 2>/dev/null || true
      SCENARIO3_ACTIVE_CMD_PID=""
      if [[ -n "$tmp_out" && -f "$tmp_out" ]]; then
        if [[ "$printed_lines" -eq 0 ]]; then
          cat "$tmp_out"
          cat "$tmp_out" >>"$capture_file"
        else
          tail -n "+$(( printed_lines + 1 ))" "$tmp_out" | tee -a "$capture_file"
        fi
        rm -f "$tmp_out"
      fi
      return 124
    fi

    if [[ "$SCENARIO3_PROGRESS_INTERVAL" -gt 0 && "$now" -ge "$next_progress" ]]; then
      scenario3_emit_progress "$label" "$elapsed" "$effective_timeout"
      next_progress=$(( now + SCENARIO3_PROGRESS_INTERVAL ))
      if [[ "$label" == "argocd-wait-throttle" ]]; then
        phase="$(scenario3_argo_op_phase)"
        if [[ "$phase" == "Failed" || "$phase" == "Error" ]]; then
          warn "Argo CD sync operation already entered '${phase}' phase after ${elapsed}s; ending stall wait early"
          scenario3_kill_tree "$cmd_pid"
          wait "$cmd_pid" 2>/dev/null || true
          SCENARIO3_ACTIVE_CMD_PID=""
          if [[ -n "$tmp_out" && -f "$tmp_out" ]]; then
            tail -n "+$(( printed_lines + 1 ))" "$tmp_out" | tee -a "$capture_file"
            rm -f "$tmp_out"
          fi
          return 1
        fi
      fi
    fi

    sleep 0.2 2>/dev/null || sleep 1
  done

  wait "$cmd_pid" || rc=$?
  SCENARIO3_ACTIVE_CMD_PID=""
  if [[ -n "$tmp_out" && -f "$tmp_out" ]]; then
    if [[ "$printed_lines" -eq 0 ]]; then
      cat "$tmp_out"
      cat "$tmp_out" >>"$capture_file"
    else
      tail -n "+$(( printed_lines + 1 ))" "$tmp_out" | tee -a "$capture_file"
    fi
    rm -f "$tmp_out"
  fi
  return "$rc"
}

# Bounded helper for trap cleanup commands (uses independent cleanup budget, never SCENARIO3_DEADLINE_EPOCH).
scenario3_run_cleanup_cmd() {
  local limit="$1"
  shift
  local cpid start_ts now
  start_ts="$(date +%s)"
  "$@" &
  cpid=$!
  while kill -0 "$cpid" 2>/dev/null; do
    now="$(date +%s)"
    if [[ $(( now - start_ts )) -ge "$limit" ]]; then
      scenario3_kill_tree "$cpid"
      wait "$cpid" 2>/dev/null || true
      return 124
    fi
    sleep 0.2 2>/dev/null || sleep 1
  done
  wait "$cpid"
}

# Restore unthrottled Elasticsearch CPU settings in VALUES_FILE from PRE_THROTTLE_VALUES
# (falling back to healthy defaults "500m" / "2" if the base revision itself had 10m).
scenario3_restore_cpu_values() {
  local baseline_src="${PRE_THROTTLE_VALUES:-}"
  python3 - "${VALUES_FILE}" "${baseline_src}" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
baseline_arg = sys.argv[2]
lines = path.read_text(encoding="utf-8").splitlines()
if baseline_arg and Path(baseline_arg).is_file():
    baseline = Path(baseline_arg).read_text(encoding="utf-8").splitlines()
else:
    baseline = list(lines)

DEFAULTS = ('"500m"', '"2"')
CPU_RE = re.compile(r"^(\s*cpu:\s*)(.*)$")


def extract_es_cpu_lines(doc: list[str]) -> list[str]:
    found: list[str] = []
    in_es = False
    for raw in doc:
        if raw.startswith("elasticsearch:"):
            in_es = True
        elif raw and not raw[0].isspace() and raw.endswith(":"):
            in_es = False
        if in_es and raw.lstrip().startswith("cpu:"):
            m = CPU_RE.match(raw)
            if m:
                val = m.group(2).split("#", 1)[0].strip().strip("\"'")
                if val == "10m":
                    default_val = DEFAULTS[min(len(found), len(DEFAULTS) - 1)]
                    raw = f"{m.group(1)}{default_val}"
            found.append(raw)
    return found


replacements = iter(extract_es_cpu_lines(baseline))
out: list[str] = []
in_es = False
idx = 0
for line in lines:
    if line.startswith("elasticsearch:"):
        in_es = True
    elif line and not line[0].isspace() and line.endswith(":"):
        in_es = False
    if in_es and line.lstrip().startswith("cpu:"):
        try:
            line = next(replacements)
        except StopIteration:
            m = CPU_RE.match(line)
            prefix = m.group(1) if m else "      cpu: "
            line = f"{prefix}{DEFAULTS[min(idx, len(DEFAULTS) - 1)]}"
        idx += 1
    out.append(line)

path.write_text("\n".join(out) + "\n", encoding="utf-8")
PY
}

_scenario3_cleanup() {
  local cleanup_deadline step_cap cur
  cleanup_deadline=$(( $(date +%s) + SCENARIO3_CLEANUP_TIMEOUT ))

  if [[ -n "${SCENARIO3_ACTIVE_CMD_PID:-}" ]]; then
    scenario3_kill_tree "${SCENARIO3_ACTIVE_CMD_PID}"
    SCENARIO3_ACTIVE_CMD_PID=""
  fi

  if [[ "${SCENARIO3_RECOVERED}" -eq 0 ]] && [[ "${SCENARIO3_THROTTLE_PUSHED}" -eq 1 || "${SCENARIO3_ARGO_SYNC_STARTED}" -eq 1 ]]; then
    warn "Scenario 3 exiting before recovery completed; running emergency cleanup (budget ${SCENARIO3_CLEANUP_TIMEOUT}s)…"
    if [[ "${SCENARIO3_ARGO_SYNC_STARTED}" -eq 1 && -n "${ARGOCD_BIN:-}" ]]; then
      step_cap=$(( cleanup_deadline - $(date +%s) ))
      [[ "$step_cap" -gt 30 ]] && step_cap=30
      if [[ "$step_cap" -gt 0 ]]; then
        scenario3_run_cleanup_cmd "$step_cap" "${ARGOCD_BIN}" app terminate-op "${APP}" >/dev/null 2>&1 || true
        scenario3_wait_argo_op_settled 10 || true
      fi
    fi

    if [[ "${SCENARIO3_THROTTLE_PUSHED}" -eq 1 && "${SCENARIO3_RECOVERY_PUSHED}" -eq 0 ]]; then
      scenario3_restore_cpu_values >/dev/null 2>&1 || true
      git -C "${REPO_ROOT}" add "${VALUES_FILE}" >/dev/null 2>&1 || true
      git -C "${REPO_ROOT}" commit -m "scenario: emergency remove CPU throttle on exit (run ${RUN_ID})" >/dev/null 2>&1 || true
      if git -C "${REPO_ROOT}" remote get-url gitea >/dev/null 2>&1; then
        step_cap=$(( cleanup_deadline - $(date +%s) ))
        [[ "$step_cap" -gt 30 ]] && step_cap=30
        [[ "$step_cap" -gt 0 ]] && scenario3_run_cleanup_cmd "$step_cap" git -C "${REPO_ROOT}" push gitea "${REV}" >/dev/null 2>&1 || true
      fi
      SCENARIO3_RECOVERY_PUSHED=1
    fi

    if [[ "${SCENARIO3_ARGO_SYNC_STARTED}" -eq 1 && -n "${ARGOCD_BIN:-}" ]]; then
      step_cap=$(( cleanup_deadline - $(date +%s) ))
      [[ "$step_cap" -gt 30 ]] && step_cap=30
      if [[ "$step_cap" -gt 0 ]]; then
        scenario3_run_cleanup_cmd "$step_cap" "${ARGOCD_BIN}" app sync "${APP}" --prune --async >/dev/null 2>&1 || true
      fi
    fi
  fi

  rm -f "${PRE_THROTTLE_VALUES:-}" 2>/dev/null || true

  if [[ -n "${ORIG_BRANCH:-}" && "${ORIG_BRANCH}" != "HEAD" ]]; then
    cur="$(git -C "${REPO_ROOT}" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
    if [[ -n "$cur" && "$cur" != "${ORIG_BRANCH}" ]] && git -C "${REPO_ROOT}" diff --quiet 2>/dev/null; then
      git -C "${REPO_ROOT}" checkout "${ORIG_BRANCH}" >/dev/null 2>&1 || true
    fi
  fi

  scenario3_run_cleanup_cmd 30 _evidence_trap_restore_traffic || true
}

scenario3_fail_step() {
  local label="$1" limit="$2"
  if [[ "${SCENARIO3_TIMED_OUT}" -eq 1 ]]; then
    die "Scenario 3 exceeded hard overall deadline (${SCENARIO3_TIMEOUT}s) during ${label}"
  fi
  die "${label} failed or timed out (limit ${limit}s)"
}

evidence_init "$RUN_ID" "3" "Mid-upgrade verification failure"
evidence_write_meta "3" "mid-upgrade-fail"
evidence_install_traffic_trap peak
trap '_scenario3_cleanup' EXIT

# Flow events (docs/flow/CONTRACT.md).
flow_run_open gitops scenario "Scenario 3: upgrade stalls mid-roll" scenario=mid-upgrade-fail \
  "from=${ES_VERSION_FROM}" "to=${ES_VERSION_TO}" "command=make scenario-mid-upgrade-fail" \
  "plan=$(flow_gitops_plan_scenario mid-upgrade-fail "${ES_VERSION_TO}")"
flow_run_guard
flow_step_start evidence-start ""
scenario3_run_bounded "traffic-offpeak" "${SCENARIO3_STEP_TIMEOUT}" "" evidence_traffic_offpeak \
  || scenario3_fail_step "traffic-offpeak" "${SCENARIO3_STEP_TIMEOUT}"
scenario3_run_bounded "traffic-snapshot-pre" "${SCENARIO3_STEP_TIMEOUT}" "" evidence_traffic_snapshot pre \
  || warn "Pre-upgrade traffic snapshot timed out; continuing"
flow_step_end evidence-start ok

log "Scenario 3: upgrade ${ES_VERSION_FROM} -> ${ES_VERSION_TO} with CPU throttle (deadline=${SCENARIO3_TIMEOUT}s, stall=${SCENARIO3_STALL_TIMEOUT}s, progress=${SCENARIO3_PROGRESS_INTERVAL}s)"
flow_step_start preflight "" "command=bash scripts/upgrade_preflight.sh"
scenario3_run_bounded "preflight" "${SCENARIO3_STEP_TIMEOUT}" "" bash "${SCRIPT_DIR}/upgrade_preflight.sh" \
  || scenario3_fail_step "Preflight" "${SCENARIO3_STEP_TIMEOUT}"
flow_step_end preflight ok

flow_step_start snapshot "" "command=bash scripts/upgrade_snapshot.sh"
ES_API_MAX_TIME="${SCENARIO3_STEP_TIMEOUT}" \
  scenario3_run_bounded "snapshot" "${SCENARIO3_STEP_TIMEOUT}" "" bash "${SCRIPT_DIR}/upgrade_snapshot.sh" \
  || scenario3_fail_step "Upgrade snapshot" "${SCENARIO3_STEP_TIMEOUT}"
flow_step_end snapshot ok

flow_step_start scratch-branch "" "command=bash scripts/scratch_branch.sh ${RUN_ID}"
DESIRED_REF="$(argo_current_revision)"
SCRATCH_BASE_REF="${DESIRED_REF}" \
  scenario3_run_bounded "scratch-branch" "${SCENARIO3_STEP_TIMEOUT}" "" bash "${SCRIPT_DIR}/scratch_branch.sh" "${RUN_ID}" \
  || scenario3_fail_step "Creating scratch branch" "${SCENARIO3_STEP_TIMEOUT}"
cd "${REPO_ROOT}"
flow_step_end scratch-branch ok "detail=scratch/${RUN_ID} from ${DESIRED_REF}"

flow_step_start git-push ""
log "Bump to ${ES_VERSION_TO} (hook target=es01) and throttle elasticsearch CPU limits in one commit"
PRE_THROTTLE_VALUES="$(mktemp "${TMPDIR:-/tmp}/eck-s3-values.XXXXXX")"
cp "${VALUES_FILE}" "${PRE_THROTTLE_VALUES}"
python3 "${REPO_ROOT}/scripts/version_catalog.py" bump-values "${VALUES_FILE}" "es01" "${ES_VERSION_TO}" --hook-target-cluster es01 >/dev/null
sed -i.bak -E '/^elasticsearch:/,/^kibana:/ s/^([[:space:]]*cpu:[[:space:]]*).*/\110m/' "${VALUES_FILE}"
rm -f "${VALUES_FILE}.bak"

git add "${VALUES_FILE}"
git commit -m "scenario: upgrade ${ES_VERSION_FROM} -> ${ES_VERSION_TO} with CPU throttle (run ${RUN_ID})"
if git remote get-url gitea >/dev/null 2>&1; then
  scenario3_run_bounded "git-push-throttle" "${SCENARIO3_STEP_TIMEOUT}" "" git push -u gitea "${REV}" \
    || scenario3_fail_step "Pushing throttled values to gitea" "${SCENARIO3_STEP_TIMEOUT}"
fi
SCENARIO3_THROTTLE_PUSHED=1
flow_step_end git-push ok "detail=${ES_VERSION_FROM} -> ${ES_VERSION_TO} with a CPU throttle on scratch/${RUN_ID}"

flow_step_start argocd-sync "" "command=argocd app sync ${APP} --prune --async"
ARGOCD_BIN="$(resolve_argocd_bin)"
export ARGOCD_BIN
scenario3_run_bounded "argocd-login" "${SCENARIO3_STEP_TIMEOUT}" "" bash "${SCRIPT_DIR}/argocd_login.sh" \
  || scenario3_fail_step "Argo CD login" "${SCENARIO3_STEP_TIMEOUT}"

scenario3_run_bounded "argocd-app-set" "${SCENARIO3_STEP_TIMEOUT}" "" "${ARGOCD_BIN}" app set "$APP" --revision "$REV" \
  || scenario3_fail_step "Setting Argo CD revision to ${REV}" "${SCENARIO3_STEP_TIMEOUT}"
SCENARIO3_ARGO_SYNC_STARTED=1

log "Triggering async sync with CPU throttle (expect stall within ${SCENARIO3_STALL_TIMEOUT}s)"
: >"${EVIDENCE_DIR}/argocd-sync-throttle.txt"
set +e
scenario3_run_bounded "argocd-sync-start" "${SCENARIO3_STEP_TIMEOUT}" \
  "${EVIDENCE_DIR}/argocd-sync-throttle.txt" \
  "${ARGOCD_BIN}" app sync "$APP" --prune --async
SYNC_RC=$?
if [[ "$SCENARIO3_TIMED_OUT" -eq 1 ]]; then
  set -e
  flow_step_end argocd-sync failed "detail=scenario deadline (${SCENARIO3_TIMEOUT}s) exceeded starting sync"
  die "Scenario 3 exceeded hard overall deadline (${SCENARIO3_TIMEOUT}s) while starting Argo CD sync"
fi
if [[ "$SYNC_RC" -eq 0 ]]; then
  STALL_BUDGET="$(scenario3_cap_timeout "${SCENARIO3_STALL_TIMEOUT}")"
  if [[ "$STALL_BUDGET" -le 0 ]]; then
    set -e
    flow_step_end argocd-sync failed "detail=scenario deadline (${SCENARIO3_TIMEOUT}s) exceeded before stall wait"
    die "Scenario 3 exceeded hard overall deadline (${SCENARIO3_TIMEOUT}s) before stall wait"
  fi
  scenario3_run_bounded "argocd-wait-throttle" "${STALL_BUDGET}" \
    "${EVIDENCE_DIR}/argocd-sync-throttle.txt" \
    "${ARGOCD_BIN}" app wait "$APP" --sync --health --timeout "${STALL_BUDGET}"
  WAIT_RC=$?
else
  WAIT_RC="$SYNC_RC"
fi
set -e

if [[ "$SCENARIO3_TIMED_OUT" -eq 1 ]]; then
  flow_step_end argocd-sync failed "detail=scenario deadline (${SCENARIO3_TIMEOUT}s) exceeded during throttled sync"
  die "Scenario 3 exceeded hard overall deadline (${SCENARIO3_TIMEOUT}s) during throttled sync"
fi

scenario3_run_bounded "evidence-mid" "${SCENARIO3_STEP_TIMEOUT}" "" evidence_capture_all || true

if [[ "$WAIT_RC" -ne 0 ]]; then
  log "Sync/verify stalled or failed as expected (rc=${WAIT_RC}); terminating operation and removing throttle config"
  flow_step_end argocd-sync failed "detail=the sync did not become healthy within ${SCENARIO3_STALL_TIMEOUT}s, as this scenario expects"
  flow_step_start terminate-sync "" "command=argocd app terminate-op ${APP}"
  : >"${EVIDENCE_DIR}/argocd-terminate.txt"
  set +e
  scenario3_run_bounded "argocd-terminate" 60 \
    "${EVIDENCE_DIR}/argocd-terminate.txt" \
    "${ARGOCD_BIN}" app terminate-op "$APP"
  TERM_RC=$?
  set -e
  if [[ "$TERM_RC" -eq 0 ]]; then
    scenario3_wait_argo_op_settled 30
  fi
  flow_step_end terminate-sync ok
else
  warn "Sync reached healthy unexpectedly; still removing throttle config for drill"
  flow_step_end argocd-sync ok "detail=the sync became healthy, which this scenario does not expect"
  flow_step_end terminate-sync skipped "detail=there was no stuck sync to terminate"
fi

flow_step_start git-recover ""
log "Committing recovery values: keep ${ES_VERSION_TO}, restore normal Elasticsearch CPU"
scenario3_restore_cpu_values
git add "${VALUES_FILE}"
git commit -m "scenario: remove CPU throttle after failed upgrade (run ${RUN_ID})"
if git remote get-url gitea >/dev/null 2>&1; then
  scenario3_run_bounded "git-push-recover" "${SCENARIO3_STEP_TIMEOUT}" "" git push gitea "$REV" \
    || scenario3_fail_step "Pushing recovery values to gitea" "${SCENARIO3_STEP_TIMEOUT}"
fi
SCENARIO3_RECOVERY_PUSHED=1
flow_step_end git-recover ok "detail=${ES_VERSION_TO} with normal CPU on ${REV}"

flow_step_start rollback-sync "" "command=bash scripts/upgrade_sync.sh ${RUN_ID}"
RECOVER_BUDGET="$(scenario3_cap_timeout "${SCENARIO3_RECOVER_TIMEOUT}")"
if [[ "$RECOVER_BUDGET" -le 0 ]]; then
  flow_step_end rollback-sync failed "detail=scenario deadline (${SCENARIO3_TIMEOUT}s) reached before recovery sync"
  die "Scenario 3 exceeded hard overall deadline (${SCENARIO3_TIMEOUT}s) before recovery sync"
fi
set +e
ARGOCD_SYNC_TIMEOUT="${RECOVER_BUDGET}" ARGOCD_WAIT_TIMEOUT="${RECOVER_BUDGET}" \
  scenario3_run_bounded "rollback-sync" "${RECOVER_BUDGET}" "" \
  bash "${SCRIPT_DIR}/upgrade_sync.sh" "${RUN_ID}"
RECOVER_RC=$?
set -e
if [[ "$RECOVER_RC" -eq 0 ]]; then
  SCENARIO3_RECOVERED=1
  flow_step_end rollback-sync ok
else
  flow_step_end rollback-sync failed "detail=the re-sync did not become healthy within ${RECOVER_BUDGET}s (exit code ${RECOVER_RC})"
fi
if [[ "$SCENARIO3_TIMED_OUT" -eq 1 ]]; then
  die "Scenario 3 exceeded hard overall deadline (${SCENARIO3_TIMEOUT}s) during recovery sync"
fi
scenario3_run_bounded "evidence-post-recover" "${SCENARIO3_STEP_TIMEOUT}" "" evidence_capture_all || true

if [[ "$RECOVER_RC" -ne 0 ]]; then
  warn "Re-sync after revert did not reach healthy (rc=${RECOVER_RC})"
  if [[ "$FALLBACK_RESTORE" == "1" ]]; then
    RESTORE_BUDGET="$(scenario3_cap_timeout "${SCENARIO3_RESTORE_TIMEOUT}")"
    if [[ "$RESTORE_BUDGET" -le 0 ]]; then
      die "Scenario 3 exceeded hard overall deadline (${SCENARIO3_TIMEOUT}s) before restore-rollback fallback"
    fi
    log "Falling back to restore rollback path (scenario 4, timeout=${RESTORE_BUDGET}s)"
    evidence_append_md $'- Fallback: invoking restore_rollback.sh\n'
    flow_step_start restore-rollback "Restore the pre-upgrade snapshot (fallback)" \
      actor=elasticsearch target=es01-rollback "command=bash scripts/restore_rollback.sh"
    if ! scenario3_run_bounded "restore-rollback" "${RESTORE_BUDGET}" "" bash "${SCRIPT_DIR}/restore_rollback.sh"; then
      flow_step_end restore-rollback failed "detail=restore_rollback.sh failed or timed out (${RESTORE_BUDGET}s)"
      scenario3_fail_step "Restore rollback fallback" "${RESTORE_BUDGET}"
    fi
    SCENARIO3_RECOVERED=1
    flow_step_end restore-rollback ok
    flow_run_result rolled-back
  else
    die "Cluster unsafe after failed recovery sync (rc=${RECOVER_RC}) and SCENARIO3_FALLBACK_RESTORE=0"
  fi
else
  HEALTH="$(es_api GET "/_cluster/health" | jq -r '.status // "unknown"')"
  ok "Cluster health after config recovery: ${HEALTH}"
fi

flow_step_start evidence ""
if [[ -n "${ORIG_BRANCH}" && "${ORIG_BRANCH}" != "HEAD" ]]; then
  if git -C "${REPO_ROOT}" diff --quiet 2>/dev/null; then
    git -C "${REPO_ROOT}" checkout "${ORIG_BRANCH}" >/dev/null 2>&1 || true
  fi
fi
scenario3_run_bounded "traffic-snapshot-post" "${SCENARIO3_STEP_TIMEOUT}" "" evidence_traffic_snapshot post || true
scenario3_run_bounded "traffic-report" "${SCENARIO3_STEP_TIMEOUT}" "" evidence_traffic_report pre post || true
evidence_append_md $'- Result: PASS (mid-upgrade failure handled via terminate + config recovery)\n'
flow_step_end evidence ok
ok "Scenario 3 complete — evidence in ${EVIDENCE_DIR}"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
