# Flow bridge

A small local service between the make workflows and the animated UI in
`ui/flow/`. It works out which of the three k3d clusters is up (`eck-gitops`,
`eck-helm` or `eck-kubectl`) or whether an in-scope Elastic Cloud Enterprise
deployment (`eck-flow-*`) is active on `ECE_URL`, reads its state, follows the
step events, and serves both to the browser. The shapes are fixed by
[CONTRACT.md](CONTRACT.md).

The bridge only reads: `kubectl get`, `helm list` / `helm history`, HTTP
GET against Elasticsearch, Kibana and the demo app through the ingress,
the applied-manifest history in `generated/kubectl/` on the kubectl path, and
HTTPS `GET /api/v1/deployments` against Elastic Cloud Enterprise on the ECE
path (plus optional traffic files in `generated/ece/`). It always names the
kube context explicitly and never changes the current one. It listens on
loopback only (`127.0.0.1` and `::1`) and refuses requests whose `Host` or
`Origin` is not local.

## Run it

```bash
make flow            # build ui/flow if missing or stale, start the bridge, print the URL
make flow-stop       # stop it
make flow-fg         # run it in the foreground (Ctrl+C to stop)
make test-flow       # offline tests (no cluster, no Docker)
```

The bridge serves on <http://127.0.0.1:8098>. `make flow FLOW_PORT=8198` picks
another port. Background mode writes `generated/flow/bridge.pid` and
`generated/flow/bridge.log`.

Python 3 standard library only; nothing to install. If `ui/flow/` or `npm` is
missing, `make flow` says so and still starts the bridge: the API works, and
`/` shows a short page explaining how to build the UI.

Without make:

```bash
python3 tools/flow/bridge.py                      # serve
python3 tools/flow/bridge.py --flow ece           # serve pinned to the ECE path
python3 tools/flow/bridge.py --once               # collect once, print the FlowState, exit
python3 tools/flow/bridge.py --validate <file>    # check a FlowState, Replay or events.jsonl
python3 tools/flow/bridge.py record start|stop|status
```

`--validate` exits 0 when the file is valid and 1 when it is not, and prints
each problem with its JSON path. It detects the kind of file; `--kind
state|replay|events` skips the detection, and `--strict` also fails on fields
the contract does not name.

## Live or idle

Every few seconds the bridge asks `k3d cluster list` which clusters exist and
checks that the API server of `k3d-eck-gitops`, `k3d-eck-helm` or
`k3d-eck-kubectl` answers.

- A cluster answers: `mode` is `live` and `flow` names it. If more than one ever answers,
  the bridge stays with the one it was already showing (`gitops` if it had
  none) and says so in `errors`. One missed probe does not count as a
  teardown; the bridge looks again before it goes idle.
- None answers: `mode` is `idle`, all cluster sections are `null`, and the UI
  falls back to replays. `run` is still filled in, because a bootstrap run
  starts before its cluster exists.

## ECE path

When `ECE_URL`, `ECE_USER` and `ECE_PASSWORD` are set in `.env` (or the
environment), the bridge also polls `GET /api/v1/deployments` with TLS
verification disabled (ECE uses self-signed certificates). Only deployments
named `eck-flow-*` are in scope; platform deployments are ignored.

```bash
FLOW_PATH=ece make flow                             # pin the bridge to the ECE path
FLOW_PATH=ece FLOW_ECE_DEPLOYMENT=eck-flow-demo make flow
python3 tools/flow/bridge.py --flow ece --once      # print one ECE FlowState
```

To demo or test the ECE flow with no live ECE endpoint, set `FLOW_ECE_FAKE` to
a scenario preset (`patch`, `minor`, `major`, `rollback`, `unknown-steps`) or a
deployment JSON file:

```bash
FLOW_PATH=ece FLOW_ECE_FAKE=patch make flow-fg
```

### Recording a live ECE run into `tools/flow/replays/`

