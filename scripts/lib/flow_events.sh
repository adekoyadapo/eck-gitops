#!/usr/bin/env bash
# Flow step events for the live upgrade visualisation (see docs/flow/CONTRACT.md).
#
# Source this file, then call the flow_* functions. Every call appends one JSON
# line to generated/flow/events.jsonl. Emitting is best-effort: these functions
# never fail or abort the calling script, and do nothing if jq is missing or
# FLOW_EVENTS=0.
#
#   flow_run_start helm upgrade "Upgrade 8.19.5 -> 8.19.26" from=8.19.5 to=8.19.26 plan="$PLAN_JSON"
#   flow_step_start snapshot "Take pre-upgrade snapshot" actor=elasticsearch target=es01
#   flow_step_end   snapshot ok detail="snapshot pre-upgrade-2026.12.20 SUCCESS"
#   flow_note       roll "es01-es-data-1 rejoined on 8.19.26" actor=eck-operator target=es01-es-data-1
#   flow_step       verify "Verify versions and doc counts" actor=make -- bash scripts/helm/verify.sh
#   flow_run_end    ok
#
# Extra fields are key=value arguments: actor, target, detail, command, data
# (a JSON object), and for flow_run_start also scenario, from, to, run_id and
# plan (a JSON array of {id,title,actor,target?,explain?}).

_flow_repo_root() {
  if [[ -n "${REPO_ROOT:-}" ]]; then
    printf '%s' "${REPO_ROOT}"
  else
    (cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
  fi
}

_flow_dir() {
  printf '%s' "${FLOW_DIR:-$(_flow_repo_root)/generated/flow}"
}

_flow_events_file() {
  printf '%s' "${FLOW_EVENTS_FILE:-$(_flow_dir)/events.jsonl}"
}

# Adopt the open run recorded on disk when the caller has no run in its env
# (for example a step run as its own `make` invocation).
_flow_load_run() {
  [[ -z "${FLOW_RUN_ID:-}" ]] || return 0
  local marker line
  marker="$(_flow_dir)/current_run"
  if [[ -f "${marker}" ]]; then
    line="$(head -n 1 "${marker}" 2>/dev/null || true)"
    FLOW_RUN_ID="${line%% *}"
    FLOW_NAME="${line#* }"
  fi
  if [[ -z "${FLOW_RUN_ID:-}" ]]; then
    FLOW_RUN_ID="adhoc-$(date +%Y%m%d)"
    FLOW_NAME="${FLOW_NAME:-unknown}"
  fi
  return 0
}

# _flow_emit <type> <step> <title> <status> [key=value ...]
_flow_emit() {
  [[ "${FLOW_EVENTS:-1}" == "1" ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0

  local type="$1" step="$2" title="$3" status="$4"
  shift 4 || true
  local actor="" target="" detail="" command="" data="null" kv key val file
  for kv in "$@"; do
    key="${kv%%=*}"
    val="${kv#*=}"
    case "${key}" in
      actor)   actor="${val}" ;;
      target)  target="${val}" ;;
      detail)  detail="${val}" ;;
      command) command="${val}" ;;
      data)    data="${val}" ;;
      *) ;;
    esac
  done
  # A malformed data payload must not lose the event.
  if ! printf '%s' "${data}" | jq -e 'type == "object" or type == "null"' >/dev/null 2>&1; then
    data="null"
  fi

  _flow_load_run
  file="$(_flow_events_file)"
  mkdir -p "$(dirname "${file}")" 2>/dev/null || return 0
  jq -nc \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg flow "${FLOW_NAME:-unknown}" \
    --arg run_id "${FLOW_RUN_ID}" \
    --arg type "${type}" \
    --arg step "${step}" \
    --arg title "${title}" \
    --arg status "${status}" \
    --arg actor "${actor}" \
    --arg target "${target}" \
    --arg detail "${detail}" \
    --arg command "${command}" \
    --argjson data "${data}" \
    '{v: 1, ts: $ts, flow: $flow, run_id: $run_id, type: $type}
     + ({step: $step, title: $title, status: $status, actor: $actor,
         target: $target, detail: $detail, command: $command}
        | with_entries(select(.value != "")))
     + (if $data == null then {} else {data: $data} end)' \
    >>"${file}" 2>/dev/null || true
  return 0
}

