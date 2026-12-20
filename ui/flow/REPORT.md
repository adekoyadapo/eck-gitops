# Flow UI: report for task_9d19bf06efab

Branch `flow-ui-b`, commits `5127174` to the commit that adds this file. Every
change is under `ui/flow/`. Nothing was pushed, merged or rebased, no cluster
or Docker workload was touched, and nothing ran on ports 8098 or 8099 (the mock
bridge defaults to 8097; the screenshot and keyboard scripts use port 0).

## Evidence

Run in `ui/flow` with Node 24:

| Command | Result |
|---|---|
| `npm run check` (typecheck, lint, test, build) | Passes. 7 files, 148 tests: replays 65, derive 31, run 17, real-data 12, parse 8, replay 8, mock-live 7. The build warns that replay chunks exceed 1400 kB (up to 3 MB raw); they are loaded one at a time on demand. |
| `npm run screenshots` | 30 PNGs: 10 views at 1280×800, 1440×900 and 1920×1080. "offline: no request left the local server"; "layout: no page scroll, active Pod in view in every shot". The layout check also fails if the cluster view is clipped. |
| `npm run check:keyboard` (new) | "keyboard: OK": focus enters the flyout on its close button, 25 Tab and Shift+Tab presses stay inside, Escape closes it and focus returns to "Production view", the timeline markers are one tab stop and arrow plus Enter seeks, a step title seeks, and with reduced motion the replay starts paused. |

Screenshots in `screenshots/`: `real-failed-patch-*` (the recorded failed patch
run `20261220-135648`), `helm-mid-upgrade-*`, `major-kibana-held-*`,
`bad-tag-image-pull-*`, `hypothetical-crash-*`, `gitops-mid-upgrade-*`,
`hover-es-node-*`, `production-flyout-*`, `live-mock-*`, `kubectl-slot-*`.

**Data used.** `fixtures/real/helm-events.jsonl` is helm-path
`generated/flow/events.jsonl` as of this session (509 complete lines, up to
the running `20261220-153004`); the earlier copy was an exact prefix of it.
`live-helm-state.json` and `live-helm-capture.json` are the bridge captures.
ECK source is pinned to v3.6.0 `dd1edd883c5829c36073afefc7de06c3e965974a`; each
function and message cited in `SOURCES.md` was looked up at that commit.

## Items

| # | Item | Status |
|---|---|---|
| 1 | Kibana timing | Fixed |
| 2 | Progress counts and step totals | Fixed |
| 3 | Operator queue | Fixed |
| 4 | Rollback and restore scenarios | Fixed |
| 5 | Forecast versus fact | Fixed |
| 6 | Traffic and hover history | Fixed |
| 7 | GitOps text | Fixed; the GitOps run itself is synthetic |
| 8 | Conditions, RAM, Helm route | Fixed |
| 9 | Real Helm names; re-pin to 3.6.0 | Fixed |
| 10 | Live mode | Fixed; not run against a real bridge |
| 11 | Layout at 1280×800 and up | Fixed |
| 12 | Flyout focus, keyboard markers, reduced motion | Fixed |
| 13 | Speed | Fixed |
| — | Carry-overs from build A | Done |

**1. Kibana timing.** The UI says Kibana waits on Elasticsearch only when ECK
reported the `Delayed` event ("Delaying deployment of version X since the
referenced elasticsearch is not upgraded yet"); otherwise it gives the
expected timing as an expectation. The simulator follows `AllowVersion` in
`association/conf.go`: a hold only when Kibana's version is a newer minor or
major than the lowest joined node, with the patch ignored. Tests: Delayed
appears on the major and minor replays and never on the GitOps patch; Kibana
stays on the old version while any joined node runs it; the patch expectation
is unit-tested in `derive.test.ts`. No shipped replay shows a patch replacing
Kibana mid-roll: the real patch run has no Kibana notes, and GitOps changes
Kibana in wave 20 (tested).

**2. Progress.** The tile counts a node only when it is ready, joined and
reporting the target, and is labelled "Nodes on target", "Nodes ready"
(bootstrap) or "Nodes restored" (rollback). An absent value is "—" or "No
data", never a healthy default. The lifecycle header shows passed, failed,
failed as planned, rolled back and skipped, each only when non-zero. The real
failed patch run reads "6 passed, 1 failed, 5 skipped of 12" (tested).

**3. Queue.** Every `upgradeInProgress` entry is listed with its own status,
message and exact predicate, and an empty list reads "No wait reported". The
replays write the queue the way ECK 3.6.0 does: sorted by name, `PENDING`,
`PENDING` with predicate and "Cannot restart node because of failed predicate",
`DELETED` with "Deleting pod for rolling upgrade". At most one entry is
`DELETED` and at most one node is down while the queue is non-empty (tested on
every frame of every replay).

**4. Rollback and restore.** Bad tag (`20261220-143010`), Kibana-only failure
(`20261220-143349`) and the restore drill (`20261220-145845`) carry the
recorded events unchanged (tested); the cluster beside them is simulated.
The drill ends rolled back, the refused `helm rollback` reads "failed, as
planned" rather than as the run failure, and the restore order matches
`make helm-rollback-restore`. The mid-roll crash is synthetic: its title and
badge say "Hypothetical", it carries a note, and it is the only replay where
a node crash-loops. Failure explanations come only from the plan's own text,
with no regex fallbacks.

**5. Forecast versus fact.** The node badges and the production view say
"expected priority" and note that predicates can defer a node. The elected
master is not placed last. Masters "hold no data shards". The production view
does not number Kibana or invent instances: it reads "Kibana kb01 × N" from
live data, "No Kibana reported", or "Kibana × 2" in the labelled illustrative
layout. Nothing says "being recreated".

**6. Traffic and history.** Rates come from the change in ok, retried-ok and
failed counts over a window. "Degraded" follows the run's configured limit,
not a fixed 1%. Hover history merges state changes and step notes for a
component, is scoped to the current run, and resets when the run changes
(tested).

**7. GitOps text.** Wave 0 is the ConfigMap and the `eck-stack-presync` job;
30 is the `eck-stack-postsync` job, where Kibana problems only warn. The
version change is described as one commit on a scratch branch, because
`bump-values` sets `version`, `elasticsearch.version`, `kibana.version` and
`hooks.targetCluster`. The fixtures hold no recorded GitOps run, so the GitOps
replay is synthetic, written in the real script formats.

**8. Conditions.** An empty condition list reads as no data, not "all true".
`ResourcesAwareManagement=False` is neutral, with ECK's own meaning: no
complete CPU, memory and storage figures for Desired Nodes. Helm appears on
the request path only on the Helm route, even when a Helm release exists on
the GitOps cluster (tested on the bridge fixture).

**9. Names and sources.** Releases, charts, revisions, hostnames, make targets,
step ids, commands and detail formats come from the recorded runs and the
bridge captures. `SOURCES.md` is re-pinned to 3.6.0 and cites the helm-path
scripts (`plans.sh`, `runner.sh`, `lib.sh`, `scenario.sh`, `restore.sh`,
`stack.sh`, `app.sh`, `upgrade.sh`, `rollback.sh`, `flow_events.sh`), the hook
jobs, and flow-bridge `version_catalog.py` and `CONTRACT.md`.

**10. Live.**
- **Bridge wins:** for the same run, the bridge's `RunState` (order, statuses,
  notes, command) wins over the local reducer (tested on the recorded capture).
