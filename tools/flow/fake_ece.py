"""Test double and offline demo source for the ECE path (`tools/flow/ece_collect.py`).

Models the JSON payloads returned by Elastic Cloud Enterprise 4.x
(`GET /api/v1/deployments` and `GET /api/v1/deployments/{id}?show_plan_logs=true…`),
grounded in `docs/ece/samples/{create,upgrade}.json` and the real plan-attempt
logs captured under `generated/ece/runs/*/`.

Step IDs and order in the default fake come strictly from real ECE 4.2.2 runs,
with no snapshot steps in the default fake. Unverified/doc-only or arbitrary
unknown step IDs live exclusively in the `unknown-steps` fake mode used to test
the unknown-step fallback.
"""

from __future__ import annotations

import base64
import copy
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import threading
import time
from typing import Any
from urllib.parse import urlparse

SENTINEL_ECE_PASSWORD = "S3ntinel-ECE-Admin-Pass-8841!"
SENTINEL_ELASTIC_PASSWORD = "S3ntinel-Elastic-User-Pass-9920!"
SENTINEL_API_KEY = "S3ntinel-ApiKey-Token-7733!"

ZONE_ALLOCATORS = {
    "zone-1": "10.0.1.4",
    "zone-2": "10.0.1.2",
    "zone-3": "10.0.1.3",
}

# Exact ordered step sequences observed in real ECE 4.2.2 upgrade runs
# (`generated/ece/runs/20261221-163135` and `20261221-163723`), excluding
# doc-only guesses and excluding snapshot steps.
OBSERVED_ES_PRE_ROLL_STEPS: tuple[str, ...] = (
    "log-initial-plan-data",
    "calculate-incremental-elasticsearch-change",
    "resolve-instances-acls",
    "validate-plan-safety",
    "validate-elasticsearch-plugin-versions",
    "ensure-app-auth-tokens",
    "add-shield-user",
    "validate-plan-prerequisites",
    "check-upgrade-rules",
    "apply-monitoring-config",
    "check-enterprise-license",
)
OBSERVED_ES_POST_ROLL_STEPS: tuple[str, ...] = (
    "resize-instances",
    "set-maintenance",
    "apply-plan-settings",
    "post-plan-cleanup",
    "clean-up",
    "plan-completed",
)

OBSERVED_KB_PRE_WAIT_STEPS: tuple[str, ...] = (
    "log-initial-plan-data",
    "ensure-service-tokens",
    "calculate-incremental-kibana-change",
)
OBSERVED_KB_PRE_ROLL_STEPS: tuple[str, ...] = (
    "wait-until-elasticsearch-is-accessible",
    "resolve-instances-acls",
    "ensure-app-auth-tokens",
    "validate-plan-prerequisites",
    "create-es-users",
    "add-shield-user",
    "checking-for-read-only-indices",
)
OBSERVED_KB_POST_ROLL_STEPS: tuple[str, ...] = (
    "wait-until-elasticsearch-is-accessible",
    "remove-unused-service-tokens",
    "set-maintenance",
    "clean-up",
    "plan-completed",
)

OBSERVED_FAIL_PRE_ROLL_STEPS: tuple[str, ...] = (
    "log-initial-plan-data",
    "calculate-incremental-elasticsearch-change",
    "resolve-instances-acls",
    "validate-plan-safety",
    "validate-elasticsearch-plugin-versions",
    "ensure-app-auth-tokens",
    "add-shield-user",
    "validate-plan-prerequisites",
)

# Used ONLY in `mode="unknown-steps"` / `FLOW_ECE_FAKE=unknown-steps` to test
# the collector's fallback rendering of unlisted or doc-only step IDs.
UNKNOWN_MODE_EXTRA_STEPS: tuple[tuple[str, str, str], ...] = (
    ("snapshot-before-change", "success", "completed"),
    ("kibana-upgrade", "success", "completed"),
    ("custom-allocator-quiesce", "success", "completed"),
    ("future_vendor_hook.v2", "in_progress", "in_progress"),
)


def _step(
    step_id: str,
    status: str = "success",
    stage: str = "completed",
    *,
    started: str = "2026-12-21T21:30:00.000Z",
    completed: str = "2026-12-21T21:30:02.000Z",
    duration_ms: int = 2000,
    message: str | None = None,
    details: dict[str, Any] | None = None,
    failed: bool | None = None,
) -> dict[str, Any]:
    msg = message or f"Step [{step_id}] {stage}"
    entry: dict[str, Any] = {
        "step_id": step_id,
        "started": started,
        "completed": completed,
        "duration_in_millis": duration_ms,
        "status": status,
        "stage": stage,
        "info_log": [
            {
                "timestamp": completed if stage == "completed" else started,
                "delta_in_millis": duration_ms,
                "stage": stage,
                "message": msg,
                "details": details or {},
            }
        ],
    }
    if failed is not None:
        entry["failed"] = failed
    return entry


