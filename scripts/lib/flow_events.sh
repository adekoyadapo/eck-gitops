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
#
# Building a plan:
#
#   PLAN="$(flow_plan \
#     "$(flow_plan_step snapshot "Take pre-upgrade snapshot" elasticsearch es01 "Why this step exists.")" \
#     "$(flow_plan_step verify "Verify the upgrade" make)")"
#
# Scripts that call each other, and failure paths:
#
#   flow_run_open gitops upgrade "Upgrade es01" plan="$PLAN"   # starts a run, or joins the caller's
#   flow_run_guard                                             # closes steps and the run on exit
#   flow_run_result rolled-back                                # optional: how a clean exit is reported
#   flow_done                                                  # last line of the script
#
# flow_run_open starts a run only when none is open around the script, so a
# script can be run on its own or from another script that already declared
# the plan. flow_run_guard installs an EXIT trap (chained in front of any trap
# the script already set) that ends open steps as failed when the script exits
# non-zero, marks plan steps that never ran as skipped, and ends the run if
# this script opened it.
#
# A script with a guard must end with flow_done. The guard reports success
# only when the script reached flow_done or called `exit` itself with status
# 0. Anything else that stops it, Ctrl-C and SIGTERM included, is reported as
# failed: /bin/bash 3.2 hands an EXIT trap a status of 0 when a signal ends
# the script, so the status alone cannot be trusted. The guard installs no
# signal traps; what a signal does to the script is unchanged.
#
# A run spread over several make targets (make up) exports FLOW_RUN_SHARED for
# all of them; each script then calls flow_stage <step> to report itself as
# one step of that run (see "Shared runs" below).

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

_flow_enabled() {
  [[ "${FLOW_EVENTS:-1}" == "1" ]] && command -v jq >/dev/null 2>&1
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
  local status="${1:-ok}" marker line
  shift 2>/dev/null || true
  _flow_emit run.end "" "" "${status}" "$@"
  # The marker belongs to the run that wrote it. Another run may have started
  # since and replaced it; that one is still open and keeps its marker.
  marker="$(_flow_dir)/current_run"
  if [[ -f "${marker}" ]]; then
    line="$(head -n 1 "${marker}" 2>/dev/null || true)"
    if [[ -z "${FLOW_RUN_ID:-}" || "${line%% *}" == "${FLOW_RUN_ID}" ]]; then
      rm -f "${marker}" 2>/dev/null || true
    fi
  fi
  return 0
}

# flow_step_start <step> <title> [key=value ...]
flow_step_start() {
  local step="${1:-}" title="${2:-}"
  shift 2 2>/dev/null || shift $#
  _flow_emit step.start "${step}" "${title}" running "$@"
  _FLOW_OPEN_STEPS="${_FLOW_OPEN_STEPS:-} ${step}"
  return 0
}

