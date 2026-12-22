# Elastic Cloud Enterprise (ECE) Upgrade Flow

Summary of how ECE executes and recovers deployment plan changes via `/api/v1/deployments`.

## Upgrade Sequence

1. **Plan Submission (`PUT /api/v1/deployments/{id}`)**: Submits updated `version` fields for `main-elasticsearch` and `main-kibana`.
2. **Pre-Roll Checks**: ECE runs `plan-validator`, `calculate-incremental-elasticsearch-change`, safety/plugin/prerequisite checks, `suspend-snapshotting`, and `check-upgrade-rules`, while Kibana waits in `wait-elasticsearch-version`.
3. **Per-Zone Rolling Upgrade (`rolling-upgrade`)**: ECE rotates Elasticsearch instances one zone at a time, putting the active zone's instance in maintenance mode, upgrading it, waiting for cluster recovery, and moving to the next zone.
4. **Kibana Roll & Cleanup**: Once Elasticsearch reaches the target version, Kibana runs its own `rolling-upgrade`, clears maintenance mode (`set-maintenance`), retires replaced containers (`clean-up`), and finishes `plan-completed`.

## Endpoints

| Action | Endpoint |
| :--- | :--- |
| **List Deployments** | `GET /api/v1/deployments?show_metadata=true` |
| **Trigger Upgrade / Recovery** | `PUT /api/v1/deployments/{id}` |
| **Poll Status & Step Logs** | `GET /api/v1/deployments/{id}?show_plan_logs=true&show_plans=true&show_plan_history=true` |
| **Abort Pending Plan** | `DELETE /api/v1/deployments/{id}/{resource}/{ref_id}/plan/pending` |
| **Stack Versions & Allowed Hops** | `GET /api/v1/regions/{region}/stack/versions` |

## Allowed Upgrade Hops (Verified 2026-12-21)

- `8.19.5` -> `8.19.23, 8.19.24, 8.19.26, 9.2.8, 9.4.6, 9.4.9, 9.5.6, 9.5.8, 9.6.0`
- `8.19.23` -> `8.19.24, 8.19.26, 9.4.9, 9.5.6, 9.5.8, 9.6.0` (`9.2.8` and `9.4.6` refused)
- `9.4.9` -> `9.5.6, 9.5.8, 9.6.0`
- `9.5.8` -> `9.6.0`

## Failure & Recovery Semantics (Observed Within 600 s Time Box)

When an invalid runtime setting (`this.setting.does.not.exist: "true"`) passes schema validation, ECE mutates the first zone's container during `rolling-upgrade`. Observed on 2026-12-21 / 2026-12-22 UTC:

- After `4` failed container start attempts (~`109 s`), ECE reverts the mutated container back to its prior configuration, runs `rollback-clean-up`, and ends the attempt at `213.3 s` with `ClusterFailure:InstancesAreNotRunning` while the Elasticsearch cluster remains `green`.
- The deployment's `plan_info.healthy` stays `false` (with `pending` empty and the failed plan in `current`); `make ece-rollback` restores `Healthy: true` by cancelling any in-flight `pending` plan (if still active, **UNVERIFIED** after completion) and submitting a clean recovery plan via `PUT /api/v1/deployments/{id}`.