def _plan_block(resource: str, version: str, zone_count: int, extra_es: dict[str, Any] | None = None) -> dict[str, Any]:
    if resource == "kibana":
        return {
            "zone_count": 2 if zone_count >= 3 else 1,
            "kibana": {"version": version},
            "cluster_topology": [
                {
                    "instance_configuration_id": "kibana",
                    "zone_count": 2 if zone_count >= 3 else 1,
                    "size": {"resource": "memory", "value": 1024},
                }
            ],
        }
    es_cfg: dict[str, Any] = {"version": version, **(extra_es or {})}
    return {
        "deployment_template": {"id": "default"},
        "elasticsearch": es_cfg,
        "cluster_topology": [
            {
                "id": "hot_content",
                "instance_configuration_id": "data.default",
                "zone_count": zone_count,
                "node_roles": ["master", "data_hot", "data_content", "ingest"],
                "size": {"resource": "memory", "value": 1024},
            },
            {
                "id": "warm",
                "instance_configuration_id": "data.highstorage",
                "zone_count": 1,
                "node_roles": ["data_warm", "remote_cluster_client"],
                "size": {"resource": "memory", "value": 0},
            },
        ],
    }


def _platform_deployment(dep_id: str, name: str, version: str = "8.19.5") -> dict[str, Any]:
    return {
        "id": dep_id,
        "name": name,
        "healthy": True,
        "metadata": {
            "system_owned": True,
            "hidden": False,
            "created_at": "2026-12-01T00:00:00.000Z",
            "last_modified": "2026-12-21T23:59:59.000Z",
        },
        "resources": {
            "elasticsearch": [
                {
                    "ref_id": "main-elasticsearch",
                    "id": f"es-{dep_id[:8]}",
                    "region": "ece-region",
                    "info": {
                        "status": "started",
                        "healthy": True,
                        "plan_info": {
                            "healthy": True,
                            "current": {
                                "plan_attempt_id": f"plat-{dep_id[:8]}",
                                "healthy": True,
                                "attempt_start_time": "2026-12-01T00:00:00.000Z",
                                "attempt_end_time": "2026-12-01T00:05:00.000Z",
                                "plan": _plan_block("elasticsearch", version, 1),
                                "plan_attempt_log": [_step("plan-completed")],
                            },
                            "history": [],
                        },
                        "topology": {"healthy": True, "instances": []},
                    },
                }
            ]
        },
    }


