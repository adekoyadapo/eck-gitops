# ECE Path

The ECE path provisions, upgrades, and validates an Elasticsearch + Kibana deployment (`eck-flow-*`) on a live Elastic Cloud Enterprise (ECE) control plane via the `/api/v1/deployments` REST API, and runs `app/search_demo` locally against the deployment endpoint.

```bash
cp .env.example .env                        # once, then fill in ECE credentials
make ece-preflight                          # check connectivity, zones, and allowed hops
make ece-up                                 # create (or reuse) healthy eck-flow-* deployment and start search-demo
make ece-status                             # show deployment version/health and local search-demo app state
make ece-app-mode MODE=peak                 # switch search-demo traffic to peak (~15 writes/s, ~30 searches/s)
make ece-upgrade ECE_TARGET_VERSION=9.5.8   # run rolling version upgrade
make ece-app-report                         # print request counts, rates, latency, and failed windows
make ece-app-stop                           # stop local search-demo process
make ece-scenario-fail                      # submit a bad setting plan and observe failure (time-boxed)
make ece-rollback                           # cancel pending plan or submit clean recovery plan
make ece-teardown FORCE=1                   # stop local search-demo, clear PID/stats, initiate deployment shutdown
```

All local runtime state and credentials live under `generated/ece/` (git-ignored). Only deployments named `eck-flow-*` are in scope; platform deployments are never touched.

## Prerequisites

Set the following in `.env`:

```env
ECE_URL="https://your-ece-endpoint:12443"
ECE_USER="admin"
ECE_PASSWORD="your-password"
ECE_REGION="ece-region"
ECE_DEPLOYMENT_SUFFIX="demo"
```

When `ECE_DEPLOYMENT_SUFFIX` is omitted, operational targets resolve `eck-flow-demo` if present or the newest active `eck-flow-*` deployment.

## Demo Search App (`app/search_demo`)

Because ECE does not host arbitrary application containers, `make ece-up` (and `make ece-app-start`) runs the shared `app/search_demo` Python workload locally in the background pointed at `https://<deployment-endpoint>:9243`:

- **Automatic startup on `make ece-up`**: After creating a deployment and waiting for it to become healthy — or when the target `eck-flow-*` deployment already exists and is healthy — `ece-up` starts `search-demo` in `offpeak` mode unless `ECE_DEPLOY_APP=0`.
- **Idempotent process management**: PID is tracked in `generated/ece/app.pid` and logs are written to `generated/ece/app.log` (never containing credentials). Re-running `make ece-up` or `make ece-app-start` leaves a live `search-demo` process running and replaces stale PID files. If the app fails to start during `make ece-up`, a warning naming `generated/ece/app.log` is printed and `ece-up` still exits `0` unless `ECE_APP_REQUIRED=1`.
- **Lazy virtualenv caching**: If the host `python3` does not have `elasticsearch` from `app/requirements.txt`, `scripts/ece/app_start.sh` creates and caches `generated/ece/app-venv` on first start.
- **Elasticsearch bootstrap & insecure TLS**: Connects with `ES_VERIFY_CERTS=false` (`ES_INSECURE=true`) because ECE endpoints use self-signed TLS, reads the `elastic` password from `generated/ece/elastic_password` (`ECE_PASSWORD` from `.env` is never used by the app), and idempotently creates ILM policies (`orders-policy`, `logs-search-policy`), index templates (`auto_expand_replicas: 0-1`), the `orders` write alias (`orders-000001`), and the `logs-search-demo` data stream.
- **HTTP endpoints**: Listens on `http://127.0.0.1:${ECE_APP_PORT}` (default `http://127.0.0.1:8097`; ports `8098` and `8099` are rejected):
  - `GET /healthz` — readiness check (`200 {"status": "ok"}` once bootstrap completes and `orders` responds; `app_start.sh` polls up to 60 s).
  - `GET /stats` — per-operation metrics snapshot.
  - `GET /mode` and `PUT /mode` — inspect or switch traffic mode.
- **Modes & stats contract**:
  - `offpeak` (default): ~1.5 writes/s (`orders_index` + `logs_bulk_index`) and ~3 searches/s (`orders_search` + `logs_search`).
  - `peak`: ~15 writes/s and ~30 searches/s (`make ece-app-mode MODE=peak`).
  - Reads `generated/ece/traffic.mode` every second and atomically rewrites `generated/ece/traffic.stats` every second (`reads_ok`, `reads_err`, `writes_ok`, `writes_err`, `failed_windows`, `latency_ms`) for `tools/flow/ece_collect.py` and `make ece-app-report`.