# flow_step_end <step> <ok|failed|skipped|rolled-back> [key=value ...]
flow_step_end() {
  local step="${1:-}" status="${2:-ok}" open kept=""
  shift 2 2>/dev/null || shift $#
  _flow_emit step.end "${step}" "" "${status}" "$@"
  for open in ${_FLOW_OPEN_STEPS:-}; do
    [[ "${open}" == "${step}" ]] || kept="${kept} ${open}"
  done
  _FLOW_OPEN_STEPS="${kept}"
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

# ── Plans ────────────────────────────────────────────────────────────────────

# flow_plan_step <id> <title> <actor> [target] [explain]
# Prints one plan step as JSON (nothing when events are off).
flow_plan_step() {
  _flow_enabled || return 0
  jq -nc --arg id "${1:-}" --arg title "${2:-}" --arg actor "${3:-make}" \
    --arg target "${4:-}" --arg explain "${5:-}" \
    '{id: $id, title: $title, actor: $actor}
     + ({target: $target, explain: $explain} | with_entries(select(.value != "")))' \
    2>/dev/null || true
  return 0
}

# flow_plan <step-json | plan-json> ...
# Joins plan steps, and whole plans, into one JSON array.
flow_plan() {
  if ! _flow_enabled || [[ $# -eq 0 ]]; then
    printf '[]'
    return 0
  fi
  printf '%s\n' "$@" |
    jq -sc 'map(if type == "array" then .[] else . end) | map(select(type == "object"))' \
      2>/dev/null || printf '[]'
  return 0
}

# ── Runs that span scripts, and failure paths ────────────────────────────────

# True when a run is open around this script: the caller opened one, or a
# shared run (FLOW_RUN_SHARED) is in progress on disk.
flow_run_active() {
  if [[ "${FLOW_RUN_ACTIVE:-0}" == "1" && -n "${FLOW_RUN_ID:-}" ]]; then
    return 0
  fi
  if [[ -n "${FLOW_RUN_SHARED:-}" && -z "${FLOW_RUN_ID:-}" && -f "$(_flow_dir)/current_run" ]]; then
    _flow_load_run
    FLOW_RUN_ACTIVE=1
    export FLOW_RUN_ACTIVE FLOW_RUN_ID FLOW_NAME
    return 0
  fi
  return 1
}

# flow_run_open <flow> <kind> <title> [key=value ...]   (arguments as flow_run_start)
# Starts a run unless one is already open around this script; then the
# script's steps simply join that run and it is left for its owner to end.
flow_run_open() {
  _flow_enabled || return 0
  if flow_run_active; then
    _flow_claim_stage
    return 0
  fi
  flow_run_start "$@"
  FLOW_RUN_ACTIVE=1
  export FLOW_RUN_ACTIVE
  _FLOW_RUN_OWNER=1
  return 0
}

# flow_run_result <ok|failed|rolled-back>
# How flow_run_guard reports the run when the script exits cleanly (default ok).
flow_run_result() {
  _FLOW_RUN_RESULT="${1:-ok}"
  return 0
}

# flow_run_close [ok|failed|rolled-back] [key=value ...]
# Ends the run now if this script opened it; otherwise does nothing.
flow_run_close() {
  local status="${1:-${_FLOW_RUN_RESULT:-ok}}"
  shift 2>/dev/null || true
  [[ "${_FLOW_RUN_OWNER:-0}" == "1" ]] || return 0
  _FLOW_RUN_OWNER=0
  flow_skip_pending
  flow_run_end "${status}" "$@"
  FLOW_RUN_ACTIVE=0
  return 0
}

# Plan steps of the current run that never started end as "skipped".
flow_skip_pending() {
  _flow_enabled || return 0
  local file step
  file="$(_flow_events_file)"
  [[ -f "${file}" && -n "${FLOW_RUN_ID:-}" ]] || return 0
  while IFS= read -r step; do
    [[ -n "${step}" ]] || continue
    _flow_emit step.end "${step}" "" skipped
  done < <(jq -rs --arg run "${FLOW_RUN_ID}" '
      map(select(type == "object" and .run_id == $run)) as $events
      | ($events | map(select(.type == "run.start") | (.data.plan // [])[] | .id)) as $plan
      | ($events | map(select(.type == "step.start" or .type == "step.end") | .step)) as $seen
      | reduce $plan[] as $id ([];
          if any(($seen + .)[]; . == $id) then . else . + [$id] end)
      | .[]' "${file}" 2>/dev/null || true)
  return 0
}

# flow_run_guard
# Installs the EXIT trap described at the top of this file. Call it after the
# script's own `trap … EXIT`, and again if the script replaces the trap later.
# The earlier trap still runs, last, exactly as it was written.
flow_run_guard() {
  _flow_enabled || return 0
  local current quote="'" escaped="'\\''"
  current="$(trap -p EXIT 2>/dev/null || true)"
  case "${current}" in
    *_flow_on_exit*) return 0 ;;
    *) ;;
  esac
  if [[ -n "${current}" ]]; then
    current="${current#trap -- \'}"
    current="${current%\' EXIT}"
    current="${current//"${escaped}"/${quote}}"
  fi
  _FLOW_PREV_EXIT_TRAP="${current}"
  trap '_flow_on_exit' EXIT
  return 0
}

# flow_done
# The last line of a script that calls flow_run_guard or flow_stage: tells the
# guard that the script ran to its end. It keeps the exit status of the command
# before it, so the script exits exactly as it did without this line.
flow_done() {
  local rc=$?
  _FLOW_DONE=1
  return "${rc}"
}

# Why the script is ending, when it is not ending well. Prints nothing for a
# clean end. $1 is the exit status, $2 the command that was running.
_flow_exit_reason() {
  local rc="$1" last="$2"
  case "${rc}" in
    0) ;;
    130) printf 'interrupted by SIGINT (exit code 130)'; return 0 ;;
    143) printf 'interrupted by SIGTERM (exit code 143)'; return 0 ;;
    *) printf 'exit code %s' "${rc}"; return 0 ;;
  esac
  # Status 0 is only a clean end if the script got to flow_done or called
  # `exit` itself. bash 3.2 also reports 0 when a signal is ending the script.
  [[ "${_FLOW_DONE:-0}" != "1" ]] || return 0
  case "${last}" in
    exit | exit\ *) return 0 ;;
    *) ;;
  esac
  printf 'interrupted: a signal stopped the script before it finished'
  return 0
}