class FakeEce:
    """Mutable ECE state with observed ECE 4.2.2 step sequences and platform noise."""

    def __init__(
        self,
        *,
        deployment_id: str = "6c405b311b964ecbab6db9c46d6a7bba",
        deployment_name: str = "eck-flow-demo",
        version: str = "8.19.5",
        zone_count: int = 3,
        created_at: str = "2026-12-21T21:00:00.000Z",
        inject_secret_fields: bool = True,
        mode: str = "default",
    ) -> None:
        self.deployment_id = deployment_id
        self.deployment_name = deployment_name
        self.version = version
        self.kb_version = version
        self.zone_count = max(1, min(3, zone_count))
        self.created_at = created_at
        self.last_modified = created_at
        self.status = "started"
        self.inject_secret_fields = inject_secret_fields
        self.mode = mode

        self._attempt_seq = 1
        init_att = self._make_completed_attempt(
            "elasticsearch", version, self.zone_count, "2026-12-21T21:00:00.000Z", "2026-12-21T21:02:10.000Z"
        )
        kb_init = self._make_completed_attempt(
            "kibana", version, self.zone_count, "2026-12-21T21:01:30.000Z", "2026-12-21T21:02:30.000Z"
        )

        self.es_current: dict[str, Any] = init_att
        self.es_pending: dict[str, Any] | None = None
        self.es_history: list[dict[str, Any]] = [copy.deepcopy(init_att)]

        self.kb_current: dict[str, Any] = kb_init
        self.kb_pending: dict[str, Any] | None = None
        self.kb_history: list[dict[str, Any]] = [copy.deepcopy(kb_init)]

        self.es_instance_versions: dict[int, str] = {i: version for i in range(self.zone_count)}
        self.es_instance_healthy: dict[int, bool] = {i: True for i in range(self.zone_count)}
        self.es_instance_running: dict[int, bool] = {i: True for i in range(self.zone_count)}
        self.es_instance_maint: dict[int, bool] = {i: False for i in range(self.zone_count)}

        kb_count = 2 if self.zone_count >= 3 else 1
        self.kb_instance_versions: dict[int, str] = {i: version for i in range(kb_count)}
        self.kb_instance_healthy: dict[int, bool] = {i: True for i in range(kb_count)}

        self.extra_deployments: list[dict[str, Any]] = []

    @classmethod
    def from_samples(cls, samples_dir: Path, *, zone_count: int | None = None) -> "FakeEce":
        """Build a credential-free `FakeEce` grounded in `docs/ece/samples/{create,upgrade}.json`."""
        create_doc = json.loads((samples_dir / "create.json").read_text(encoding="utf-8"))
        upgrade_doc = json.loads((samples_dir / "upgrade.json").read_text(encoding="utf-8"))
        dep_name = str(create_doc.get("name") or "eck-flow-demo")
        es_create = ((create_doc.get("resources") or {}).get("elasticsearch") or [{}])[0]
        create_plan = es_create.get("plan") or {}
        start_ver = str((create_plan.get("elasticsearch") or {}).get("version") or "8.19.5")
        topo = create_plan.get("cluster_topology") or [{}]
        sample_zc = int((topo[0] or {}).get("zone_count") or 1)
        zc = zone_count if zone_count is not None else sample_zc

        fake = cls(
            deployment_name=dep_name,
            version=start_ver,
            zone_count=zc,
            inject_secret_fields=False,
        )
        es_upg = ((upgrade_doc.get("resources") or {}).get("elasticsearch") or [{}])[0]
        upg_plan = copy.deepcopy(es_upg.get("plan") or {})
        upg_ver = str((upg_plan.get("elasticsearch") or {}).get("version") or "8.19.23")
        for elem in upg_plan.get("cluster_topology") or []:
            if isinstance(elem, dict) and isinstance((elem.get("size") or {}).get("value"), (int, float)):
                if elem["size"]["value"] > 0:
                    elem["zone_count"] = fake.zone_count
        fake.begin_upgrade(upg_ver, stage="rolling", upgraded_zones=min(1, fake.zone_count - 1))
        if fake.es_pending is not None and upg_plan:
            fake.es_pending["plan"] = upg_plan
        return fake

    def _next_attempt_id(self) -> str:
        idx = self._attempt_seq
        self._attempt_seq += 1
        return f"att-{idx:04d}-efb9-4e9b-ac55-c29458cb3aab"

    def _make_completed_attempt(
        self, resource: str, version: str, zone_count: int, started: str, ended: str
    ) -> dict[str, Any]:
        att_id = self._next_attempt_id()
        if resource == "kibana":
            step_ids = (
                *OBSERVED_KB_PRE_WAIT_STEPS,
                "wait-elasticsearch-version",
                *OBSERVED_KB_PRE_ROLL_STEPS,
                "rolling-upgrade",
                *OBSERVED_KB_POST_ROLL_STEPS,
            )
            steps = [_step(sid, started=started, completed=ended, duration_ms=400) for sid in step_ids]
        else:
            step_ids = (
                *OBSERVED_ES_PRE_ROLL_STEPS,
                "rolling-upgrade",
                *OBSERVED_ES_POST_ROLL_STEPS,
            )
            steps = [_step(sid, started=started, completed=ended, duration_ms=600) for sid in step_ids]
        return {
            "plan_attempt_id": att_id,
            "healthy": True,
            "attempt_start_time": started,
            "attempt_end_time": ended,
            "plan": _plan_block(resource, version, zone_count),
            "plan_attempt_log": steps,
        }

    # ── scenario transitions ───────────────────────────────────────────────

    def begin_upgrade(
        self,
        target_version: str,
        *,
        stage: str = "rolling",
        upgraded_zones: int = 1,
        started: str = "2026-12-21T21:15:00.000Z",
        extra_steps: list[dict[str, Any]] | None = None,
    ) -> None:
        """Put an upgrade plan into flight (`submit` | `plan-steps` | `rolling` | `verify`)."""
        self.last_modified = started
        es_att_id = self._next_attempt_id()
        kb_att_id = self._next_attempt_id()

        if stage == "submit":
            es_log = [
                _step("log-initial-plan-data", "in_progress", "starting", started=started, completed=started, duration_ms=0),
            ]
            kb_log = [
                _step("log-initial-plan-data", "in_progress", "starting", started=started, completed=started, duration_ms=0),
            ]
        elif stage == "plan-steps":
            done_ids = OBSERVED_ES_PRE_ROLL_STEPS[:-1]
            cur_id = OBSERVED_ES_PRE_ROLL_STEPS[-1]
            es_log = [
                *[_step(sid, started=started, completed=started, duration_ms=60) for sid in done_ids],
                _step(cur_id, "in_progress", "in_progress", started=started, completed=started, duration_ms=0),
            ]
            kb_log = [
                *[_step(sid, started=started, completed=started, duration_ms=30) for sid in OBSERVED_KB_PRE_WAIT_STEPS],
                _step(
                    "wait-elasticsearch-version",
                    "pending",
                    "in_progress",
                    started=started,
                    completed=started,
                    duration_ms=0,
                    message=f"Waiting for Elasticsearch to reach {target_version}",
                ),
            ]
        elif stage == "rolling":
            for z_idx in range(self.zone_count):
                if z_idx < upgraded_zones:
                    self.es_instance_versions[z_idx] = target_version
                    self.es_instance_maint[z_idx] = False
                elif z_idx == upgraded_zones:
                    self.es_instance_versions[z_idx] = self.version
                    self.es_instance_maint[z_idx] = True
                else:
                    self.es_instance_versions[z_idx] = self.version
                    self.es_instance_maint[z_idx] = False
            es_log = [
                *[_step(sid, started=started, completed=started, duration_ms=55) for sid in OBSERVED_ES_PRE_ROLL_STEPS],
                _step(
                    "rolling-upgrade",
                    "pending",
                    "in_progress",
                    started="2026-12-21T21:15:10.000Z",
                    completed="2026-12-21T21:15:10.000Z",
                    duration_ms=0,
                    message=f"Rotating zone-{min(self.zone_count, upgraded_zones + 1)} to {target_version}",
                ),
            ]
            kb_log = [
                *[_step(sid, started=started, completed=started, duration_ms=30) for sid in OBSERVED_KB_PRE_WAIT_STEPS],
                _step(
                    "wait-elasticsearch-version",
                    "pending",
                    "in_progress",
                    started=started,
                    completed=started,
                    duration_ms=0,
                    message=f"Waiting for Elasticsearch {target_version}",
                ),
            ]
        else:  # verify (ES post-roll cleanup + Kibana rolling/verify)
            for z_idx in range(self.zone_count):
                self.es_instance_versions[z_idx] = target_version
                self.es_instance_maint[z_idx] = False
            es_log = [
                *[_step(sid, started=started, completed=started, duration_ms=55) for sid in OBSERVED_ES_PRE_ROLL_STEPS],
                _step("rolling-upgrade", started="2026-12-21T21:15:10.000Z", completed="2026-12-21T21:17:00.000Z", duration_ms=110000),
                _step("resize-instances", started="2026-12-21T21:17:00.000Z", completed="2026-12-21T21:17:01.000Z", duration_ms=900),
                _step("set-maintenance", "in_progress", "in_progress", started="2026-12-21T21:17:01.000Z", completed="2026-12-21T21:17:01.000Z", duration_ms=0),
            ]
            kb_log = [
                *[_step(sid, started=started, completed=started, duration_ms=30) for sid in OBSERVED_KB_PRE_WAIT_STEPS],
                _step("wait-elasticsearch-version", started=started, completed="2026-12-21T21:17:00.000Z", duration_ms=120000),
                *[_step(sid, started="2026-12-21T21:17:00.000Z", completed="2026-12-21T21:17:01.000Z", duration_ms=80) for sid in OBSERVED_KB_PRE_ROLL_STEPS],
                _step(
                    "rolling-upgrade",
                    "pending",
                    "in_progress",
                    started="2026-12-21T21:17:01.000Z",
                    completed="2026-12-21T21:17:01.000Z",
                    duration_ms=0,
                    message=f"Rolling Kibana to {target_version}",
                ),
            ]

        if self.mode == "unknown-steps":
            for u_sid, u_status, u_stage in UNKNOWN_MODE_EXTRA_STEPS:
                es_log.append(
                    _step(
                        u_sid,
                        u_status,
                        u_stage,
                        started="2026-12-21T21:16:00.000Z",
                        completed="2026-12-21T21:16:04.000Z",
                        duration_ms=4000 if u_status == "success" else 0,
                    )
                )
        if extra_steps:
            es_log.extend(copy.deepcopy(extra_steps))

        self.es_pending = {
            "plan_attempt_id": es_att_id,
            "healthy": True,
            "attempt_start_time": started,
            "plan": _plan_block("elasticsearch", target_version, self.zone_count),
            "plan_attempt_log": es_log,
        }
        self.kb_pending = {
            "plan_attempt_id": kb_att_id,
            "healthy": True,
            "attempt_start_time": started,
            "plan": _plan_block("kibana", target_version, self.zone_count),
            "plan_attempt_log": kb_log,
        }

    def finish_upgrade(self, ended: str = "2026-12-21T21:18:15.000Z") -> None:
        """Complete the pending upgrade cleanly."""
        target = (
            (((self.es_pending or {}).get("plan") or {}).get("elasticsearch") or {}).get("version")
            or self.version
        )
        started = str((self.es_pending or {}).get("attempt_start_time") or "2026-12-21T21:15:00.000Z")
        self.version = target
        self.kb_version = target
        self.last_modified = ended
        for z_idx in range(self.zone_count):
            self.es_instance_versions[z_idx] = target
            self.es_instance_maint[z_idx] = False
            self.es_instance_healthy[z_idx] = True
            self.es_instance_running[z_idx] = True
        for k_idx in self.kb_instance_versions:
            self.kb_instance_versions[k_idx] = target
            self.kb_instance_healthy[k_idx] = True

        done_es = self._make_completed_attempt("elasticsearch", target, self.zone_count, started, ended)
        done_kb = self._make_completed_attempt("kibana", target, self.zone_count, started, ended)
        self.es_current = done_es
        self.es_pending = None
        self.es_history.append(copy.deepcopy(done_es))
        self.kb_current = done_kb
        self.kb_pending = None
        self.kb_history.append(copy.deepcopy(done_kb))

    def fail_upgrade(
        self,
        target_version: str,
        *,
        failed_step: str = "rolling-upgrade",
        error_message: str = "Plan change failed: Some instances were not running",
        rolled_back: bool = True,
        started: str = "2026-12-21T22:19:50.000Z",
        ended: str = "2026-12-21T22:22:53.000Z",
    ) -> None:
        """Simulate a failed plan attempt matching `generated/ece/fail_activity.json`."""
        self.last_modified = ended
        for z_idx in range(self.zone_count):
            self.es_instance_versions[z_idx] = self.version
            self.es_instance_maint[z_idx] = False
            self.es_instance_healthy[z_idx] = True
            self.es_instance_running[z_idx] = True

        att_id = self._next_attempt_id()
        steps: list[dict[str, Any]] = [
            _step(sid, started=started, completed=started, duration_ms=45)
            for sid in OBSERVED_FAIL_PRE_ROLL_STEPS
        ]
        if rolled_back:
            steps.extend(
                [
                    _step(
                        failed_step,
                        "pending",
                        "in_progress",
                        started=started,
                        completed=ended,
                        duration_ms=183000,
                        message="Finished rollback for instances [instance-0000000000]",
                    ),
                    _step("rollback-clean-up", "success", "completed", started=ended, completed=ended, duration_ms=420),
                    _step(
                        "plan-completed",
                        "error",
                        "completed",
                        started=ended,
                        completed=ended,
                        duration_ms=0,
                        message=error_message,
                        details={
                            "instance-0000000000": (
                                "Instance [instance-0000000000] failed to start after [4] attempts: "
                                "unknown setting [this.setting.does.not.exist]"
                            )
                        },
                        failed=True,
                    ),
                ]
            )
            failed_att = {
                "plan_attempt_id": att_id,
                "healthy": False,
                "attempt_start_time": started,
                "attempt_end_time": ended,
                "error": {
                    "timestamp": ended,
                    "message": error_message,
                    "failure_type": "ClusterFailure:InstancesAreNotRunning",
                },
                "plan": _plan_block(
                    "elasticsearch",
                    target_version,
                    self.zone_count,
                    extra_es={"user_settings_yaml": 'this.setting.does.not.exist: "true"'},
                ),
                "plan_attempt_log": steps,
            }
            self.es_pending = None
            self.es_current = failed_att
            self.es_history.append(copy.deepcopy(failed_att))
            self.kb_pending = None
        else:
            steps.append(
                _step(
                    failed_step,
                    "error",
                    "completed",
                    started=started,
                    completed=ended,
                    duration_ms=42000,
                    message=error_message,
                    failed=True,
                )
            )
            self.es_pending = {
                "plan_attempt_id": att_id,
                "healthy": False,
                "attempt_start_time": started,
                "error": error_message,
                "plan": _plan_block("elasticsearch", target_version, self.zone_count),
                "plan_attempt_log": steps,
            }

    # ── JSON views ─────────────────────────────────────────────────────────

    def _build_es_instances_raw(self) -> list[dict[str, Any]]:
        if self.status in ("stopped", "stopping"):
            return []
        zones = ["zone-1", "zone-2", "zone-3"][: self.zone_count]
        out = []
        for idx, zname in enumerate(zones):
            out.append(
                {
                    "instance_name": f"instance-{idx:010d}",
                    "instance_configuration": {"id": "data.default", "name": "data.default", "resource": "memory"},
                    "service_version": self.es_instance_versions.get(idx, self.version),
                    "instance_set_id": "hot_content",
                    "healthy": self.es_instance_healthy.get(idx, True),
                    "container_started": True,
                    "service_running": self.es_instance_running.get(idx, True),
                    "maintenance_mode": self.es_instance_maint.get(idx, False),
                    "logical_zone": f"zone-{idx}",
                    "zone": zname,
                    "allocator_id": ZONE_ALLOCATORS[zname],
                    "memory": {"instance_capacity": 1024, "memory_pressure": 28},
                    "service_roles": ["data", "master", "ingest"],
                    "node_roles": ["master", "data_hot", "data_content", "ingest"],
                }
            )
        return out

    def _build_kb_instances_raw(self) -> list[dict[str, Any]]:
        if self.status in ("stopped", "stopping"):
            return []
        zones = ["zone-1", "zone-2", "zone-3"][: self.zone_count]
        kb_count = 2 if self.zone_count >= 3 else 1
        out = []
        for idx in range(kb_count):
            zname = zones[idx % len(zones)]
            out.append(
                {
                    "instance_name": f"instance-{idx:010d}",
                    "instance_configuration": {"id": "kibana", "name": "kibana", "resource": "memory"},
                    "service_version": self.kb_instance_versions.get(idx, self.kb_version),
                    "healthy": self.kb_instance_healthy.get(idx, True),
                    "container_started": True,
                    "service_running": True,
                    "maintenance_mode": False,
                    "logical_zone": f"zone-{idx}",
                    "zone": zname,
                    "allocator_id": ZONE_ALLOCATORS[zname],
                    "memory": {"instance_capacity": 1024},
                }
            )
        return out

    def deployment_json(self) -> dict[str, Any]:
        es_instances = self._build_es_instances_raw()
        kb_instances = self._build_kb_instances_raw()
        es_pi_healthy = bool(self.es_current.get("healthy", True)) and (
            self.es_pending is None or bool(self.es_pending.get("healthy", True))
        )
        es_pi: dict[str, Any] = {
            "healthy": es_pi_healthy,
            "current": copy.deepcopy(self.es_current),
            "history": copy.deepcopy(self.es_history),
        }
        if self.es_pending is not None:
            es_pi["pending"] = copy.deepcopy(self.es_pending)

        kb_pi: dict[str, Any] = {
            "healthy": True,
            "current": copy.deepcopy(self.kb_current),
            "history": copy.deepcopy(self.kb_history),
        }
        if self.kb_pending is not None:
            kb_pi["pending"] = copy.deepcopy(self.kb_pending)

        masters = []
        if es_instances:
            masters = [
                {
                    "master_node_id": "eFCa9JD3SM2kJe2FptUHsA",
                    "master_instance_name": es_instances[-1]["instance_name"],
                    "instances": [i["instance_name"] for i in es_instances],
                }
            ]

        doc: dict[str, Any] = {
            "id": self.deployment_id,
            "name": self.deployment_name,
            "healthy": es_pi_healthy and all(i["healthy"] for i in es_instances),
            "metadata": {
                "owner_id": "admin",
                "system_owned": False,
                "hidden": False,
                "created_at": self.created_at,
                "last_modified": self.last_modified,
                "last_resource_plan_modified": self.last_modified,
            },
            "resources": {
                "elasticsearch": [
                    {
                        "ref_id": "main-elasticsearch",
                        "id": "99b60f4c92434ac28a800da8daf90326",
                        "region": "ece-region",
                        "info": {
                            "cluster_id": "99b60f4c92434ac28a800da8daf90326",
                            "cluster_name": self.deployment_name,
                            "deployment_id": self.deployment_id,
                            "healthy": es_pi_healthy,
                            "status": self.status,
                            "plan_info": es_pi,
                            "elasticsearch": {
                                "healthy": bool(es_instances),
                                "shards_status": {"status": "green"},
                                "master_info": {
                                    "healthy": bool(masters),
                                    "masters": masters,
                                    "instances_with_no_master": [],
                                },
                            },
                            "metadata": {
                                "endpoint": "99b60f4c92434ac28a800da8daf90326.ece.example.invalid",
                                "service_url": "https://99b60f4c92434ac28a800da8daf90326.ece.example.invalid:9243",
                            },
                            "topology": {
                                "healthy": all(i["healthy"] for i in es_instances),
                                "instances": es_instances,
                            },
                            "snapshots": {"healthy": True, "count": 0, "recent_success": False},
                        },
                    }
                ],
                "kibana": [
                    {
                        "ref_id": "main-kibana",
                        "id": "d6412dd1930f4137bc77151c80bbafa0",
                        "elasticsearch_cluster_ref_id": "main-elasticsearch",
                        "region": "ece-region",
                        "info": {
                            "cluster_id": "d6412dd1930f4137bc77151c80bbafa0",
                            "cluster_name": self.deployment_name,
                            "deployment_id": self.deployment_id,
                            "healthy": True,
                            "status": self.status,
                            "plan_info": kb_pi,
                            "metadata": {
                                "endpoint": "d6412dd1930f4137bc77151c80bbafa0.ece.example.invalid",
                                "service_url": "https://d6412dd1930f4137bc77151c80bbafa0.ece.example.invalid:9243",
                            },
                            "topology": {
                                "healthy": True,
                                "instances": kb_instances,
                            },
                        },
                    }
                ],
            },
        }
        if self.inject_secret_fields:
            doc["credentials"] = {
                "username": "elastic",
                "password": SENTINEL_ELASTIC_PASSWORD,
                "api_key": SENTINEL_API_KEY,
            }
            doc["resources"]["elasticsearch"][0]["info"]["metadata"][
                "service_url"
            ] = f"https://elastic:{SENTINEL_ELASTIC_PASSWORD}@99b60f4c92434ac28a800da8daf90326.ece.example.invalid:9243"
        return doc

    def _summary_of(self, full_dep: dict[str, Any]) -> dict[str, Any]:
        """Match ECE 4.x `GET /api/v1/deployments` list shape (`resources` is a list)."""
        res_block = full_dep.get("resources")
        res_list: list[dict[str, Any]] = []
        if isinstance(res_block, dict):
            for kind, items in res_block.items():
                if isinstance(items, list):
                    for item in items:
                        if isinstance(item, dict):
                            res_list.append(
                                {
                                    "ref_id": item.get("ref_id") or f"main-{kind}",
                                    "id": item.get("id") or "",
                                    "kind": kind,
                                    "region": item.get("region") or "ece-region",
                                }
                            )
        elif isinstance(res_block, list):
            res_list = res_block
        return {
            "id": full_dep.get("id"),
            "name": full_dep.get("name"),
            "metadata": copy.deepcopy(full_dep.get("metadata") or {}),
            "resources": res_list,
        }

    def deployments_list_json(self) -> dict[str, Any]:
        full_items = [
            _platform_deployment("51a9a0a381474cdb8975693111dfe065", "logging-and-metrics"),
            _platform_deployment("7bd69b40a5174fb8a430afb0ba2b27c0", "security-cluster"),
            self.deployment_json(),
            _platform_deployment("7d6f2007869d47058cfe892a59eb5596", "admin-console-elasticsearch"),
            *copy.deepcopy(self.extra_deployments),
        ]
        return {"deployments": [self._summary_of(d) for d in full_items]}

    def get_json(self, path: str) -> Any:
        clean = urlparse(path).path.rstrip("/")
        if clean == "/api/v1/deployments":
            return self.deployments_list_json()
        prefix = "/api/v1/deployments/"
        if clean.startswith(prefix):
            dep_id = clean[len(prefix) :].split("/", 1)[0]
            if dep_id == self.deployment_id:
                return self.deployment_json()
            for extra in self.extra_deployments:
                if extra.get("id") == dep_id:
                    return copy.deepcopy(extra)
            for plat in (
                _platform_deployment("51a9a0a381474cdb8975693111dfe065", "logging-and-metrics"),
                _platform_deployment("7bd69b40a5174fb8a430afb0ba2b27c0", "security-cluster"),
                _platform_deployment("7d6f2007869d47058cfe892a59eb5596", "admin-console-elasticsearch"),
            ):
                if plat.get("id") == dep_id:
                    return plat
            from ece_collect import EceCollectError

            raise EceCollectError("ece: GET /api/v1/deployments/{id}: HTTP 404")
        from ece_collect import EceCollectError

        raise EceCollectError(f"ece: GET {clean}: HTTP 404")