- **Stopping & cleanup**:
  - `make ece-app-stop` stops the background process and removes `generated/ece/app.pid` (keeping `traffic.stats` for `make ece-app-report`).
  - `make ece-teardown FORCE=1` and `make ece-clean` stop the app and remove `app.pid`, `traffic.stats`, and `traffic.mode` when removing the deployment.
  - `make ece-status` prints deployment status alongside app state (`running`/`stopped`, URL, mode, and read/write counts) without credentials.

### App Variables

| Variable | Default | Purpose |
|----------|---------|---------|
| `ECE_DEPLOY_APP` | `1` | Set to `0` to skip starting `search-demo` during `make ece-up` |
| `ECE_APP_PORT` | `8097` | Local loopback TCP port for `/healthz`, `/stats`, and `/mode` (`8098` and `8099` are reserved) |
| `ECE_TRAFFIC_MODE` | `offpeak` | Initial traffic mode (`offpeak` or `peak`) for `make ece-up` and `make ece-app-start` |
| `ECE_APP_REQUIRED` | `0` | Set to `1` to make `make ece-up` exit non-zero if `search-demo` fails to start |
| `ECE_APP_ES_URL` | unset | Optional Elasticsearch URL override for offline/local testing without querying ECE |

## Topology

- **Elasticsearch (`main-elasticsearch`)**: 1–3 availability zones (auto-selected from healthy allocator capacity; 3 zones observed on 2026-12-21, 1 GiB memory per zone, roles `master`, `data_hot`, `data_content`, `ingest`).
- **Kibana (`main-kibana`)**: 1–2 instances (2 instances across `zone-2` and `zone-3` on a 3-zone deployment, 1 GiB memory per instance).

## Allowed Upgrade Hops (Verified via `make ece-preflight`, 2026-12-21)

Queried live from `GET /api/v1/regions/ece-region/stack/versions`:

- From `8.19.5`: `8.19.23, 8.19.24, 8.19.26, 9.2.8, 9.4.6, 9.4.9, 9.5.6, 9.5.8, 9.6.0`
- From `8.19.23`: `8.19.24, 8.19.26, 9.4.9, 9.5.6, 9.5.8, 9.6.0` (`9.2.8` and `9.4.6` are refused)
- From `9.4.9`: `9.5.6, 9.5.8, 9.6.0`
- From `9.5.8`: `9.6.0`

## Observed Traffic & Rolling Upgrade Behaviour (2026-12-21 / 2026-12-22 UTC)

- **Historical validation run note** (captured on 2026-12-21 with the earlier standalone generator before unifying on `app/search_demo`; live `ece-up` + `search-demo` validation against ECE is pending next live deployment run):
  - `offpeak` (60.3 s window): `120` writes (`1.99 writes/s`), `60` reads (`1.00 reads/s`), `0` errors (`p50=63.3 ms`, `p95=71.2 ms`).
  - `peak` (60.7 s window): `2,440` writes (`40.23 writes/s`), `610` reads (`10.06 reads/s`), `0` errors (`p50=65.7 ms`, `p95=105.5 ms`).
- **Minor upgrade `9.4.9 -> 9.5.8` under peak traffic** (observed live; pre-recorded real replays do not ship in git — record fresh runs locally with `FLOW_PATH=ece make flow-record-ece`):
  - Plan execution took `424.0 s` (`321.3 s` for Elasticsearch across `zone-2 -> zone-3 -> zone-1`, then `95.9 s` `rolling-upgrade` for Kibana).
  - Traffic delta across the recorded `434.2 s` capture: `4,130` reads OK / `0` failed; `16,504` writes OK / `16` failed (`99.90%` write success).
  - All `16` write failures occurred in a single 1-second window (`2026-12-22T00:41:38Z`) while `zone-1` rotated to `9.5.8` (request timeout ceiling `4.0 s`). Zero read requests failed.
  - Earlier hops (`8.19.5 -> 8.19.23` and `8.19.23 -> 9.4.9`) under peak traffic: **UNVERIFIED** in the 2026-12-21 validation session because the existing `9.4.9` deployment was preserved.