Ensure `.env` has `ECE_URL`, `ECE_USER` and `ECE_PASSWORD` and an active
`eck-flow-*` deployment exists (`make ece-up`). Run the one-liner below to
ensure the bridge is polling `FLOW_PATH=ece`, record across every hop with
`--no-auto`, stop, and write + validate the finished `Replay` JSON directly into
`tools/flow/replays/<ID>.json`:

```bash
FLOW_PATH=ece make flow-record-ece \
  ID=live-ece-chain \
  TITLE="Live ECE upgrade chain: 8.19.5 to 8.19.23 to 9.4.9" \
  CMD="make ece-chain"
```

- **Output file**: `tools/flow/replays/live-ece-chain.json` (override the
  output directory with `FLOW_REPLAYS_DIR=<dir>`). No conversion step is needed:
  `record stop` writes the contract `Replay` JSON directly with
  `meta.source: "recorded"` and `meta.origin: "live ECE (YYYY-MM-DD)"` and
  validates it with `python3 tools/flow/bridge.py --validate`.
- **Two-step alternative** (start, run commands manually, then stop):
  `make flow-record-ece ID=live-ece-chain TITLE="Live ECE chain"` followed by
  `make ece-chain` and `make flow-record-stop`.

Recorded real runs do not ship in the repository; only synthetic demo replays
(`synthetic-ece-3zone-major.json` and `synthetic-ece-failed-rollback.json`,
marked `source: "synthetic"` and `origin: "synthetic (fake ECE)"`) ship under
`tools/flow/replays/` for offline playback. Fresh recordings you capture locally
are written to `tools/flow/replays/` so you can inspect or commit them. If
`generated/ece/traffic.stats` or `generated/ece/traffic.mode` is present,
`state.ece.traffic` reports the mode, read/write counts and failed windows; if
absent, `traffic` is omitted. API errors return a degraded `state.ece`
(`degraded: true`) with a redacted error line and never expose credentials.

## Endpoints

| Endpoint | Returns |
|----------|---------|
| `GET /api/flow/health` | `{ ok: true, service: "flow-bridge", pid }` |
| `GET /api/flow/state` | `FlowState`, from cache; never waits on a cluster |
| `GET /api/flow/events?after=<seq>` | `{ events, generation, lastSeq }` |
| `GET /api/flow/stream` | Server-Sent Events: `state`, `flow`, `ping` |
| `GET /api/flow/replays` | `{ replays: ReplayMeta[] }`, newest first |
| `GET /api/flow/replays/<id>` | `Replay`, or 404 |
| `GET /api/flow/record` | recording status |
| `POST /api/flow/record/start` | start recording; body `{ title?, id?, auto? }`; 202, or 409 if one is running |
| `POST /api/flow/record/stop` | stop and save; 200 with the saved replay's `ReplayMeta` and path, or 409 if none is running |
| `GET /` and other paths | the built UI from `ui/flow/dist`, `index.html` for unknown paths |

Notes:

- **State** is assembled from collectors that each run on their own timer (2
  to 10 seconds) with their own timeout. A collector that fails leaves its
  section `null` or empty and adds one readable line to `errors`; the others
  are unaffected. Passwords and tokens are stripped from everything served.
- **Events** carry `seq`, the 1-based line number in `events.jsonl`. When the
  file is deleted or truncated (`make teardown` does this), numbering starts
  again at 1 and `generation` goes up by one. Pass `gen=<generation>` with
  `after` to get everything from the new file instead of nothing.
- **Stream** sends a `state` event on connect, on every change and at least
  every 5 seconds; a `flow` event for each new step event (with `id:` set to
  its `seq`); and a `ping` every 15 seconds. `?after=<seq>` or a
  `Last-Event-ID` header replays the events after that point first.