_flow_on_exit() {
  local rc=$? last="${BASH_COMMAND:-}" step steps="" status why run_detail=()
  why="$(_flow_exit_reason "${rc}" "${last}")"
  if [[ -n "${_FLOW_WATCH_PID:-}" ]]; then
    flow_gitops_roll_watch_stop failed "${why}"
  fi
  # Innermost first.
  for step in ${_FLOW_OPEN_STEPS:-}; do
    steps="${step} ${steps}"
  done
  _FLOW_OPEN_STEPS=""
  for step in ${steps}; do
    if [[ -z "${why}" ]]; then
      _flow_emit step.end "${step}" "" ok
    else
      _flow_emit step.end "${step}" "" failed "detail=${why}"
    fi
  done

  status="${_FLOW_RUN_RESULT:-ok}"
  if [[ -n "${why}" ]]; then
    status="failed"
    # A plain failure already says why in its failed step; an interruption
    # may have no open step at all (Ctrl-C at a confirmation prompt).
    case "${why}" in
      interrupted*) run_detail=("detail=${why}") ;;
      *) ;;
    esac
  fi
  if [[ "${_FLOW_RUN_OWNER:-0}" == "1" ]]; then
    flow_run_close "${status}" ${run_detail[@]+"${run_detail[@]}"}
  elif [[ "${_FLOW_STAGE_OWNER:-0}" == "1" ]]; then
    # One make target of a shared run: a failure stops make, so it ends the run;
    # so does the stage that was declared as the last one.
    if [[ -n "${why}" || "${_FLOW_STAGE_LAST:-0}" == "1" ]]; then
      flow_skip_pending
      flow_run_end "${status}" ${run_detail[@]+"${run_detail[@]}"}
    fi
  fi

  if [[ -n "${_FLOW_PREV_EXIT_TRAP:-}" ]]; then
    eval "${_FLOW_PREV_EXIT_TRAP}"
  fi
}

# ── Shared runs: one run, several make targets ───────────────────────────────
#
# `make up` is a chain of targets, each its own script. mk/flow.mk exports
# FLOW_RUN_SHARED=bootstrap to all of them. The first script declares the run
# with flow_shared_begin; every script reports itself with flow_stage. Outside
# such a chain (FLOW_RUN_SHARED unset) both do nothing at all.

# The first script in a process tree to touch a shared run owns that stage;
# scripts it calls are part of it and stay quiet at exit.
_flow_claim_stage() {
  [[ -n "${FLOW_RUN_SHARED:-}" && -z "${FLOW_IN_STAGE:-}" ]] || return 0
  FLOW_IN_STAGE=1
  export FLOW_IN_STAGE
  _FLOW_STAGE_OWNER=1
  return 0
}

# flow_shared_begin <flow> <kind> <title> [key=value ...]   (arguments as flow_run_start)
flow_shared_begin() {
  _flow_enabled || return 0
  [[ -n "${FLOW_RUN_SHARED:-}" && -z "${FLOW_IN_STAGE:-}" ]] || return 0
  FLOW_RUN_ID=""
  flow_run_start "$@"
  FLOW_RUN_ACTIVE=1
  export FLOW_RUN_ACTIVE
  return 0
}