def write_ece_traffic(
    state_dir: Path,
    *,
    mode: str = "peak",
    reads_ok: int = 240,
    reads_err: int = 0,
    writes_ok: int = 960,
    writes_err: int = 0,
    failed_windows: list[float] | None = None,
) -> None:
    state_dir.mkdir(parents=True, exist_ok=True)
    (state_dir / "traffic.mode").write_text(f"{mode}\n", encoding="utf-8")
    stats = {
        "reads_ok": reads_ok,
        "reads_err": reads_err,
        "writes_ok": writes_ok,
        "writes_err": writes_err,
        "failed_windows": failed_windows or [],
    }
    (state_dir / "traffic.stats").write_text(json.dumps(stats), encoding="utf-8")


class DemoFakeEce:
    """Offline demo source selected by `FLOW_ECE_FAKE=<preset|path>`.

    Presets:
    - `patch` (or `1` / `demo`): 3-zone upgrade `8.19.5` -> `8.19.23`
    - `minor`: 2-zone upgrade `9.4.9` -> `9.5.8`
    - `major`: 3-zone upgrade `8.19.23` -> `9.4.9`
    - `rollback`: 3-zone `8.19.23` -> `9.4.9` failing and rolling back to `8.19.23`
    - `unknown-steps`: 2-zone upgrade injecting unlisted/doc-only step IDs to test fallback rendering
    - `<file.json>`: static ECE deployment payload loaded from disk
    """

    def __init__(self, spec: str, clock: Any = time.monotonic) -> None:
        self.spec = spec.strip()
        self._clock = clock
        self._started = self._clock()
        self._file_path: Path | None = None
        candidate = Path(self.spec)
        if self.spec.endswith(".json") or candidate.is_file():
            self._file_path = candidate

    def _build_preset(self) -> FakeEce:
        elapsed = max(0.0, float(self._clock() - self._started))
        preset = self.spec.lower()
        if preset == "unknown-steps":
            fake_unk = FakeEce(version="8.19.5", zone_count=2, inject_secret_fields=False, mode="unknown-steps")
            fake_unk.begin_upgrade("8.19.23", stage="rolling", upgraded_zones=1)
            return fake_unk
        if preset == "minor":
            start_ver, target_ver, zones = "9.4.9", "9.5.8", 2
        elif preset in ("major", "rollback"):
            start_ver, target_ver, zones = "8.19.23", "9.4.9", 3
        else:
            start_ver, target_ver, zones = "8.19.5", "8.19.23", 3

        fake = FakeEce(version=start_ver, zone_count=zones, inject_secret_fields=False)
        slot = elapsed % 36.0
        if slot < 4.0:
            return fake
        if slot < 9.0:
            fake.begin_upgrade(target_ver, stage="submit")
        elif slot < 15.0:
            fake.begin_upgrade(target_ver, stage="plan-steps")
        elif slot < 24.0:
            step_zone = min(zones - 1, int((slot - 15.0) / max(1.0, 9.0 / zones)))
            fake.begin_upgrade(target_ver, stage="rolling", upgraded_zones=step_zone)
        elif preset == "rollback":
            fake.fail_upgrade(target_ver, rolled_back=True)
        elif slot < 29.0:
            fake.begin_upgrade(target_ver, stage="verify")
        else:
            fake.begin_upgrade(target_ver, stage="verify")
            fake.finish_upgrade()
        return fake

    def get_json(self, path: str) -> Any:
        if self._file_path is not None:
            doc = json.loads(self._file_path.read_text(encoding="utf-8"))
            clean = urlparse(path).path.rstrip("/")
            if clean == "/api/v1/deployments":
                return doc if "deployments" in doc else {"deployments": [doc]}
            return doc
        return self._build_preset().get_json(path)


