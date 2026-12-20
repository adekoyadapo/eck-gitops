# Flow UI

An animated view of how ECK upgrades Elasticsearch and Kibana: the run's steps,
who acts at each step, and what every node, Kibana Pod, the app and the snapshot
repository are doing. It shows a flow cluster **live** (from the flow bridge) or
plays a **replay**, and always says which.

The data shapes and endpoints are defined in [`docs/flow/CONTRACT.md`](../../docs/flow/CONTRACT.md).
What the UI says about operator behaviour is sourced in [`SOURCES.md`](SOURCES.md).

## Run it

Requires Node 24 and npm 11.

```sh
cd ui/flow
npm install
npm run dev          # http://localhost:5173, proxies /api to the bridge on 127.0.0.1:8098
```

Without a bridge the app falls back to the bundled replays on its own. To point
the dev server at another bridge: `FLOW_BRIDGE_URL=http://127.0.0.1:8099 npm run dev`.

### Live mode without a cluster

`npm run mock-live` starts a stand-in bridge on `127.0.0.1:8098` that implements
every contract endpoint (`/api/flow/health`, `state`, `events?after=`, `stream`,
`replays`, `replays/<id>`) by playing a replay as if it were happening now, and
serves `dist/`:

```sh
npm run build
npm run mock-live                                    # http://127.0.0.1:8098/
npm run mock-live -- --replay gitops-patch-8.19.5-8.19.26 --speed 4 --loop
npm run mock-live -- --start 120000 --port 8099      # begin two minutes in
npm run mock-live -- --idle                          # bridge up, mode "idle"
```

Or run `npm run dev` in another terminal to develop against it.

## Build

```sh
npm run build        # type-checks, then writes dist/ with relative asset paths
npm run preview      # serves dist/ on :4173 (also proxies /api)
```

The bridge serves `dist/` from `/`. Everything the page needs (fonts, logos,
replays) is in `dist/`; it makes no requests outside its own origin.

## Checks

```sh
npm run typecheck    # tsc -b
npm run lint         # eslint
npm test             # vitest: replay engine, run/state handling, parsing, derivations,
                     # shipped replays, mock bridge endpoints
npm run check        # all of the above plus build
npm run screenshots  # needs a build and Google Chrome (or `npx playwright install chromium`)
```

`npm run screenshots` serves `dist/` with no bridge, blocks every request that
leaves that server, takes the screenshots in `screenshots/` at 1440×900 and
1920×1080, runs a playback smoke test, and takes the live shot against
mock-live. It prints any blocked request or page error and fails on them.

## Using it

- **Live or replay** is chosen on load as the contract says: if the bridge
  answers `mode: "live"` the view follows it, otherwise it plays a replay. The
  badge on the left always says which (and, for replays, whether the replay is
  *recorded* or *illustrative*). Switch with the Live / Replay control.
- **Flows** come from the data: every flow in the contract, every flow the
  bridge reports in `detected`, and every flow that has a replay. A flow with
  none of those (kubectl, for now) shows a "not available yet" panel.
- **Hover or focus** any step, actor, node, card or chip for a card that
  explains it, shows its live details, and lists what happened to it across the
  run with the current action marked. `Esc` closes it.
- **Replay controls:** Space plays and pauses, `[` and `]` jump between steps,
  arrow keys move the focused scrubber by 5 s (Shift for 30 s), markers on the
  scrubber are step starts (failures red, rollbacks yellow, the end teal).
- **Production view** shows a production-style layout and the order ECK would
  restart it in; in live Helm mode it uses the real nodeSets and marks progress.
- URL options make a view linkable: `?mode=replay&replay=<id>&t=2:30&paused=1`,
  `&speed=8`, `&flow=helm`, `&hover=pod:es01-es-data-1`, `&flyout=1`,
  `&tech=events` (tabs: `now`, `resources`, `events`, `source`).

Motion follows `prefers-reduced-motion`. Layout is designed for 1280 to 1920 px
wide; at 1600 px and above the technical panel moves to its own column.

## Replays

Illustrative replays are generated, not hand-edited:

```sh
npm run gen:replays  # writes src/replays/<id>.json and src/replays/manifest.json
```

| Replay | What it shows |
|---|---|
| `gitops-patch-8.19.5-8.19.26` | GitOps patch upgrade through Git, Argo CD sync waves and the PostSync check. |
| `helm-patch-app-stopped` | Helm patch upgrade with the search app stopped. |
| `helm-major-live-traffic` | Helm major upgrade 8.19.26 → 9.4.10 with the app at peak traffic. |
| `helm-bad-tag-rollback` | Bad image tag: the first node cannot pull, the roll stops, `helm rollback`. |
| `helm-mid-upgrade-restore` | A node fails part-way through a major upgrade: reinstall the previous version and restore the snapshot. |
| `helm-kibana-fail-rollback` | Kibana-only change fails; the old Pod keeps serving; `helm rollback`. |

Recorded replays (real runs) are written by the bridge to `tools/flow/replays/`
and listed by `/api/flow/replays`; the UI lists them first and labels them
*recorded*.

### Add an illustrative replay

1. Write a scenario function in `scripts/replays/scenarios.ts` (copy
   `helmPatchAppStopped` as a start). It creates `new Sim({ id, title, flow,
   kind, from, to, recordedAt, runId, initial, seed })` with `initial` from
   `helmInitial()` or `gitopsInitial()` in `scripts/replays/topologies.ts`,
   calls `sim.runStart(plan)` with every step and its `explain`, then
   `sim.stepStart` / `sim.note` / `sim.stepEnd` / `sim.runEnd`, uses
   `rollNode()` and `recreateKibana()` from `sim.ts` for the operator's work,
   and returns `finish(sim)`. Every step needs an actor; every `explain` must be
   backed by `SOURCES.md`. Illustrative replays get `source: "illustrative"`
   from the generator.
2. Add it to `SCENARIOS` at the end of the file.
3. `npm run gen:replays && npm test`. The generator refuses a replay that breaks
   the invariants in `scripts/replays/check.ts`, and the tests check that the
   committed JSON matches the generator and that no more than one node is down
   at a time.

The UI picks up new files in `src/replays/` automatically (they are loaded on
demand, one chunk per replay).

## Layout of the code

| Path | What |
|---|---|
| `src/contract.ts` | Contract types, kept identical to `CONTRACT.md`. |
| `src/lib/parse.ts` | Tolerant readers for bridge and replay JSON (a bad section becomes `null` plus a message, never a crash). |
| `src/lib/run.ts` | Rebuilds `RunState` from step events, the same way the bridge does; buffers events across truncation. |
| `src/lib/replay.ts` | Replay engine: state, events and run at time `t`, step markers, clock. |
| `src/lib/derive.ts` | Headline figures, the plain-language line, node display states, per-component histories. |
| `src/lib/explain.ts` | Sourced wording: predicates, step and component explanations, what the operator waits on. |
| `src/lib/topology.ts` | ECK restart order for any set of nodeSets. |
| `src/data/` | Bridge client, live follower (SSE with polling fallback), replay player, bundled replays. |
| `src/components/` | The views. |
| `scripts/replays/` | Replay simulator, scenarios and invariant checks. |
| `scripts/mock-live.ts` | Stand-in bridge. |
| `scripts/screenshots.ts` | Headless screenshots and offline check. |
