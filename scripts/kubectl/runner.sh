#!/usr/bin/env bash
# Step runner for the kubectl path's multi-step targets (make kubectl-up, kubectl-upgrade,
# kubectl-rollback, kubectl-rollback-restore and the scenarios).
#
# Source this after lib.sh. A target describes its run as a plan: a JSON array
# of steps, each of which is one stage script that an engineer could also run
# by hand through its own make target.
#
#   {
#     "id":      "snapshot",                   step id in the flow events
#     "title":   "Take pre-upgrade snapshot",
#     "actor":   "elasticsearch",              who does the work (docs/flow/CONTRACT.md)
#     "target":  "es01",                       optional: what it acts on
#     "explain": "What the step does and why", shown at a gate and in the UI
#     "run":     "make kubectl-upgrade-snapshot", the same step by hand
#     "script":  "upgrade.sh",                 file under scripts/kubectl
#     "args":    ["step", "snapshot"],         optional
#     "env":     {"KEY": "value"},             optional, for this step only
#     "expect":  "failed"                      optional: the step is meant to fail
#   }
#
#   runner_start <kind> <title> [scenario=..] [from=..] [to=..] [command=..]
#   runner_run_all
#   runner_finish <ok|rolled-back> <detail>
#
# The runner emits run.start (with the whole plan), step.start / step.end for
# every step and run.end. When a step fails the remaining steps are recorded as
# skipped and the run ends as failed. A step marked "expect": "failed" is part
# of a scenario: its failure is recorded and the run carries on; if it succeeds
# instead, the scenario stops, because what it set out to show did not happen.
#
# GATED=1 stops before each step, says what it is about to do and why, and
# waits for the engineer. GATED_YES=1 answers every gate.
# shellcheck disable=SC2034,SC2153

RUNNER_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER_PLAN="${RUNNER_PLAN:-[]}"
RUNNER_GATED="${RUNNER_GATED:-${GATED:-0}}"
RUNNER_LABEL="${RUNNER_LABEL:-this run}"
RUNNER_FAIL_HINT="${RUNNER_FAIL_HINT:-}"
RUNNER_OPEN=0
RUNNER_CURRENT=""
RUNNER_STARTED=0
RUNNER_RUN_DIR=""
RUNNER_STEP_IDS=()

# runner_public_plan: the plan as published in run.start (contract fields only).
runner_public_plan() {
  printf '%s' "${RUNNER_PLAN}" | jq -c '[.[] | {id, title, actor, target, explain, expect}
    | with_entries(select(.value != null and .value != ""))]'
}

runner_step_field() {
  printf '%s' "${RUNNER_PLAN}" | jq -r --arg id "$1" --arg f "$2" '.[] | select(.id == $id) | .[$f] // empty'
}

# Record every step after <id> as skipped, so a run that stops still accounts
# for its whole plan.
runner_skip_after() {
  local stopped="$1" reason="$2" id seen=0
  for id in ${RUNNER_STEP_IDS[@]+"${RUNNER_STEP_IDS[@]}"}; do
    if [[ "${seen}" -eq 1 ]]; then
      flow_step_end "${id}" skipped "detail=not run: ${reason}"
      printf '%s\t%s\t%s\t%s\n' "${id}" skipped "-" "not run: ${reason}" >>"${RUNNER_RUN_DIR}/steps.tsv"
    fi
    if [[ "${id}" == "${stopped}" ]]; then
      seen=1
    fi
  done
}

runner_exit_trap() {
  local rc=$?
  rm -f "${KUBECTL_STEP_DETAIL_FILE:-}"
  if [[ "${RUNNER_OPEN}" -eq 1 ]]; then
    if [[ -n "${RUNNER_CURRENT}" ]]; then
      flow_step_end "${RUNNER_CURRENT}" failed "detail=interrupted (exit code ${rc})"
      runner_skip_after "${RUNNER_CURRENT}" "step ${RUNNER_CURRENT} was interrupted"
    fi
    flow_run_end failed "detail=${RUNNER_LABEL} stopped at step ${RUNNER_CURRENT:-none} (exit code ${rc})"
    RUNNER_OPEN=0
  fi
  exit "${rc}"
}

