# Flow UI: worker report

Branch `flow-ui-b`, 10 commits from `b77659a` to the commit adding this file. Every
change is under `ui/flow/`. Nothing was pushed, and no cluster or Docker
workload was touched.

## Evidence

Run in `ui/flow` with Node 24 and npm 11:

| Command | Result |
|---|---|
| `npm run typecheck` (`tsc -b`) | clean |
| `npm run lint` (`eslint .`) | clean, no warnings |
| `npm test` (`vitest run`) | 6 files, 81 tests passed: mock-live 6, replays 32, derive 19, parse 8, replay 6, run 10 |
| `npm run build` | OK, `dist/` with relative asset paths. Replay chunks are 0.2 to 1.3 MB (8 to 71 kB gzipped) and load on demand; the warning limit is raised for them in `vite.config.ts`. |
| `npm run screenshots` | 14 PNGs written. Its smoke test: "auto-selected replay (badge "Replay illustrative · not a real run"), clock 0:00 -> 0:40, 6 steps started: OK". Its offline check: "offline: no request left the local server". |

**Offline:** the screenshot script serves `dist/` with no bridge and blocks and
reports every request to any other origin; none were made. Fonts, logos and
replays are all bundled. The dev proxy (`/api` → `FLOW_BRIDGE_URL`, default
`127.0.0.1:8098`) was checked against mock-live on another port.

**Screenshots** (`screenshots/`, each at 1440×900 and 1920×1080):
`gitops-mid-upgrade`, `helm-mid-upgrade` (masters and data, master-2
restarting), `hover-es-node`, `failed-step-rollback` (bad tag, `helm rollback`),
`production-flyout`, `live-mock` (live via `npm run mock-live`'s server),
`kubectl-slot`.

## Not done, different, or unsure

- **No recorded replays exist yet.** The UI lists recorded replays from
  `/api/flow/replays` first and labels them, but this was only exercised with
  mock-live serving the bundled files.
- **Helm path guesses.** The Helm make targets, `helm/values/eck-stack.yaml`, and
  the ingress-nginx and MinIO chart versions in the Helm replays are assumed,
  because the Helm path was not built yet. Details are in `SOURCES.md`.
- **Kibana `yellow`** while the new Pod crash-loops and the old one serves is an
  assumption.
- **Illustrative timings are compressed.**
- **Live mode** was only tested against mock-live, not a real bridge.
- **Elastic wordmark:** the word "elastic" is set in type next to the official
  mark.

## Contract ambiguities and the assumption taken

- **What `detected` means for the tabs.** The UI shows the union of the contract's
  flow names, the `detected` keys and the replay flows. A flow with no detection
  and no replay shows "not available yet".
- **Whether `/events` spans runs.** The UI rebuilds the run from the latest
  `run.start` and the events after it.
- **Whether the SSE stream replays past events on connect.** The UI assumes not and
  fetches `/events?after=<last seq>` on every (re)connect. A lower `seq` or a
  new `run_id` is treated as truncation, and the UI resyncs from `after=0`.
- **Replay frame cadence** is not defined. The engine takes the last frame at or
  before `t`.
- **Mode chosen at load.** `mode: "idle"` or an unreachable bridge picks replay.
  `?mode=live` with no bridge shows live labelled "bridge not answering".
- **`recordedAt`** is read as the start of the recording.
- **Replay ids in both places.** A bundled replay wins over a bridge copy with the
  same id unless the bridge copy is `recorded`.
- **API paths.** The UI calls absolute `/api/flow/...` paths, which assumes the
  bridge serves the UI at `/`.
