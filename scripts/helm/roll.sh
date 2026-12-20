#!/usr/bin/env bash
# Follow the ECK operator while it rolls Elasticsearch and Kibana.
# Sourced by stack.sh (wait-es, wait-kb); read-only against the cluster.
#
# Every poll reads the Elasticsearch resource, its pods and the members the
# cluster itself reports. From the difference to the previous poll it derives
# what happened to each node:
#
#   going down   the pod is terminating, was replaced or is gone
#   rejoined     the new pod is ready and Elasticsearch lists it as a member
#   cannot start the new pod is stuck (image pull error, crash loop)
#
# Each of these is logged and, inside a run, emitted as a flow note
# (actor=eck-operator target=<pod>), so the visualisation can show node-by-node
# progress from events as well as from cluster state. The operator's own view
# (status.phase, conditions, inProgressOperations) is appended to
# <run dir>/es-status.jsonl whenever it changes, and the status as the API
# returns it to <run dir>/es-status-raw.jsonl.
#
# A rollout that cannot finish is reported instead of waited out: a pod whose
# image cannot be pulled for HELM_ROLL_STALL_SECONDS (default 60), or that
# crash-loops for twice that long, fails the wait.
# shellcheck disable=SC2034

ROLL_POLL_SECONDS="${HELM_ROLL_POLL_SECONDS:-2}"
ROLL_STALL_SECONDS="${HELM_ROLL_STALL_SECONDS:-60}"