# runner_start <kind> <title> [key=value ...]
runner_start() {
  local kind="$1" title="$2" id
  shift 2
  RUN_ID="${RUN_ID:-$(date +%Y%m%d-%H%M%S)}"
  export RUN_ID
  RUNNER_RUN_DIR="${KUBECTL_RUNS_DIR}/${RUN_ID}"
  mkdir -p "${RUNNER_RUN_DIR}"
  : >"${RUNNER_RUN_DIR}/steps.tsv"
  KUBECTL_RUN_DIR="${RUNNER_RUN_DIR}"
  KUBECTL_STEP_DETAIL_FILE="$(mktemp -t kubectl-step-detail.XXXXXX)"
  export KUBECTL_RUN_DIR KUBECTL_STEP_DETAIL_FILE

  # Read the ids first: the steps must not inherit the plan as their stdin.
  RUNNER_STEP_IDS=()
  while IFS= read -r id; do
    RUNNER_STEP_IDS+=("${id}")
  done < <(printf '%s' "${RUNNER_PLAN}" | jq -r '.[].id')

  RUNNER_STARTED="$(date +%s)"
  trap runner_exit_trap EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  flow_run_start kubectl "${kind}" "${title}" "run_id=${RUN_ID}" "plan=$(runner_public_plan)" actor=engineer "$@"
  RUNNER_OPEN=1
}

# runner_stop <step id> <exit code> <reason>: end the run as failed and exit.
runner_stop() {
  local id="$1" rc="$2" reason="$3"
  runner_skip_after "${id}" "${reason}"
  flow_run_end failed "detail=${RUNNER_LABEL}: ${reason}"
  RUNNER_OPEN=0
  RUNNER_CURRENT=""
  echo -e "${RED}[$(date +%H:%M:%S)] ✗${RESET} ${RUNNER_LABEL}: ${reason}" >&2
  if [[ -n "${RUNNER_FAIL_HINT}" ]]; then
    echo -e "${RUNNER_FAIL_HINT}" >&2
  fi
  exit "${rc}"
}

# runner_gate <step id>: in a gated run, explain the step and wait.
runner_gate() {
  local id="$1" answer
  [[ "${RUNNER_GATED}" == "1" ]] || return 0
  echo ""
  echo -e "${YELLOW}GATE${RESET}  next: $(runner_step_field "${id}" title)"
  runner_step_field "${id}" explain | fold -s -w 96 | sed 's/^/      /'
  echo "      by hand: $(runner_step_field "${id}" run)"
  if [[ "${GATED_YES:-0}" == "1" ]]; then
    log "GATED_YES=1 — continuing"
    return 0
  fi
  if [[ ! -t 0 ]]; then
    warn "A gated run needs a terminal to confirm each step (or GATED_YES=1)"
    return 1
  fi
  read -r -p "      Press ENTER or y to run this step, anything else to stop here: " answer
  case "${answer}" in
    "" | y | Y | yes) return 0 ;;
    *) return 1 ;;
  esac
}