class FakeEceServer:
    """Local HTTP stand-in for the ECE REST API (`GET` only, Basic auth checked)."""

    def __init__(
        self,
        ece: FakeEce | None = None,
        *,
        user: str = "admin",
        password: str = SENTINEL_ECE_PASSWORD,
    ) -> None:
        self.ece = ece or FakeEce()
        self.user = user
        self.password = password
        self.fail_status: int | None = None
        self.fail_body: Any = None
        self.raw_body_override: bytes | None = None
        self.requests: list[tuple[str, str]] = []
        self._lock = threading.Lock()

        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: object) -> None:
                return

            def _reply(self, code: int, body: bytes, ctype: str = "application/json") -> None:
                self.send_response(code)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:  # noqa: N802
                with outer._lock:
                    outer.requests.append(("GET", self.path))
                expected_token = base64.b64encode(
                    f"{outer.user}:{outer.password}".encode("utf-8")
                ).decode("ascii")
                auth_hdr = self.headers.get("Authorization") or ""
                if auth_hdr != f"Basic {expected_token}":
                    err = {
                        "errors": [
                            {
                                "code": "root.unauthenticated",
                                "message": f"Invalid credentials (header={auth_hdr}, pass={outer.password})",
                            }
                        ]
                    }
                    self._reply(HTTPStatus.UNAUTHORIZED, json.dumps(err).encode("utf-8"))
                    return

                if outer.fail_status is not None:
                    payload = outer.fail_body or {
                        "errors": [
                            {
                                "code": "service.unavailable",
                                "message": f"Allocator coordinator unavailable (auth={outer.user}:{outer.password})",
                            }
                        ]
                    }
                    raw = (
                        payload.encode("utf-8")
                        if isinstance(payload, str)
                        else json.dumps(payload).encode("utf-8")
                    )
                    self._reply(outer.fail_status, raw)
                    return

                if outer.raw_body_override is not None:
                    self._reply(HTTPStatus.OK, outer.raw_body_override)
                    return

                try:
                    data = outer.ece.get_json(self.path)
                except Exception as exc:  # noqa: BLE001
                    code = HTTPStatus.NOT_FOUND if "404" in str(exc) else HTTPStatus.INTERNAL_SERVER_ERROR
                    self._reply(code, json.dumps({"message": str(exc)}).encode("utf-8"))
                    return
                self._reply(HTTPStatus.OK, json.dumps(data).encode("utf-8"))

            def do_POST(self) -> None:  # noqa: N802
                with outer._lock:
                    outer.requests.append(("POST", self.path))
                self._reply(HTTPStatus.METHOD_NOT_ALLOWED, b'{"message":"read-only"}')

            do_PUT = do_POST  # noqa: N815
            do_DELETE = do_POST  # noqa: N815

        self._server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._server.daemon_threads = True
        self._thread = threading.Thread(
            target=self._server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True
        )
        self._thread.start()

    @property
    def url(self) -> str:
        host, port = self._server.server_address[:2]
        return f"http://{host}:{port}"

    def close(self) -> None:
        self._server.shutdown()
        self._server.server_close()
        self._thread.join(timeout=3.0)