# flow_run_start <flow> <kind> <title> [scenario=..] [from=..] [to=..] [plan=<json array>] [run_id=..] [key=value ...]
flow_run_start() {
  local flow="${1:-unknown}" kind="${2:-run}" title="${3:-}"
  shift 3 2>/dev/null || shift $#
  local scenario="" from="" to="" plan="[]" run_id="" extra=() kv data
  for kv in "$@"; do
    case "${kv%%=*}" in
      scenario) scenario="${kv#*=}" ;;
      from)     from="${kv#*=}" ;;
      to)       to="${kv#*=}" ;;
      plan)     plan="${kv#*=}" ;;
      run_id)   run_id="${kv#*=}" ;;
      data)     ;;
      *)        extra+=("${kv}") ;;
    esac
  done
  command -v jq >/dev/null 2>&1 || return 0
  printf '%s' "${plan}" | jq -e 'type == "array"' >/dev/null 2>&1 || plan="[]"

  FLOW_NAME="${flow}"
  FLOW_RUN_ID="${run_id:-${RUN_ID:-$(date +%Y%m%d-%H%M%S)}}"
  export FLOW_NAME FLOW_RUN_ID

  if [[ "${FLOW_EVENTS:-1}" == "1" ]]; then
    mkdir -p "$(_flow_dir)" 2>/dev/null &&
      printf '%s %s\n' "${FLOW_RUN_ID}" "${FLOW_NAME}" >"$(_flow_dir)/current_run" 2>/dev/null || true
  fi

  data="$(jq -nc --arg kind "${kind}" --arg scenario "${scenario}" --arg from "${from}" \
    --arg to "${to}" --argjson plan "${plan}" \
    '({kind: $kind, scenario: $scenario, from: $from, to: $to}
      | with_entries(select(.value != ""))) + {plan: $plan}' 2>/dev/null || echo '{}')"
  _flow_emit run.start "" "${title}" running ${extra[@]+"${extra[@]}"} "data=${data}"
  return 0
}

# flow_run_end <ok|failed|rolled-back> [key=value ...]
flow_run_end() {
  local status="${1:-ok}"
  shift 2>/dev/null || true
  _flow_emit run.end "" "" "${status}" "$@"
  rm -f "$(_flow_dir)/current_run" 2>/dev/null || true
  return 0
}

# flow_step_start <step> <title> [key=value ...]
flow_step_start() {
  local step="${1:-}" title="${2:-}"
  shift 2 2>/dev/null || shift $#
  _flow_emit step.start "${step}" "${title}" running "$@"
  return 0
}

# flow_step_end <step> <ok|failed|skipped|rolled-back> [key=value ...]
flow_step_end() {
  local step="${1:-}" status="${2:-ok}"
  shift 2 2>/dev/null || shift $#
  _flow_emit step.end "${step}" "" "${status}" "$@"
  return 0
}

# flow_note <step> <detail> [key=value ...]
flow_note() {
  local step="${1:-}" detail="${2:-}"
  shift 2 2>/dev/null || shift $#
  _flow_emit note "${step}" "" "" "detail=${detail}" "$@"
  return 0
}

# flow_step <step> <title> [key=value ...] -- <command> [args ...]
# Runs the command between step.start and step.end and returns its exit code.
flow_step() {
  local step="${1:-}" title="${2:-}" rc=0
  shift 2 2>/dev/null || shift $#
  local fields=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do
    fields+=("$1")
    shift
  done
  [[ "${1:-}" == "--" ]] && shift
  flow_step_start "${step}" "${title}" ${fields[@]+"${fields[@]}"}
  "$@" || rc=$?
  if [[ "${rc}" -eq 0 ]]; then
    flow_step_end "${step}" ok
  else
    flow_step_end "${step}" failed "detail=exit code ${rc}"
  fi
  return "${rc}"
}