# runner_step <step id>
runner_step() {
  local id="$1" title actor target run script expect started rc=0 detail elapsed line
  local args=() env_args=()
  title="$(runner_step_field "${id}" title)"
  actor="$(runner_step_field "${id}" actor)"
  target="$(runner_step_field "${id}" target)"
  run="$(runner_step_field "${id}" run)"
  script="$(runner_step_field "${id}" script)"
  expect="$(runner_step_field "${id}" expect)"
  while IFS= read -r line; do
    [[ -n "${line}" ]] && args+=("${line}")
  done < <(printf '%s' "${RUNNER_PLAN}" | jq -r --arg id "${id}" '.[] | select(.id == $id) | .args // [] | .[]')
  while IFS= read -r line; do
    [[ -n "${line}" ]] && env_args+=("${line}")
  done < <(printf '%s' "${RUNNER_PLAN}" | jq -r --arg id "${id}" \
    '.[] | select(.id == $id) | .env // {} | to_entries[] | "\(.key)=\(.value)"')

  if ! runner_gate "${id}"; then
    flow_step_end "${id}" skipped "detail=stopped at the gate by the engineer"
    printf '%s\t%s\t%s\t%s\n' "${id}" skipped "-" "stopped at the gate" >>"${RUNNER_RUN_DIR}/steps.tsv"
    runner_stop "${id}" 1 "stopped at the gate before step ${id}"
  fi

  echo ""
  echo -e "${CYAN}━━ ${title}  (${run}) ━━${RESET}"
  RUNNER_CURRENT="${id}"
  : >"${KUBECTL_STEP_DETAIL_FILE}"
  flow_step_start "${id}" "${title}" "actor=${actor}" "target=${target}" "command=${run}"
  started="$(date +%s)"
  env "KUBECTL_FLOW_STEP=${id}" ${env_args[@]+"${env_args[@]}"} \
    bash "${RUNNER_SCRIPT_DIR}/${script}" ${args[@]+"${args[@]}"} || rc=$?
  elapsed="$(kc_fmt_duration $(($(date +%s) - started)))"
  detail="$(tail -n 1 "${KUBECTL_STEP_DETAIL_FILE}" 2>/dev/null || true)"
  RUNNER_CURRENT=""

  if [[ "${expect}" == "failed" ]]; then
    if [[ "${rc}" -ne 0 ]]; then
      detail="${detail:-failed as expected (exit code ${rc})}"
      flow_step_end "${id}" failed "detail=${detail} (${elapsed})"
      printf '%s\t%s\t%s\t%s\n' "${id}" "failed (expected)" "${elapsed}" "${detail}" >>"${RUNNER_RUN_DIR}/steps.tsv"
      ok "Step '${id}' failed as the scenario intends: ${detail}"
      return 0
    fi
    flow_step_end "${id}" ok "detail=${detail:-done} (${elapsed}) — but this step was expected to fail"
    printf '%s\t%s\t%s\t%s\n' "${id}" "ok (unexpected)" "${elapsed}" "${detail}" >>"${RUNNER_RUN_DIR}/steps.tsv"
    runner_stop "${id}" 1 "step ${id} was expected to fail and did not"
  fi

  if [[ "${rc}" -eq 0 ]]; then
    flow_step_end "${id}" ok "detail=${detail:-done} (${elapsed})"
    printf '%s\t%s\t%s\t%s\n' "${id}" ok "${elapsed}" "${detail:-done}" >>"${RUNNER_RUN_DIR}/steps.tsv"
    return 0
  fi
  detail="${detail:-${run} failed}"
  flow_step_end "${id}" failed "detail=${detail} (exit code ${rc}, ${elapsed})"
  printf '%s\t%s\t%s\t%s\n' "${id}" failed "${elapsed}" "${detail}" >>"${RUNNER_RUN_DIR}/steps.tsv"
  runner_stop "${id}" "${rc}" "step ${id} failed — ${detail}"
}

runner_run_all() {
  local id
  for id in ${RUNNER_STEP_IDS[@]+"${RUNNER_STEP_IDS[@]}"}; do
    runner_step "${id}"
  done
}

# runner_elapsed: time since runner_start, as "4m07s".
runner_elapsed() {
  kc_fmt_duration $(($(date +%s) - RUNNER_STARTED))
}

# runner_summary: the steps of this run with their results.
runner_summary() {
  echo ""
  echo -e "${CYAN}── Steps of run ${RUN_ID} ──${RESET}"
  awk -F'\t' '{printf "  %-24s %-18s %-7s %s\n", $1, $2, $3, $4}' "${RUNNER_RUN_DIR}/steps.tsv"
}

# runner_finish <ok|rolled-back> <detail>
runner_finish() {
  local status="$1" detail="$2"
  flow_run_end "${status}" "detail=${detail}"
  RUNNER_OPEN=0
  runner_summary
  echo ""
  ok "${detail}"
  echo "  Run files: ${RUNNER_RUN_DIR#"${REPO_ROOT}"/}"
}
