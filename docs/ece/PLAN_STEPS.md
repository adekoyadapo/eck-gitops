# ECE Upgrade Plan Steps

Exact `plan_attempt_log` steps observed from live Elastic Cloud Enterprise (`GET /api/v1/deployments/{id}?show_plan_logs=true`) on **2026-12-21 / 2026-12-22 UTC**.

## 1. Minor Version Upgrade (`9.4.9 -> 9.5.8`, 3 Zones)

Observed on live ECE (`424.0 s` total across Elasticsearch and Kibana; record fresh runs locally with `FLOW_PATH=ece make flow-record-ece`).

### Elasticsearch (`main-elasticsearch`, `321.3 s`, 20 steps)

1. `plan-validator` (`9 ms`) — validates plan schema.
2. `log-initial-plan-data` (`1 ms`) — records plan attempt metadata.
3. `detect-plan-strategy` (`2 ms`) — selects `rolling` upgrade strategy.
4. `calculate-incremental-elasticsearch-change` (`15 ms`) — computes 3-instance version mutation diff.
5. `resolve-instances-acls` (`2 ms`) — updates allocator network ACLs.
6. `validate-plan-safety` (`2 ms`) — checks cluster safety preconditions.
7. `validate-elasticsearch-plugin-versions` (`3 ms`) — checks plugin compatibility.
8. `add-shield-user` (`84 ms`) — refreshes internal constructor user.
9. `validate-plan-prerequisites` (`154 ms`) — checks live cluster prerequisites.
10. `suspend-snapshotting` (`160 ms`) — pauses scheduled snapshotting during upgrade.
11. `ensure-s3-resources` (`3 ms`) — checks snapshot repository configuration.
12. `get-snapshot-settings` (`2 ms`) — loads snapshot settings.
13. `check-upgrade-rules` (`4 ms`) — verifies stack version hop rules.
14. `rolling-upgrade` (`320,271 ms`) — rolls Elasticsearch instances one zone at a time (`zone-2 -> zone-3 -> zone-1`), placing each instance in maintenance mode while upgrading it.
15. `resize-instances` (`12 ms`) — reconciles container sizing.
16. `set-maintenance` (`7 ms`) — clears maintenance mode.
17. `apply-plan-settings` (`10 ms`) — applies cluster plan settings.
18. `post-plan-cleanup` (`79 ms`) — runs post-plan cleanup tasks.
19. `clean-up` (`4 ms`) — retires old container resources.
20. `plan-completed` (`0 ms`) — marks the Elasticsearch plan attempt `success`.

### Kibana (`main-kibana`, `423.8 s` elapsed including wait on ES, 19 steps)

1. `plan-validator` (`15 ms`)
2. `log-initial-plan-data` (`2 ms`)
3. `detect-plan-strategy` (`2 ms`)
4. `set-maintenance` (`7 ms`) — places Kibana instances in maintenance mode during the plan.
5. `calculate-incremental-kibana-change` (`8 ms`)
6. `wait-elasticsearch-version` (`323,143 ms`) — blocks until `main-elasticsearch` finishes upgrading to `9.5.8`.
7. `wait-until-elasticsearch-is-accessible` (`1,149 ms`)
8. `resolve-instances-acls` (`4 ms`)
9. `validate-plan-prerequisites` (`5 ms`)
10. `create-es-users` (`170 ms`)
11. `add-shield-user` (`86 ms`)
12. `checking-for-read-only-indices` (`21 ms`)
13. `suspend-snapshotting` (`498 ms`)
14. `wait-for-pending-snapshot` (`92 ms`)
15. `rolling-upgrade` (`95,939 ms`) — upgrades the 2 Kibana instances (`zone-2`, `zone-3`) to `9.5.8`.
16. `wait-until-elasticsearch-is-accessible` (`227 ms`)
17. `set-maintenance` (`6 ms`) — clears maintenance mode.
18. `clean-up` (`3 ms`)
19. `plan-completed` (`0 ms`)

*(Note: A step named `kibana-upgrade` was **not** observed; Kibana uses `rolling-upgrade`.)*

## 2. Allowed Upgrade Hops (`make ece-preflight`, 2026-12-21)

- `8.19.5` -> `8.19.23, 8.19.24, 8.19.26, 9.2.8, 9.4.6, 9.4.9, 9.5.6, 9.5.8, 9.6.0`
- `8.19.23` -> `8.19.24, 8.19.26, 9.4.9, 9.5.6, 9.5.8, 9.6.0` (`9.2.8` and `9.4.6` refused)
- `9.4.9` -> `9.5.6, 9.5.8, 9.6.0`
- `9.5.8` -> `9.6.0`

## 3. Failed Plan Scenario (`user_settings_yaml`, 600 s Time Box)

Observed on live ECE on `9.5.8` (`213.3 s` attempt duration, 15 Elasticsearch steps; record fresh runs locally with `FLOW_PATH=ece make flow-record-ece`):

1. Pre-roll steps `plan-validator` through `get-snapshot-settings` (`12` steps) succeed in `< 0.5 s`.
2. `rolling-upgrade` (`212,743 ms`, `stage: in_progress`, `status: pending` -> marked `failed` when the attempt ends):
   - Stops and mutates the first instance (`zone-2`), then fails to start Elasticsearch after `4` attempts (~`109 s`).
   - Logs `Found one or many instances in group [...] that failed to start. Attempting to revert changes.` and reverts that instance back to the working `9.5.8` configuration (`Finished rollback for instances [...]`), restoring `green` Elasticsearch health.
3. `rollback-clean-up` (`5 ms`, `status: success`) — runs `always rollback` cleanup (re-enabling snapshotting).
4. `plan-completed` (`0 ms`, `status: error`) — ends the attempt with `ClusterFailure:InstancesAreNotRunning` (`Plan change failed: Some instances were not running`).

*(Note: `stop-instances`, `wait-until-stopped`, `deallocate-instances`, `wait-until-deallocated`, and `delete-instances` are deployment shutdown steps, **not** failed-upgrade steps.)*

After `plan-completed: error`, `plan_info.pending` is empty and `plan_info.healthy` remains `false` with the failed plan in `plan_info.current` until `make ece-rollback` submits a clean plan (`5 s` recovery). Behaviour beyond the `600 s` time box is **UNVERIFIED**.