- **Generations:** a new generation replaces the event buffer, and a
  truncated `events.jsonl` resets it (tested). The mode is not pinned in the
  URL.
- **Release history:** shows the selected release's history (tested on the
  bridge fixture).
- **Replay list:** a recording the bridge lists replaces a bundled copy and
  goes first. Bundled replays keep manifest order, so the default without a
  bridge is not the empty-cluster recording (tested).
- **The failed patch run:** it reads as a failed wait step
  (`make helm-stack-wait-es`) and suggests no rollback (tested on the real
  events and visible in `real-failed-patch-*`).
- **Not done:** I did not run against a real bridge, because it lives on
  8098/8099. Live mode was exercised with `npm run mock-live` and the
  recorded capture.

**11. Layout.** A compact layout for heights up to 940 px and widths up to
1599 px keeps the story band, request path, cluster and tech panel on screen.
The screenshot run checks every shot at all three sizes for page scroll, a
clipped cluster view, and the active Pod being out of view. The lifecycle
list still scrolls inside its panel (12 to 23 steps) and follows the current
step. Some long texts are truncated with the full text on hover: the
headline at two lines below 940 px, KPI sub-lines, and node state labels such
as "Crash loo…" at 1280.

**12. Focus and keyboard.** The flyout traps Tab itself among real tab stops.
This fixes a leak found by the new keyboard check: Tab escaped through the
roving phase tabs. Focus goes back to the opener on close, Escape included.
Timeline markers are a roving toolbar. Reduced motion starts paused and does
not autoplay the next replay.

**13. Speed.** Speeds are 1, 2, 4, 8 and 16×; the default is 2×, so one
recorded node restart (about 95 s) takes under a minute. A URL speed outside
that list is ignored, and transitions are cut at 8× and above.

**Carry-overs.** Argo CD wave view (Tech panel, GitOps), Helm release history
view, selectable flyout phases, the full per-node predicate list in hover
cards, and click-to-seek on step titles and timeline markers. These are
reimplemented, not copied from build A.

## What remains illustrative

The badge separates three kinds: "recorded run" (events only), "real step
events · cluster simulated", and "illustrative" or "hypothetical".

- **Simulated cluster state in the five replays based on real runs:**
  - Pod phases and timings between the recorded notes, pull and start
    durations, shard counts and unassigned shards, health colours during a
    restart, and traffic numbers.
  - The queue contents at each moment, modelled on the ECK 3.6.0 rules and
    not captured.
  - The Kibana Pod at the start of a run when no note names it.
- **Elected master:** where it is known, it comes from the run's "(…, the
  elected master)" notes. Which master is elected next is the simulator's
  pick, not data.
- **The GitOps run `20261219-150000` is entirely synthetic:**
  - the Argo CD states and timings, `es02`, and the Kibana Pod names
    `kb01-kb-6c9d7f8b4d-q7xkz` and `kb01-kb-7d5c9f6b8-m2vkq`;
  - its operator is 3.5.0 (the flow-bridge `install_eck.sh` default), while
    its queue wording follows 3.6.0.
- **The hypothetical mid-roll crash** (runs `20261221-100000` and
  `20261221-101000`, 9.4.10 → 9.5.8) is synthetic, including
  `kb01-kb-6d8f7c9b5-r4tzp`. It is labelled as hypothetical everywhere.
- **The production view** is an illustrative layout ("Kibana × 2", warm and
  hot tiers) unless live data is present. Its order is a forecast.
- **Real runs not used:**
  - The earlier restore drill `20261220-143652`, which failed at app-start,
    is cited in the replay note but not shipped.
  - Bad-tag run `20261220-142547`, where `helm rollback` itself failed, is
    not shipped; `20261220-143010`, which succeeded, is.
  - `20261220-153004` (live traffic) was still running and is not used.