## Observed Failure & Rollback Behaviour (600 s Time Box, 2026-12-21 / 2026-12-22 UTC)

Observed on live ECE (`ECE_SCENARIO_TIMEOUT=600`; record fresh locally with `FLOW_PATH=ece make flow-record-ece`):

1. Submitting `elasticsearch.user_settings_yaml: 'this.setting.does.not.exist: "true"'` via `PUT /api/v1/deployments/<id>` passes API schema validation (`plan-validator`).
2. During `rolling-upgrade`, ECE mutates only the first target group (`zone-2` instance) and attempts to start the container `4` times over ~`109 s`.
3. After `4` failed start attempts, ECE **automatically reverts the container mutation** on that instance (`rollback-clean-up` succeeds, and Elasticsearch `/_cluster/health` stays `green` on `9.5.8`), then ends the plan attempt (`plan-completed: error`) after **`213.3 s`** total with `ClusterFailure:InstancesAreNotRunning`.
4. **Control-plane state does not self-heal**: after the attempt ends (verified again after a `30 s` post-failure wait), `plan_info.pending` is empty (`false`), `plan_info.healthy` remains `false`, and the failed plan remains in `plan_info.current`. Behaviour beyond the `600 s` time box is **UNVERIFIED**.
5. **Manual recovery (`make ece-rollback`)**:
   - If a plan is still in `plan_info.pending`, `rollback.sh` calls `DELETE /api/v1/deployments/<id>/<res_type>/<ref_id>/plan/pending` (**UNVERIFIED** in this run because the attempt finalized in `213.3 s` before `make ece-rollback` ran).
   - When `plan_info.pending` is already empty and `plan_info` is unhealthy, `rollback.sh` submits a clean plan (`PUT /api/v1/deployments/<id>` with the invalid setting stripped from the last healthy plan), restoring `Healthy: true` and `Pending Plan: none` in ~`5 s`.

## Recording ECE Replays Locally

Pre-recorded real runs do not ship in the repository (only `synthetic-ece-3zone-major.json` and `synthetic-ece-failed-rollback.json` ship under `tools/flow/replays/`). Record fresh ECE scenarios locally with:

```bash
FLOW_PATH=ece make flow-record-ece \
  ID=ece-upgrade \
  TITLE="Live ECE upgrade: 8.19.5 to 8.19.23" \
  CMD="make ece-upgrade ECE_TARGET_VERSION=8.19.23"

FLOW_PATH=ece make flow-record-ece \
  ID=ece-chain \
  TITLE="Live ECE upgrade chain: 8.19.5 to 8.19.23 to 9.4.9" \
  CMD="make ece-chain"

FLOW_PATH=ece make flow-record-ece \
  ID=ece-failed-plan \
  TITLE="Live ECE failed plan and rollback" \
  CMD="make ece-scenario-fail && make ece-rollback"
```

## Layout

```text
docs/ece/
  README.md             overview, search-demo usage, verified upgrade/rollback behaviour
  PLAN_STEPS.md         observed ECE plan_attempt_log step sequences
  UPGRADE_FLOW.md       API endpoints and upgrade flow summary
  samples/              sanitized sample API payloads (used by FakeEce.from_samples)
scripts/ece/
  ece_api.py            JSON inspection, plan builder, ES auth check, and app status/report helper
  lib.sh                shared API wrapper, app settings, and deployment resolver
  preflight.sh          API connectivity, allocator zones, and allowed hops
  up.sh                 idempotent deployment creation and local search-demo startup
  status.sh             deployment version/health and local search-demo status summary
  upgrade.sh            rolling version upgrade with zone/step logging
  scenario_fail.sh      time-boxed bad-setting failure scenario
  rollback.sh           pending-plan abort and clean-plan recovery
  app_*.sh              start, mode, report, and stop wrappers for app/search_demo
  creds.sh              writes local access summary to generated/ece/access.txt
  clean.sh              removes shut-down/extra eck-flow-* deployments and cleans app state
  teardown.sh           stops local search-demo and initiates deployment shutdown (FORCE=1)
  lint.sh               bash -n, shellcheck -x, and make dry-run checks
mk/ece.mk               ece-* make targets
tools/flow/replays/
  synthetic-ece-3zone-major.json      synthetic 3-zone major upgrade demo (fake ECE)
  synthetic-ece-failed-rollback.json  synthetic failed plan and rollback demo (fake ECE)
```