# flow_stage <step> [last] [key=value ...]
# Reports this script as step <step> of the shared run, ending it when the
# script exits. With `last`, a clean exit also ends the run as ok.
flow_stage() {
  local step="${1:-}"
  shift 2>/dev/null || true
  _flow_enabled || return 0
  [[ -n "${FLOW_RUN_SHARED:-}" && -z "${FLOW_IN_STAGE:-}" ]] || return 0
  flow_run_active || return 0
  _flow_claim_stage
  if [[ "${1:-}" == "last" ]]; then
    _FLOW_STAGE_LAST=1
    shift
  fi
  flow_step_start "${step}" "" "$@"
  flow_run_guard
  return 0
}

# ── GitOps path: plans shared by scripts/*.sh ────────────────────────────────
#
# A plan has to be declared by whichever script is outermost (make upgrade, or
# a scenario that calls scripts/upgrade.sh), so the step lists live here.

# flow_gitops_plan_upgrade <es01|es02> <target-version>
flow_gitops_plan_upgrade() {
  local cluster="${1:-es01}" to="${2:-the target version}" steps=()
  steps+=("$(flow_plan_step validate-images "Check target images exist" make "${cluster}" \
    "Confirms the ${to} images are on the registry before Git or Argo CD are touched.")")
  steps+=("$(flow_plan_step preflight "Run upgrade preflight" make "${cluster}" \
    "Checks cluster health and deprecations, and records baseline document counts to compare after the upgrade.")")
  steps+=("$(flow_plan_step snapshot "Take pre-upgrade snapshot" elasticsearch "${cluster}" \
    "A fresh snapshot in MinIO is the only way back once nodes run the new version: Elasticsearch cannot be downgraded in place.")")
  steps+=("$(flow_plan_step scratch-branch "Create scratch branch" git "" \
    "The change is made on a disposable scratch branch cut from the revision Argo CD is tracking now.")")
  steps+=("$(flow_plan_step git-push "Bump the version and push" git "${cluster}" \
    "One commit changes the version in charts/eck-stack/values.yaml and is pushed to Gitea: Git is the desired state.")")
  if [[ "${cluster}" == "es01" ]]; then
    steps+=("$(flow_plan_step traffic "Switch traffic to the upgrade profile" app search-demo \
      "The demo app keeps searching and indexing during the roll, so the upgrade is tested under load.")")
  fi
  steps+=("$(flow_plan_step argocd-sync "Sync Argo CD to the scratch branch" argocd "" \
    "Argo CD is pointed at the scratch branch and synced by hand: PreSync checks, then the stack in waves, then PostSync verification.")")
  steps+=("$(flow_plan_step roll-elasticsearch "Confirm all Elasticsearch nodes are on target" eck-operator "${cluster}" \
    "ECK starts rolling the nodes during the Argo CD sync. This check waits for every node to report the new version.")")
  if [[ "${cluster}" == "es01" ]]; then
    steps+=("$(flow_plan_step roll-kibana "Confirm Kibana is on target" eck-operator kb01 \
      "Argo CD applies Kibana in a later sync wave. This check waits for Kibana to report the target version.")")
  fi
  steps+=("$(flow_plan_step verify "Verify health, versions and documents" make "${cluster}" \
    "Every node must report the new version, health must be green and document counts must match the baseline.")")
  if [[ "${cluster}" == "es01" ]]; then
    steps+=("$(flow_plan_step app-start "Report traffic and return to peak" app search-demo \
      "Compares the app's failures and latency before and after, then returns it to peak traffic.")")
  fi
  flow_plan ${steps[@]+"${steps[@]}"}
}

# flow_gitops_plan_gate0 <es01|es02>
flow_gitops_plan_gate0() {
  local cluster="${1:-es01}" steps=()
  if [[ "${cluster}" == "es02" ]]; then
    steps+=("$(flow_plan_step es02-snapshot-repo "Register es02 snapshot repository" elasticsearch es02 \
      "Registers the MinIO repository and snapshot policy for the second cluster.")")
    steps+=("$(flow_plan_step es02-snapshot "Take es02 baseline snapshot" elasticsearch es02 \
      "Takes and verifies a baseline snapshot of es02 so it can be restored independently.")")
    flow_plan ${steps[@]+"${steps[@]}"}
    return 0
  fi
  steps+=("$(flow_plan_step snapshot-repo "Register snapshot repository and policy" elasticsearch es01 \
    "Registers the MinIO S3 repository and the snapshot lifecycle policy: no upgrade starts without a way back.")")
  steps+=("$(flow_plan_step app-stop "Pause traffic" app search-demo \
    "Writes stop so the baseline counts and the snapshot describe the same data.")")
  steps+=("$(flow_plan_step baseline "Record baseline document counts" elasticsearch es01 \
    "Counts documents per index; the restore drill and later upgrades are checked against these numbers.")")
  steps+=("$(flow_plan_step snapshot "Take baseline snapshot" elasticsearch es01 \
    "Takes a snapshot into MinIO and verifies it finished successfully.")")
  steps+=("$(flow_plan_step restore "Run restore drill" elasticsearch es01 \
    "Restores the snapshot into scratch indices, compares counts with the baseline and cleans up: a snapshot is only trusted once restored.")")
  steps+=("$(flow_gitops_plan_gate0 es02)")
  steps+=("$(flow_plan_step app-start "Resume traffic" app search-demo \
    "Returns the demo app to peak traffic.")")
  flow_plan ${steps[@]+"${steps[@]}"}
}

flow_gitops_plan_bootstrap() {
  local steps=()
  steps+=("$(flow_plan_step preflight "Check tools and memory" make "" \
    "Checks for k3d, kubectl, helm, docker and enough Docker memory, and writes generated/runtime.env.")")
  steps+=("$(flow_plan_step validate-images "Check stack images exist" make "" \
    "Confirms the baseline Elasticsearch and Kibana images are on the registry.")")
  steps+=("$(flow_plan_step cluster "Create the k3d cluster" kubernetes eck-gitops \
    "Creates the local k3d cluster that everything else runs in.")")
  steps+=("$(flow_plan_step ingress "Install ingress-nginx" ingress "" \
    "Ingress gives Elasticsearch, Kibana, Argo CD, Gitea and the demo app their sslip.io host names.")")
  steps+=("$(flow_plan_step eck-operator "Install the ECK operator" eck-operator "" \
    "Applies the ECK CRDs and operator: from here on Elasticsearch and Kibana are Kubernetes resources.")")
  steps+=("$(flow_plan_step argocd "Install Argo CD" argocd "" \
    "Argo CD will apply whatever the Git branch says the stack should be.")")
  steps+=("$(flow_plan_step argocd-cli "Set up the argocd CLI" make "" \
    "The upgrade scripts drive manual syncs through the argocd command line.")")
  steps+=("$(flow_plan_step gitea "Install Gitea" gitea "" \
    "An in-cluster Git server, so the demo needs no external repository.")")
  steps+=("$(flow_plan_step gitea-repo "Create the repo and push main" git gitea \
    "Creates the eck-gitops repository in Gitea, gives Argo CD credentials for it and pushes main.")")
  steps+=("$(flow_plan_step minio "Install MinIO" minio "" \
    "MinIO is the S3 bucket that snapshots are written to.")")
  steps+=("$(flow_plan_step argocd-app "Create the Argo CD application and sync" argocd "" \
    "Applies the Argo CD project and application; the first sync creates Elasticsearch and Kibana from charts/eck-stack.")")
  steps+=("$(flow_plan_step seed-data "Seed demo data" elasticsearch es01 \
    "Creates the demo indices and data stream so there is something to protect during an upgrade.")")
  steps+=("$(flow_plan_step app-build "Build the demo app image" app search-demo \
    "Builds the search-demo image and imports it into the k3d cluster.")")
  steps+=("$(flow_plan_step app-deploy "Deploy the demo app" app search-demo \
    "Deploys search-demo, which searches and indexes continuously against es01.")")
  steps+=("$(flow_plan_step traffic "Pause traffic for the baseline" app search-demo \
    "Traffic is paused so Gate 0 can take a consistent baseline.")")
  steps+=("$(flow_gitops_plan_gate0 es01)")
  steps+=("$(flow_plan_step access "Print access details" make "" \
    "Prints every URL and credential and saves them to generated/access.txt.")")
  flow_plan ${steps[@]+"${steps[@]}"}
}

flow_gitops_plan_teardown() {
  flow_plan \
    "$(flow_plan_step clean-scratch "Delete scratch branches" git "" \
      "Removes the scratch/* branches locally and from Gitea while the cluster that hosts Gitea still exists.")" \
    "$(flow_plan_step delete-cluster "Delete the k3d cluster" kubernetes eck-gitops \
      "Deletes the whole k3d cluster, and with it every workload and volume.")" \
    "$(flow_plan_step clean-generated "Remove generated files" make "" \
      "Removes generated/: credentials, runtime settings and this event log.")"
}

# flow_gitops_plan_scenario <happy|bad-tag|mid-upgrade-fail|restore-rollback|kibana-fail> [target-version] [upgrade-first]
flow_gitops_plan_scenario() {
  local name="${1:-}" to="${2:-the target version}" upgrade_first="${3:-0}" steps=()
  steps+=("$(flow_plan_step evidence-start "Start evidence capture" make "" \
    "Opens a run folder under docs/runs, records the starting state and sets the traffic mode for this scenario.")")
  case "${name}" in
    happy)
      steps+=("$(flow_gitops_plan_upgrade es01 "${to}")")
      ;;
    bad-tag)
      steps+=("$(flow_plan_step scratch-branch "Create scratch branch" git "" \
        "The broken change is made on a disposable scratch branch, never on main.")")
      steps+=("$(flow_plan_step git-push "Commit a non-existent image tag and push" git es01 \
        "Sets elasticsearch.version to a tag that does not exist, the kind of typo a review can miss.")")
      steps+=("$(flow_plan_step argocd-sync "Sync Argo CD to the bad tag" argocd "" \
        "Argo CD applies the change; the new pod cannot pull its image, so the roll stops at the first node and the sync never becomes healthy.")")
      steps+=("$(flow_plan_step assert-version "Check Elasticsearch is still on the old version" elasticsearch es01 \
        "The operator only moves on when a node is healthy, so the remaining nodes keep serving on the old version.")")
      steps+=("$(flow_gitops_plan_rollback_config)")
      ;;
    mid-upgrade-fail)
      steps+=("$(flow_plan_step preflight "Run upgrade preflight" make es01 \
        "Checks cluster health and deprecations, and records baseline document counts.")")
      steps+=("$(flow_plan_step snapshot "Take pre-upgrade snapshot" elasticsearch es01 \
        "The snapshot is the fallback if the configuration fix below is not enough.")")
      steps+=("$(flow_plan_step scratch-branch "Create scratch branch" git "" \
        "The change is made on a disposable scratch branch cut from the revision Argo CD is tracking now.")")
      steps+=("$(flow_plan_step git-push "Bump the version with a CPU throttle and push" git es01 \
        "One commit upgrades to ${to} and starves Elasticsearch of CPU, so the roll stalls part-way.")")
      steps+=("$(flow_plan_step argocd-sync "Sync Argo CD (expected to stall)" argocd "" \
        "The sync starts the rolling upgrade, but throttled nodes never become healthy and the wait times out.")")
      steps+=("$(flow_plan_step terminate-sync "Terminate the stuck sync" argocd "" \
        "Stops the Argo CD operation so a corrected revision can be applied.")")
      steps+=("$(flow_plan_step git-recover "Commit recovery values and push" git es01 \
        "Keeps the new version and restores normal CPU: a version cannot be rolled back through Git once nodes have upgraded, but configuration can.")")
      steps+=("$(flow_plan_step rollback-sync "Sync Argo CD to the recovery commit" argocd "" \
        "Argo CD applies the corrected values and the operator finishes the roll.")")
      ;;
    restore-rollback)
      steps+=("$(flow_plan_step restore-rollback "Restore the snapshot into a fresh cluster" elasticsearch es01-rollback \
        "Elasticsearch cannot be downgraded in place: going back a version means a new cluster on the old version, restored from the pre-upgrade snapshot.")")
      steps+=("$(flow_plan_step remove-restore "Delete the rollback cluster" kubernetes es01-rollback \
        "The drill has proved the restore works; the temporary cluster is removed.")")
      ;;
    kibana-fail)
      if [[ "${upgrade_first}" == "1" ]]; then
        steps+=("$(flow_gitops_plan_upgrade es01 "${to}")")
      fi
      steps+=("$(flow_plan_step kb-scratch-branch "Create scratch branch" git "" \
        "The broken change is made on a disposable scratch branch.")")
      steps+=("$(flow_plan_step kb-git-push "Commit a bad Kibana image tag and push" git kb01 \
        "Only kibana.version changes, to a tag that does not exist; Elasticsearch is left alone.")")
      steps+=("$(flow_plan_step kb-argocd-sync "Sync Argo CD to the bad Kibana tag" argocd "" \
        "Argo CD applies the change; the new Kibana pod cannot pull its image and the sync never becomes healthy.")")
      steps+=("$(flow_plan_step assert-elasticsearch "Check Elasticsearch is unaffected" elasticsearch es01 \
        "A Kibana failure must not change the Elasticsearch version or turn the cluster red.")")
      steps+=("$(flow_gitops_plan_rollback_config)")
      steps+=("$(flow_plan_step verify-kibana "Verify Kibana" kibana kb01 \
        "Checks Kibana is available again on the previous version.")")
      ;;
    *) ;;
  esac
  steps+=("$(flow_plan_step evidence "Capture evidence and traffic report" make "" \
    "Saves the end state and what the demo app saw during the scenario under docs/runs.")")
  flow_plan ${steps[@]+"${steps[@]}"}
}

# Steps of scripts/rollback_config.sh (make rollback-config, and scenarios 2 and 5).
flow_gitops_plan_rollback_config() {
  flow_plan \
    "$(flow_plan_step git-revert "Revert the last commit and push" git "" \
      "Rolling back configuration is a Git operation: the bad commit is reverted on the scratch branch and pushed.")" \
    "$(flow_plan_step rollback-sync "Sync Argo CD to the reverted branch" argocd "" \
      "Argo CD applies the reverted values, returning the resources to their previous spec.")"
}

# ── GitOps path: report the operator's roll while Argo CD syncs ──────────────
#
# `argocd app sync` blocks for the whole rolling upgrade. A background poller
# reads the Elasticsearch and Kibana resources (kubectl get, nothing else) and
# reports roll-elasticsearch and roll-kibana as they happen.

_flow_gitops_kubectl() {
  kubectl --context "${KUBECONTEXT:-k3d-eck-gitops}" --request-timeout=5s \
    -n "${STACK_NAMESPACE:-elastic-stack}" "$@" 2>/dev/null
}

# One look at the cluster; moves roll-elasticsearch / roll-kibana forward.
# State is kept in a file so the poller and the script agree: "<step> <state>".
_flow_gitops_roll_poll() {
  local es="$1" to="$2" kb="$3" state_file="$4"
  local es_state kb_state doc phase status_ver spec_ver pod kb_ver kb_health kb_spec
  es_state="$(awk '$1 == "roll-elasticsearch" {s = $2} END {print s}' "${state_file}" 2>/dev/null || true)"
  kb_state="$(awk '$1 == "roll-kibana" {s = $2} END {print s}' "${state_file}" 2>/dev/null || true)"

  doc="$(_flow_gitops_kubectl get elasticsearch "${es}" -o json || true)"
  [[ -n "${doc}" ]] || return 0
  spec_ver="$(printf '%s' "${doc}" | jq -r '.spec.version // ""' 2>/dev/null || true)"
  status_ver="$(printf '%s' "${doc}" | jq -r '.status.version // ""' 2>/dev/null || true)"
  phase="$(printf '%s' "${doc}" | jq -r '.status.phase // ""' 2>/dev/null || true)"

  if [[ "${spec_ver}" == "${to}" && "${es_state}" != "done" ]]; then
    if [[ -z "${es_state}" ]]; then
      flow_step_start roll-elasticsearch "" actor=eck-operator "target=${es}"
      echo "roll-elasticsearch running" >>"${state_file}"
    fi
    while IFS= read -r pod; do
      [[ -n "${pod}" ]] || continue
      grep -qx "pod ${pod}" "${state_file}" 2>/dev/null && continue
      echo "pod ${pod}" >>"${state_file}"
      flow_note roll-elasticsearch "${pod} is running ${to}" actor=eck-operator "target=${pod}"
    done < <(_flow_gitops_kubectl get pods -l "elasticsearch.k8s.elastic.co/cluster-name=${es}" -o json |
      jq -r --arg to "${to}" '.items[]
        | select(.metadata.labels["elasticsearch.k8s.elastic.co/version"] == $to)
        | select(.metadata.deletionTimestamp == null)
        | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))
        | .metadata.name' 2>/dev/null || true)
    if [[ "${status_ver}" == "${to}" && "${phase}" == "Ready" ]]; then
      flow_step_end roll-elasticsearch ok "detail=all ${es} nodes on ${to}"
      echo "roll-elasticsearch done" >>"${state_file}"
    fi
  fi

  [[ -n "${kb}" && "${kb_state}" != "done" ]] || return 0
  doc="$(_flow_gitops_kubectl get kibana "${kb}" -o json || true)"
  [[ -n "${doc}" ]] || return 0
  kb_spec="$(printf '%s' "${doc}" | jq -r '.spec.version // ""' 2>/dev/null || true)"
  kb_ver="$(printf '%s' "${doc}" | jq -r '.status.version // ""' 2>/dev/null || true)"
  kb_health="$(printf '%s' "${doc}" | jq -r '.status.health // ""' 2>/dev/null || true)"
  if [[ "${kb_spec}" == "${to}" ]]; then
    if [[ -z "${kb_state}" ]]; then
      flow_step_start roll-kibana "" actor=eck-operator "target=${kb}"
      echo "roll-kibana running" >>"${state_file}"
    fi
    if [[ "${kb_ver}" == "${to}" && "${kb_health}" == "green" ]]; then
      flow_step_end roll-kibana ok "detail=${kb} on ${to}"
      echo "roll-kibana done" >>"${state_file}"
    fi
  fi
  return 0
}

# flow_gitops_roll_watch_start <es-name> <target-version> [kibana-name]
flow_gitops_roll_watch_start() {
  _flow_enabled || return 0
  command -v kubectl >/dev/null 2>&1 || return 0
  [[ -n "${1:-}" && -n "${2:-}" ]] || return 0
  _FLOW_WATCH_ARGS=("$1" "$2" "${3:-}")
  _FLOW_WATCH_STATE="$(_flow_dir)/roll-watch.$$"
  mkdir -p "$(_flow_dir)" 2>/dev/null || return 0
  : >"${_FLOW_WATCH_STATE}" 2>/dev/null || return 0
  (
    set +e
    trap - EXIT
    _FLOW_OPEN_STEPS=""
    # Stops by itself if the script that started it is gone.
    while kill -0 "$$" 2>/dev/null; do
      _flow_gitops_roll_poll "$1" "$2" "${3:-}" "${_FLOW_WATCH_STATE}"
      sleep "${FLOW_WATCH_INTERVAL:-5}"
    done
  ) </dev/null >/dev/null 2>&1 &
  _FLOW_WATCH_PID=$!
  return 0
}

# flow_gitops_roll_watch_stop <ok|failed> [why]
# Stops the poller and settles the two steps from one last look at the cluster.
flow_gitops_roll_watch_stop() {
  local result="${1:-ok}" why="${2:-}" step state
  [[ -n "${why}" ]] || why="the sync did not complete"
  [[ -n "${_FLOW_WATCH_PID:-}" ]] || return 0
  kill "${_FLOW_WATCH_PID}" 2>/dev/null || true
  wait "${_FLOW_WATCH_PID}" 2>/dev/null || true
  _FLOW_WATCH_PID=""
  if [[ "${result}" == "ok" ]]; then
    _flow_gitops_roll_poll "${_FLOW_WATCH_ARGS[0]}" "${_FLOW_WATCH_ARGS[1]}" "${_FLOW_WATCH_ARGS[2]}" \
      "${_FLOW_WATCH_STATE}" || true
  fi
  for step in roll-elasticsearch roll-kibana; do
    state="$(awk -v s="${step}" '$1 == s {v = $2} END {print v}' "${_FLOW_WATCH_STATE}" 2>/dev/null || true)"
    if [[ "${state}" == "running" ]]; then
      if [[ "${result}" == "ok" ]]; then
        _flow_emit step.end "${step}" "" ok "detail=Argo CD reports the application synced and healthy"
      else
        _flow_emit step.end "${step}" "" failed "detail=${why}"
      fi
    fi
  done
  # The poller's steps were opened in its own process; nothing is left open here.
  rm -f "${_FLOW_WATCH_STATE}" 2>/dev/null || true
  return 0
}