# Pods of one kind as a compact JSON array.
# roll_pods <label selector> <version label>
roll_pods() {
  kctl -n "${STACK_NS}" get pods -l "$1" -o json 2>/dev/null |
    jq -c --arg vl "$2" '[.items[] | {
      name: .metadata.name,
      uid: .metadata.uid,
      terminating: (.metadata.deletionTimestamp != null),
      phase: .status.phase,
      ready: ([.status.conditions[]? | select(.type == "Ready") | .status == "True"] | any),
      started: ([.status.containerStatuses[]? | (.state.running != null) or (.restartCount > 0)] | any),
      restarts: ([.status.containerStatuses[]?.restartCount] | add // 0),
      image: (.spec.containers[0].image // ""),
      version: (.metadata.labels[$vl] // null),
      k8sNode: (.spec.nodeName // null),
      waiting: ([(.status.initContainerStatuses // [])[], (.status.containerStatuses // [])[]
                 | .state.waiting.reason // empty] | unique)
    }] | sort_by(.name)' 2>/dev/null || echo '[]'
}

# Members Elasticsearch reports, as {"name": "version"}; null when the API
# does not answer (for example while a master is being elected).
# The elected master is kept under the key "*".
roll_members() {
  (ES_API_TIMEOUT=6 es GET "/_cat/nodes?format=json&h=name,version,master" 2>/dev/null || true) |
    jq -c 'if type == "array" then
             (map({key: .name, value: .version}) | from_entries)
             + {"*": ([.[] | select(.master == "*") | .name] | first // null)}
           else null end' 2>/dev/null ||
    echo 'null'
}

# The jq program that turns (previous tracking, observation) into
# (new tracking, notes). $kind is "es" or "kb".
# shellcheck disable=SC2016
ROLL_TRACK_JQ='
# A container that keeps crashing shows the waiting reason CrashLoopBackOff
# only for part of each cycle (in between it is running or terminated), so a
# poll can miss it for minutes. A pod that is not ready and whose containers
# have restarted twice counts as crash-looping as well.
def problem($p):
  (($p.waiting // [])
   | map(select(test("ErrImagePull|ImagePullBackOff|InvalidImageName|CrashLoopBackOff|CreateContainerConfigError|CreateContainerError")))
   | first // null) as $reason
  | if $reason != null then $reason
    elif ($p.ready | not) and (($p.restarts // 0) >= 2) then "CrashLoopBackOff"
    else null end;
def short($image): $image | sub("^docker\\.elastic\\.co/"; "");

($obs.pods | map({key: .name, value: .}) | from_entries) as $pods
| $obs.members as $members
| ($track // {nodes: {}, order: [], polls: 0, master: null}) as $t
# The elected master as of the previous poll: by the time a pod is seen going
# down, the cluster has usually elected another one already.
| $t.master as $wasMaster
| (($t.nodes | keys) + ($pods | keys) | unique) as $names
| reduce $names[] as $n ({track: $t, notes: []};
    $pods[$n] as $p
    | .track.nodes[$n] as $cur
    | (if $kind == "es" then ($members != null and $members[$n] != null) else true end) as $joined
    | (if $kind == "es" then (if $members != null then $members[$n] else null end) else ($p.version // null) end) as $seen
    | if $cur == null then
        if $p == null then .
        else
          .track.nodes[$n] = {
            state: (if $p.ready and ($p.terminating | not) then "up" else "down" end),
            uid: $p.uid, version: ($p.version // null), gone: false,
            problem: null, problemUid: null, problemSince: null}
        end
      elif $cur.state == "up" and ($p == null or $p.terminating or $p.uid != $cur.uid) then
        .track.nodes[$n] = ($cur + {state: "down", gone: ($p == null)})
        | ($kind == "es" and $wasMaster == $n) as $elected
        | .track.order += [{name: $n, from: $cur.version, downAt: $obs.ts, downEpoch: $obs.epoch, electedMaster: $elected}]
        | .notes += [{target: $n, detail:
            "\($n) going down (was on \($cur.version // "?")\(if $elected then ", the elected master" else "" end))"}]
      elif $cur.state == "down" and $p != null and ($p.terminating | not) and $p.ready and $joined then
        ([.track.order[] | select(.name == $n and .upAt == null)] | length > 0) as $wasDown
        | .track.nodes[$n] = ($cur + {state: "up", uid: $p.uid, version: ($seen // $p.version), gone: false,
                                      problem: null, problemUid: null, problemSince: null})
        | (if $wasDown then
             .track.order |= map(if .name == $n and .upAt == null
                                 then . + {upAt: $obs.ts, upEpoch: $obs.epoch, to: ($seen // $p.version)} else . end)
           else
             .track.order += [{name: $n, from: null, downAt: null, upAt: $obs.ts, upEpoch: $obs.epoch, to: ($seen // $p.version)}]
           end)
        | .notes += [{target: $n, up: true, detail:
            (if $kind == "kb" then "\($n) ready on \($seen // "?")"
             elif $wasDown then "\($n) rejoined the cluster on \($seen // "?")"
             else "\($n) joined the cluster on \($seen // "?")" end)}]
      else . end
    # A pod that is down and cannot start.
    | .track.nodes[$n] as $now
    | if $now != null and $now.state == "down" and $p != null and ($p.terminating | not) then
        problem($p) as $pr
        | if $pr != null and ($now.problemUid != $p.uid) then
            .track.nodes[$n] += {problem: $pr, problemUid: $p.uid, problemSince: $obs.epoch, problemImage: $p.image}
            | .notes += [{target: $n, detail:
                "\($n) cannot start: \($pr)\(if ($p.restarts // 0) > 0 then ", container restarts: \($p.restarts)" else "" end) (image \(short($p.image)))"}]
          elif $pr != null then
            .track.nodes[$n].problem = $pr
          elif $now.problemUid != null and $now.problemUid != $p.uid then
            .track.nodes[$n] += {problem: null, problemUid: null, problemSince: null}
          else . end
      else . end
    # Kibana pods are replaced, not restarted: forget the ones that are gone.
    | if $kind == "kb" and $p == null and .track.nodes[$n] != null then .track.nodes |= del(.[$n]) else . end
  )
| .track.polls += 1
| (if $kind == "es" and $members != null and $members["*"] != null then .track.master = $members["*"] else . end)
# Within one poll, report who came back before who went down next.
| .notes |= (map(select(.up == true)) + map(select(.up != true)))
| .down = [.track.nodes | to_entries[] | select(.value.state == "down") | .key]
| .stalled = [.track.nodes | to_entries[] | select(.value.problem != null and .value.problemSince != null)
    | {name: .key, problem: .value.problem, image: (.value.problemImage // ""),
       seconds: ($obs.epoch - .value.problemSince)}
    | select(.seconds >= (if (.problem | test("CrashLoop")) then $stall * 2 else $stall end))]
'

# roll_track <kind> <track json|null> <obs json>
roll_track() {
  jq -nc --arg kind "$1" --argjson track "$2" --argjson obs "$3" --argjson stall "${ROLL_STALL_SECONDS}" \
    "${ROLL_TRACK_JQ}"
}

# The pods as they were just before a change, so the first poll after it
# already sees who went down. Written by whatever changes the release
# (stack.sh apply, rollback.sh apply) and used once by the next wait.
ROLL_SEED_FILE="${HELM_GEN_DIR}/roll-seed.json"
ROLL_SEED_MAX_AGE=1800

roll_obs() {
  local kind="$1" selector label members="null"
  if [[ "${kind}" == "es" ]]; then
    selector="elasticsearch.k8s.elastic.co/cluster-name=${ES_NAME}"
    label="elasticsearch.k8s.elastic.co/version"
    members="$(roll_members)"
  else
    selector="kibana.k8s.elastic.co/name=${KB_NAME}"
    label="kibana.k8s.elastic.co/version"
  fi
  jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson epoch "$(date +%s)" \
    --argjson pods "$(roll_pods "${selector}" "${label}")" --argjson members "${members:-null}" \
    '{ts: $ts, epoch: $epoch, pods: $pods, members: $members}'
}

# roll_seed_write: record the Elasticsearch and Kibana pods as they are now.
roll_seed_write() {
  local es_track kb_track
  es_track="$(roll_track es null "$(roll_obs es)" 2>/dev/null | jq -c '.track' 2>/dev/null || echo null)"
  kb_track="$(roll_track kb null "$(roll_obs kb)" 2>/dev/null | jq -c '.track' 2>/dev/null || echo null)"
  mkdir -p "$(dirname "${ROLL_SEED_FILE}")"
  jq -nc --argjson epoch "$(date +%s)" --argjson es "${es_track:-null}" --argjson kb "${kb_track:-null}" \
    '{epoch: $epoch, es: $es, kb: $kb}' >"${ROLL_SEED_FILE}" 2>/dev/null || rm -f "${ROLL_SEED_FILE}"
}

# roll_seed_take <es|kb>: print the recorded tracking for one kind (or null)
# and remove it from the seed, so it is used by one wait only.
roll_seed_take() {
  local kind="$1" seed tmp
  if [[ ! -s "${ROLL_SEED_FILE}" ]]; then
    echo null
    return 0
  fi
  seed="$(jq -c --arg k "${kind}" --argjson now "$(date +%s)" --argjson max "${ROLL_SEED_MAX_AGE}" \
    'if ($now - (.epoch // 0)) <= $max then (.[$k] // null) else null end' "${ROLL_SEED_FILE}" 2>/dev/null || echo null)"
  tmp="$(mktemp "${ROLL_SEED_FILE}.XXXXXX")"
  if jq -c --arg k "${kind}" '.[$k] = null' "${ROLL_SEED_FILE}" >"${tmp}" 2>/dev/null; then
    mv "${tmp}" "${ROLL_SEED_FILE}"
  else
    rm -f "${tmp}" "${ROLL_SEED_FILE}"
  fi
  printf '%s' "${seed:-null}"
}

# roll_emit_notes <result json>: log each note and attach it to the flow step.
roll_emit_notes() {
  local target detail
  while IFS=$'\t' read -r target detail; do
    [[ -n "${target}" ]] || continue
    log "  ${detail}"
    helm_note "${detail}" actor=eck-operator "target=${target}"
  done < <(printf '%s' "$1" | jq -r '.notes[] | [.target, .detail] | @tsv')
}

# roll_order_summary <track json>: "data-2 19:26:45→19:27:52, data-1 …".
# A node that was already down when the watch began has no going-down time.
roll_order_summary() {
  printf '%s' "$1" | jq -r '
    [.order[] | select(.downAt != null or .upAt != null)
     | "\(.name | sub("^es01-es-"; ""))\(if .electedMaster then " (elected master)" else "" end) "
       + (if .downAt != null then "\(.downAt[11:19])→\((.upAt // "…")[11:19])"
          else "(already down when the watch began)→\(.upAt[11:19])" end)]
    | join(", ") + " UTC"'
}

# roll_result <track json>: sets ROLL_RESULT, the one-line account of a watch.
# Every node that came back counts as restarted once any serving node was seen
# going down: a node whose going-down happened before the first poll is then a
# restart too, and leaving it out would under-count.
roll_result() {
  local track="$1" seen late summary
  seen="$(printf '%s' "${track}" | jq -r '[.order[] | select(.downAt != null)] | length')"
  late="$(printf '%s' "${track}" | jq -r '[.order[] | select(.downAt == null and .upAt != null)] | length')"
  if [[ "${seen}" -gt 0 ]]; then
    summary="$(roll_order_summary "${track}")"
    ROLL_RESULT="$((seen + late)) node(s) restarted in order: ${summary}"
  else
    # Nothing that was serving went down; a pod that could not start may have come back.
    summary="$(printf '%s' "${track}" | jq -r '[.order[] | select(.downAt == null and .upAt != null)
      | "\(.name | sub("^es01-es-"; "")) started on \(.to // "?") at \(.upAt[11:19]) UTC"] | join(", ")')"
    ROLL_RESULT="no serving node was restarted${summary:+; ${summary}}"
  fi
}

# roll_write_order <track json> <file>: one line per node restart, in order.
# down_at is "-" for a node that was already down when the watch began.
roll_write_order() {
  printf '%s' "$1" | jq -r '
    ["node", "from", "to", "down_at", "up_at", "seconds", "elected_master"],
    (.order[] | [.name, (.from // "-"), (.to // "-"), (.downAt // "-"), (.upAt // "-"),
                 (if .downEpoch != null and .upEpoch != null then (.upEpoch - .downEpoch) else "-" end),
                 (if .electedMaster then "yes" else "no" end)])
    | @tsv' >"$2"
}

# roll_watch_es <desired version> <expected node count>
# Returns when es01 is Ready and green with every node on the desired version.
roll_watch_es() {
  local desired="$1" expected="$2" start now state last="" status_last="" json obs track="null" result
  local run_dir status_file order_file stalled status_now
  local kb_track kb_result kb_json track_warned=0
  run_dir="$(helm_run_dir)"
  status_file="${run_dir}/es-status.jsonl"
  order_file="${run_dir}/${HELM_FLOW_STEP:-roll-elasticsearch}.order.tsv"
  start="$(date +%s)"
  track="$(roll_seed_take es)"
  kb_track="$(roll_seed_take kb)"
  log "Following the operator until ${ES_NAME} is green with ${expected} nodes on ${desired} (timeout ${STACK_TIMEOUT}s)…"
  while true; do
    json="$(kctl -n "${STACK_NS}" get elasticsearch "${ES_NAME}" -o json 2>/dev/null || echo '{}')"
    state="$(printf '%s' "${json}" | jq -r '
      "phase=\(.status.phase // "-") health=\(.status.health // "-") nodes=\(.status.availableNodes // 0) version=\(.status.version // "-")"')"
    if [[ "${state}" != "${last}" ]]; then
      log "  ${ES_NAME}: ${state}"
      last="${state}"
    fi

    # What the operator says it is doing, recorded whenever it changes.
    kb_json="$(kctl -n "${STACK_NS}" get kibana "${KB_NAME}" -o json 2>/dev/null || echo '{}')"
    status_now="$(printf '%s' "${json}" | jq -c --argjson kb "${kb_json:-{\}}" '{
        specVersion: .spec.version, phase: .status.phase, health: .status.health,
        availableNodes: .status.availableNodes, version: .status.version,
        conditions: [.status.conditions[]? | {type, status, message}],
        inProgressOperations: (.status.inProgressOperations // {}
          | with_entries(.value |= del(.lastUpdatedTime))),
        kibana: (if $kb.spec == null then null else {
          specVersion: $kb.spec.version, version: $kb.status.version, health: $kb.status.health,
          availableNodes: $kb.status.availableNodes, association: $kb.status.associationStatus} end)}' 2>/dev/null || echo '{}')"
    if [[ "${status_now}" != "${status_last}" ]]; then
      printf '%s' "${status_now}" | jq -c --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{ts: $ts} + .' >>"${status_file}" 2>/dev/null || true
      # The resource's status exactly as the API returns it (it holds no secrets).
      printf '%s' "${json}" | jq -c --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{ts: $ts, generation: .metadata.generation, spec: {version: .spec.version}, status: .status}' \
        >>"${run_dir}/es-status-raw.jsonl" 2>/dev/null || true
      status_last="${status_now}"
    fi

    # Kibana is not waited for here, but what the operator does to it while
    # Elasticsearch rolls is part of what happened.
    if kb_result="$(roll_track kb "${kb_track}" "$(roll_obs kb)" 2>/dev/null)" && [[ -n "${kb_result}" ]]; then
      kb_track="$(printf '%s' "${kb_result}" | jq -c '.track')"
      roll_emit_notes "${kb_result}"
    fi

    obs="$(roll_obs es)"
    if ! result="$(roll_track es "${track}" "${obs}")" || [[ -z "${result}" ]]; then
      # Never wait on a tracker that cannot tell: fall back to the operator's word.
      if [[ "${track_warned}" -eq 0 ]]; then
        warn "Could not follow the pods node by node on this poll; relying on the operator's status"
        track_warned=1
      fi
      result='{"down": [], "stalled": [], "notes": []}'
    else
      track="$(printf '%s' "${result}" | jq -c '.track')"
      roll_emit_notes "${result}"
      stalled="$(printf '%s' "${result}" | jq -r '.stalled[0] // empty | "\(.name) cannot start: \(.problem) for \(.seconds)s (image \(.image))"')"
      if [[ -n "${stalled}" ]]; then
        roll_write_order "${track}" "${order_file}"
        stack_diagnostics
        helm_die_detail "Rollout of ${ES_NAME} is stuck: ${stalled}. Nodes still serving: $(printf '%s' "${obs}" | jq -r '.members // {} | del(.["*"]) | to_entries | map("\(.key | sub("^es01-es-"; "")) \(.value)") | join(", ")')"
      fi
    fi

    if printf '%s' "${json}" | jq -e --arg v "${desired}" --argjson n "${expected}" '
        .status.phase == "Ready" and .status.health == "green"
        and .status.availableNodes == $n and .status.version == $v
        and (.status.observedGeneration != null and .status.observedGeneration == .metadata.generation)' >/dev/null 2>&1 &&
      [[ "$(printf '%s' "${result:-}" | jq -r '.down | length' 2>/dev/null || echo 1)" == "0" ]]; then
      break
    fi
    if printf '%s' "${json}" | jq -e '.status.phase == "Invalid"' >/dev/null 2>&1; then
      stack_diagnostics
      helm_die_detail "Elasticsearch ${ES_NAME} is Invalid — the operator rejected the spec"
    fi
    now="$(date +%s)"
    if [[ $((now - start)) -ge "${STACK_TIMEOUT}" ]]; then
      roll_write_order "${track}" "${order_file}"
      stack_diagnostics
      helm_die_detail "Timed out after ${STACK_TIMEOUT}s waiting for Elasticsearch ${ES_NAME} (${state})"
    fi
    sleep "${ROLL_POLL_SECONDS}"
  done

  roll_write_order "${track}" "${order_file}"
  roll_result "${track}"
  if [[ "${ROLL_RESULT}" != no\ serving* ]]; then
    ok "Operator: ${ROLL_RESULT}"
  fi
}

# roll_watch_kb <desired version>
# Returns when kb01 is green on the desired version and its Deployment has
# finished rolling (no old pod left, every new pod available).
roll_watch_kb() {
  local desired="$1" start now state last="" json deploy obs track="null" result stalled
  start="$(date +%s)"
  track="$(roll_seed_take kb)"
  log "Following the operator until ${KB_NAME} is green on ${desired} (timeout ${STACK_TIMEOUT}s)…"
  while true; do
    json="$(kctl -n "${STACK_NS}" get kibana "${KB_NAME}" -o json 2>/dev/null || echo '{}')"
    deploy="$(kctl -n "${STACK_NS}" get deployment "${KB_NAME}-kb" -o json 2>/dev/null || echo '{}')"
    state="$(printf '%s' "${json}" | jq -r '
      "health=\(.status.health // "-") nodes=\(.status.availableNodes // 0) version=\(.status.version // "-") association=\(.status.associationStatus // "-")"')"
    if [[ "${state}" != "${last}" ]]; then
      log "  ${KB_NAME}: ${state}"
      last="${state}"
    fi

    obs="$(roll_obs kb)"
    if result="$(roll_track kb "${track}" "${obs}")" && [[ -n "${result}" ]]; then
      track="$(printf '%s' "${result}" | jq -c '.track')"
      roll_emit_notes "${result}"
      stalled="$(printf '%s' "${result}" | jq -r '.stalled[0] // empty | "\(.name) cannot start: \(.problem) for \(.seconds)s (image \(.image))"')"
      if [[ -n "${stalled}" ]]; then
        stack_diagnostics
        helm_die_detail "Rollout of ${KB_NAME} is stuck: ${stalled}. Kibana pods ready: $(printf '%s' "${obs}" | jq -r '[.pods[] | select(.ready) | "\(.name) \(.version)"] | join(", ") | if . == "" then "none" else . end')"
      fi
    fi

    if printf '%s' "${json}" | jq -e --arg v "${desired}" '
        .status.health == "green" and .status.availableNodes == (.spec.count // 1)
        and .status.version == $v
        and (.status.observedGeneration != null and .status.observedGeneration == .metadata.generation)' >/dev/null 2>&1 &&
      printf '%s' "${deploy}" | jq -e '
        (.spec.replicas // 1) as $want
        | (.status.observedGeneration != null and .status.observedGeneration == .metadata.generation)
        and (.status.updatedReplicas // 0) == $want
        and (.status.availableReplicas // 0) == $want
        and (.status.replicas // 0) == $want' >/dev/null 2>&1; then
      break
    fi
    now="$(date +%s)"
    if [[ $((now - start)) -ge "${STACK_TIMEOUT}" ]]; then
      stack_diagnostics
      helm_die_detail "Timed out after ${STACK_TIMEOUT}s waiting for Kibana ${KB_NAME} (${state})"
    fi
    sleep "${ROLL_POLL_SECONDS}"
  done
}