- **Run state** is rebuilt from the events, and kept in memory: the last run
  stays visible after the events file is gone, which is what lets the UI show
  a finished teardown. See [When the events file goes away](#when-the-events-file-goes-away).

## When the events file goes away

`make teardown` deletes `generated/`, and the file may be replaced or
truncated at any time. The bridge then starts again at line 1 with a new
`generation`. What it does about runs it already knew:

- **Nothing is lost on the way out.** The bridge keeps the file open, so lines
  written just before the file was deleted or replaced are still read. This
  is how the `run.end` of a teardown arrives.
- **A run that had not ended** cannot be finished from the file any more. It
  stays `running` for 30 seconds, in case its script is still going and
  writes to the new file; any event with its run id picks it up again. It is
  closed as `failed` as soon as another run starts, or when the 30 seconds
  pass, whichever is first. The step that was running becomes `failed` with
  the detail "outcome unknown: the event log was removed while this step was
  running", steps that never started become `skipped`, and `notes` says that
  the outcome is unknown. `failed` here means "not known to have succeeded";
  the contract has no status for unknown. If the run reports again after
  that, its steps are put back and it carries on.
- **A run that is stuck open never hides a newer one.** `run` is the latest
  run that is still open, unless another run started after it and has ended
  since it last reported anything; then `run` is that finished run. This also
  covers a script that was killed with `kill -9` and so never wrote its end.
- **Memory is bounded.** The bridge keeps 20 runs. Finished runs go first,
  oldest first; if all 20 are open, the one that has been silent longest
  goes. A run keeps at most 500 steps, and 200 notes per step and per run.

## Recording

A recording captures what the bridge saw during a run into one `Replay` file
under `tools/flow/replays/`, which the UI can play back with no cluster.

```bash
make flow                                   # the bridge must be running
make flow-record TITLE="Patch es01 to 8.19.26"
make patch TARGET_VERSION=8.19.26           # in another terminal
# the recording stops by itself 15 seconds after the run ends
```

```bash
make flow-record-status                     # frames and events so far
make flow-record-stop                       # stop now and save
make flow-record AUTO=0 ID=my-capture       # record until stopped, with a chosen file name
```

How it works:

- A frame is stored each time the state changes; unchanged frames are
  dropped, so a quiet cluster costs nothing. Counters that tick constantly
  under traffic (the app's stats, document counts) do not count as a change
  on their own: they are stored at most every 10 seconds.
- Each frame keeps the 20 newest Kubernetes events rather than all 50.
- Step events are stored with `t`, milliseconds from the start. If a run is
  already open when recording starts, its earlier events are included at
  `t: 0` so the replay still has the plan.
- `meta` (`flow`, `kind`, `scenario`, `from`, `to`, `outcome`) comes from the
  first run that is open during the recording, and that run ending is what
  stops an automatic recording. `source` is always `recorded`. With no run at
  all, `kind` is `observation` and `outcome` is `ok`.
- The file name is the id: `--id`/`ID=`, else `<flow>-<kind>-<timestamp>`.
  An existing file is never overwritten; a suffix is added instead.
- A recording stops on its own after an hour.
- Saved files pass `python3 tools/flow/bridge.py --validate`. Pre-recorded real
  runs do not ship in git; record fresh replays locally per scenario and commit
  them when desired:

```bash
# GitOps (with eck-gitops up and make flow running)
make flow-record ID=gitops-patch TITLE="GitOps patch es01" && make patch
make flow-record ID=gitops-upgrade TITLE="GitOps upgrade" && make upgrade TARGET_VERSION=9.4.10
make flow-record ID=gitops-scenario-bad-tag TITLE="GitOps bad-tag" && make scenario-bad-tag
# (also: make scenario-happy, make scenario-mid-upgrade-fail, make scenario-restore-rollback, make scenario-kibana-fail)
# Redacted run evidence bundle into docs/samples/<run-id>:
make evidence RUN_ID=<run-id> && bash scripts/publish_sample.sh <run-id>

# Helm (with eck-helm up and make flow running)
make flow-record ID=helm-patch TITLE="Helm patch" && make helm-patch
make flow-record ID=helm-upgrade TITLE="Helm upgrade" && make helm-upgrade
make flow-record ID=helm-scenario-bad-tag TITLE="Helm bad-tag" && make helm-scenario-bad-tag
# (also: make helm-scenario-app-stopped, make helm-scenario-live-traffic, make helm-scenario-kibana-fail, make helm-scenario-restore-rollback)

# kubectl (with eck-kubectl up and make flow running)
make flow-record ID=kubectl-patch TITLE="kubectl patch" && make kubectl-patch
make flow-record ID=kubectl-upgrade TITLE="kubectl upgrade" && make kubectl-upgrade
make flow-record ID=kubectl-scenario-bad-tag TITLE="kubectl bad-tag" && make kubectl-scenario-bad-tag
# (also: make kubectl-scenario-app-stopped, make kubectl-scenario-live-traffic, make kubectl-scenario-kibana-fail, make kubectl-scenario-restore-rollback)

# ECE (starts/restarts bridge on FLOW_PATH=ece and validates output)
FLOW_PATH=ece make flow-record-ece ID=ece-upgrade TITLE="ECE upgrade" CMD="make ece-upgrade ECE_TARGET_VERSION=8.19.23"
FLOW_PATH=ece make flow-record-ece ID=ece-chain TITLE="ECE upgrade chain" CMD="make ece-chain"
FLOW_PATH=ece make flow-record-ece ID=ece-failed-plan TITLE="ECE failed plan and rollback" CMD="make ece-scenario-fail && make ece-rollback"
```

## Step events from the scripts

Scripts report what they are doing through `scripts/lib/flow_events.sh`, one
JSON line per call in `generated/flow/events.jsonl`. The top of that file
documents every function. On the GitOps path these runs are declared:

| Command | Run kind | Script |
|---------|----------|--------|
| `make up` | `bootstrap` | the whole chain, one run (each script is one step) |
| `make patch`, `make upgrade`, and the gated variants | `patch` / `upgrade` | `scripts/upgrade.sh` |
| `make gate0` | `snapshot` | `scripts/gate0.sh` |
| `make scenario-*` | `scenario` | `scripts/scenario_*.sh` |
| `make rollback-config` | `rollback` | `scripts/rollback_config.sh` |
| `make teardown` | `teardown` | `scripts/teardown.sh` |

Each run starts with its whole plan, and every plan step has an `explain`
sentence. A script that exits early still closes what it opened: the step in
progress ends as `failed`, steps that never ran end as `skipped`, and the run
ends as `failed`. During an upgrade a background watcher adds a note as each
Elasticsearch pod comes back on the new version; it only runs `kubectl get`.

Ctrl-C, `kill` and a closed terminal count as a failure too. The step in
progress ends as `failed` and the run ends as `failed`, both with a `detail`
that starts with `interrupted`. The library installs no signal handlers, so a
script stops exactly as it did before; it only looks at how the script ended.
Under macOS `/bin/bash` 3.2 a script stopped by a signal usually reports exit
status 0 to its exit handler, so the status alone is not enough. A run is a
success only when the script reached `flow_done`, or called `exit` itself
with status 0. That gives one rule for anyone adding events to a script:

```bash
flow_run_guard        # after flow_run_open, or flow_stage
...
flow_done             # the last line of the script
```

`flow_done` does nothing but record that the end was reached, and it returns
the status of the command before it, so the script's exit status does not
change. A script that has a guard and ends without `flow_done` is reported as
interrupted; a test checks that every instrumented script has it. `kill -9`
cannot be seen by the script at all: that run stays open in the file, and the
bridge deals with it as described under
[When the events file goes away](#when-the-events-file-goes-away).

`generated/flow/current_run` names the run that is open, so that the scripts
called by a run add to it instead of starting their own. Ending a run removes
the marker only if it still names that run.

Events are additive. `FLOW_EVENTS=0` turns them off completely, and nothing
fails if they cannot be written (no `jq`, read-only directory).
`tools/flow/test_flow_events.py` runs every instrumented script against stub
tools with events on and off and compares exit code, output, commands run and
files written.

## Settings

Read from the environment, then `generated/runtime.env`, then `.env`.

| Variable | Default | Meaning |
|----------|---------|---------|
| `FLOW_PORT` | `8098` | Port to serve on |
| `FLOW_EVENTS` | `1` | `0` stops scripts from writing events |
| `FLOW_DIR` | `generated/flow` | Where scripts write events and the bridge looks for them |
| `FLOW_EVENTS_FILE` | `$FLOW_DIR/events.jsonl` | Events file to follow |
| `FLOW_REPLAYS_DIR` | `tools/flow/replays` | Where recordings are saved and listed from |
| `FLOW_UI_DIST` | `ui/flow/dist` | Built UI to serve |
| `FLOW_GITOPS_CLUSTER` | `$CLUSTER_NAME`, else `eck-gitops` | k3d cluster of the GitOps path |
| `FLOW_HELM_CLUSTER` | `eck-helm` | k3d cluster of the Helm path |
| `FLOW_KUBECTL_CLUSTER` | `eck-kubectl` | k3d cluster of the kubectl path |
| `FLOW_KUBECTL_STATE_DIR` | `generated/kubectl` | Where the kubectl path keeps `applied.tsv` and `good_revisions.tsv` |
| `FLOW_PATH` | unset (`auto`) | Pin detection to `gitops`, `helm`, `kubectl` or `ece` |
| `ECE_URL` | unset | Base URL of the ECE API (HTTPS, self-signed TLS allowed) |
| `ECE_USER` | unset | ECE API user |
| `ECE_PASSWORD` | unset | ECE API password (redacted from all outputs and logs) |
| `FLOW_ECE_DEPLOYMENT` | newest active `eck-flow-*` | Name or ID of the `eck-flow-*` deployment to follow |
| `FLOW_ECE_STATE_DIR` | `generated/ece` | Where the ECE path reads optional `traffic.stats` and `traffic.mode` |
| `FLOW_ECE_FAKE` | unset | Offline ECE demo source: `patch`, `minor`, `major`, `rollback`, `unknown-steps`, or a JSON path |
| `FLOW_INGRESS_URL` | the address inside each `*.sslip.io` host name | One address for every ingress call, for remapped ports |
| `HELM` | first real Helm on `PATH`, then `/opt/homebrew/bin/helm` | Helm binary (v3 or v4); other tools named `helm` are skipped |
| `KUBECTL` | `kubectl` | kubectl binary |
| `FLOW_WATCH_INTERVAL` | `5` | Seconds between polls of the roll watcher |

The Helm path writes its events under its own worktree while it is developed
separately; point the bridge at them with `FLOW_EVENTS_FILE=<path>`.

## Files

| File | What it is |
|------|------------|
| `tools/flow/bridge.py` | HTTP server, SSE, static files, CLI |
| `tools/flow/flow_collect.py` | Detection and the collectors behind `FlowState` |
| `tools/flow/ece_collect.py` | ECE REST API collector and `EceState` builder |
| `tools/flow/flow_runs.py` | Events file follower and the reducer to `RunState` |
| `tools/flow/flow_record.py` | Recorder and replay store |
| `tools/flow/flow_contract.py` | Validator for `FlowEvent`, `FlowState` and `Replay` |
| `tools/flow/flow.sh` | What the make targets call |
| `tools/flow/fake_cluster.py` | Fake `kubectl`, `k3d`, `helm` and ingress for the tests |
| `tools/flow/fake_ece.py` | Fake ECE API server and offline scenario presets |
| `tools/flow/test_bridge.py` | Bridge tests |
| `tools/flow/test_flow_events.py` | Script instrumentation tests |
| `tools/flow/fixtures/synthetic-ece-state.json` | A synthetic (fake ECE) `FlowState` fixture for the ECE path |
| `tools/flow/replays/` | Shipped synthetic replays (`synthetic-*.json`) and locally recorded replays |
