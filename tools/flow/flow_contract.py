"""Shape checks for the flow contract (docs/flow/CONTRACT.md).

Validates `FlowState`, `FlowEvent` and `Replay` documents with the standard
library only. Problems come back as two lists of strings: `errors` (the
document breaks the contract) and `warnings` (allowed, but worth a look, such
as a field the contract does not name).
"""

from __future__ import annotations

import json
from pathlib import Path
import re
from typing import Any, Callable

FLOW_NAMES = ("gitops", "helm", "kubectl", "ece")
ACTORS = (
    "engineer",
    "make",
    "git",
    "gitea",
    "argocd",
    "helm",
    "kubectl",
    "kubernetes",
    "eck-operator",
    "ece-api",
    "ece-allocator",
    "elasticsearch",
    "kibana",
    "minio",
    "ingress",
    "app",
)
ECE_ACTORS = (
    "engineer",
    "ece-api",
    "ece-allocator",
    "elasticsearch",
    "kibana",
)
ECE_PHASES = (
    "preflight",
    "submit-plan",
    "plan-steps",
    "per-zone-rolling",
    "verify",
    "done",
    "failed",
)
ECE_HOP_KINDS = ("patch", "minor", "major")
ECE_PLAN_STATUSES = ("idle", "running", "succeeded", "failed", "rolled-back")
ECE_STEP_STATUSES = ("pending", "running", "ok", "failed")
ECE_ATTEMPT_STATUSES = ("succeeded", "failed", "rolled-back")
ECE_RESOURCES = ("elasticsearch", "kibana")
ECE_TRAFFIC_MODES = ("peak", "offpeak", "stop")

# Friendly labels, default actor and default phase for known ECE plan step_ids.
# Unknown step_ids are never dropped: ece_step_meta() keeps the raw id and
# produces a readable fallback label with known=False.
ECE_STEP_TABLE: dict[str, tuple[str, str, str]] = {
    "plan-validator": ("Validate deployment plan", "ece-api", "submit-plan"),
    "log-initial-plan-data": ("Record initial plan metadata", "ece-api", "submit-plan"),
    "detect-plan-strategy": ("Select upgrade strategy", "ece-api", "submit-plan"),
    "calculate-incremental-elasticsearch-change": ("Compute Elasticsearch topology diff", "ece-api", "plan-steps"),
    "calculate-incremental-kibana-change": ("Compute Kibana topology diff", "ece-api", "plan-steps"),
    "resolve-instances-acls": ("Resolve allocator network ACLs", "ece-api", "plan-steps"),
    "validate-plan-safety": ("Check cluster upgrade safety", "ece-api", "plan-steps"),
    "validate-elasticsearch-plugin-versions": ("Verify plugin compatibility", "ece-api", "plan-steps"),
    "validate-plan-prerequisites": ("Verify plan prerequisites", "ece-api", "plan-steps"),
    "check-upgrade-rules": ("Check version upgrade rules", "ece-api", "plan-steps"),
    "check-enterprise-license": ("Verify platform license", "ece-api", "plan-steps"),
    "ensure-shield-system-key": ("Ensure security system key", "ece-api", "plan-steps"),
    "ensure-keystore-password": ("Verify Elasticsearch keystore", "ece-api", "plan-steps"),
    "ensure-app-auth-tokens": ("Refresh service auth tokens", "ece-api", "plan-steps"),
    "ensure-service-tokens": ("Ensure Kibana service tokens", "ece-api", "plan-steps"),
    "add-shield-user": ("Sync internal platform user", "ece-api", "plan-steps"),
    "create-es-users": ("Configure Kibana system users", "ece-api", "plan-steps"),
    "suspend-snapshotting": ("Pause scheduled snapshots", "elasticsearch", "plan-steps"),
    "wait-for-pending-snapshot": ("Wait for in-flight snapshot", "elasticsearch", "plan-steps"),
    "ensure-s3-resources": ("Verify snapshot storage", "ece-api", "plan-steps"),
    "get-snapshot-settings": ("Load snapshot repository settings", "ece-api", "plan-steps"),
    "checking-for-read-only-indices": ("Check for read-only indices", "kibana", "plan-steps"),
    "create-elasticsearch-instances": ("Provision Elasticsearch containers", "ece-allocator", "per-zone-rolling"),
    "create-kibana-instances": ("Provision Kibana containers", "ece-allocator", "per-zone-rolling"),
    "generate-node-certificates": ("Issue node TLS certificates", "ece-allocator", "per-zone-rolling"),
    "allocate-instances": ("Allocate instances across zones", "ece-allocator", "per-zone-rolling"),
    "override-instance-data": ("Apply instance configuration", "ece-allocator", "per-zone-rolling"),
    "update-initial-master-nodes": ("Configure master election quorum", "elasticsearch", "per-zone-rolling"),
    "seed-instances": ("Seed cluster discovery hosts", "elasticsearch", "per-zone-rolling"),
    "start-instances": ("Start container instances", "ece-allocator", "per-zone-rolling"),
    "wait-until-running": ("Wait for instances to start", "elasticsearch", "per-zone-rolling"),
    "rolling-upgrade": ("Roll instances zone by zone", "elasticsearch", "per-zone-rolling"),
    "resize-instances": ("Resize allocator containers", "ece-allocator", "per-zone-rolling"),
    "wait-until-masters-elected": ("Wait for master election", "elasticsearch", "verify"),
    "verify-non-split": ("Verify cluster quorum", "elasticsearch", "verify"),
    "wait-elasticsearch-version": ("Wait for Elasticsearch target version", "kibana", "verify"),
    "wait-until-elasticsearch-is-accessible": ("Verify Kibana to Elasticsearch link", "kibana", "verify"),
    "set-maintenance": ("Clear maintenance mode", "ece-allocator", "verify"),
    "apply-cluster-license": ("Apply cluster license", "elasticsearch", "verify"),
    "apply-monitoring-config": ("Configure cluster monitoring", "elasticsearch", "verify"),
    "apply-curation-settings": ("Configure index curation", "elasticsearch", "verify"),
    "apply-plan-settings": ("Apply cluster plan settings", "elasticsearch", "verify"),
    "configure-sso-role-mappings": ("Configure Kibana role mappings", "kibana", "verify"),
    "remove-unused-service-tokens": ("Remove retired service tokens", "kibana", "verify"),
    "post-plan-cleanup": ("Run post-upgrade cleanup", "ece-api", "verify"),
    "clean-up": ("Retire replaced instances", "ece-allocator", "verify"),
    "rollback-clean-up": ("Clean up failed candidate instances", "ece-allocator", "failed"),
    "stop-instances": ("Stop instances", "ece-allocator", "plan-steps"),
    "wait-until-stopped": ("Wait for instances to stop", "ece-allocator", "plan-steps"),
    "deallocate-instances": ("Deallocate allocator capacity", "ece-allocator", "plan-steps"),
    "wait-until-deallocated": ("Wait for capacity release", "ece-allocator", "plan-steps"),
    "delete-instances": ("Remove stopped containers", "ece-allocator", "plan-steps"),
    "plan-completed": ("Finalize plan attempt", "ece-api", "done"),
}


def fallback_ece_step_label(raw_step_id: str) -> str:
    """Safe human-readable fallback label for an unlisted ECE step_id."""
    words = [part for part in re.split(r"[-_./:\s]+", raw_step_id.strip()) if part]
    if not words:
        return f"Step ({raw_step_id})"
    human = " ".join(words)
    return human[0].upper() + human[1:]


def ece_step_meta(raw_step_id: str, resource: str = "elasticsearch") -> tuple[str, bool, str, str]:
    """Return (label, known, actor, phase) for any ECE step_id without dropping unknown ids."""
    entry = ECE_STEP_TABLE.get(raw_step_id)
    if entry is not None:
        label, step_actor, step_phase = entry
        if resource == "kibana" and raw_step_id in ("rolling-upgrade", "wait-until-running"):
            label = "Roll Kibana instances" if raw_step_id == "rolling-upgrade" else "Wait for Kibana instances to start"
            step_actor = "kibana"
        return label, True, step_actor, step_phase
    default_actor = "kibana" if resource == "kibana" else "ece-api"
    return fallback_ece_step_label(raw_step_id), False, default_actor, "plan-steps"
EVENT_TYPES = ("run.start", "step.start", "step.end", "note", "run.end")
EVENT_STATUSES = ("running", "ok", "failed", "skipped", "rolled-back")
RUN_STATUSES = ("running", "ok", "failed", "rolled-back")
STEP_STATUSES = ("pending", "running", "ok", "failed", "skipped", "rolled-back")
POD_PHASES = ("Pending", "Running", "Succeeded", "Failed", "Unknown")
POD_LIFECYCLES = (
    "running",
    "terminating",
    "pending",
    "pulling",
    "starting",
    "image-error",
    "crashloop",
    "failed",
)
HEALTHS = ("green", "yellow", "red", "unknown")
TRAFFIC_MODES = ("peak", "offpeak", "pause")
REPLAY_SOURCES = ("recorded", "synthetic", "illustrative")
REPLAY_OUTCOMES = ("ok", "failed", "rolled-back")
RUN_KINDS = ("bootstrap", "patch", "upgrade", "snapshot", "rollback", "scenario", "teardown")

ISO_UTC_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$")
STEP_ID_RE = re.compile(r"^[a-z0-9]+(-[a-z0-9]+)*$")


class Report:
    """Collects validation problems with the JSON path they were found at."""

    def __init__(self) -> None:
        self.errors: list[str] = []
        self.warnings: list[str] = []

    def error(self, path: str, message: str) -> None:
        self.errors.append(f"{path or '$'}: {message}")

    def warn(self, path: str, message: str) -> None:
        self.warnings.append(f"{path or '$'}: {message}")

    @property
    def ok(self) -> bool:
        return not self.errors


Check = Callable[[Any, str, Report], None]


def _type_name(value: Any) -> str:
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "boolean"
    if isinstance(value, (int, float)):
        return "number"
    if isinstance(value, str):
        return "string"
    if isinstance(value, list):
        return "array"
    if isinstance(value, dict):
        return "object"
    return type(value).__name__


def string(value: Any, path: str, rep: Report) -> None:
    if not isinstance(value, str):
        rep.error(path, f"expected string, got {_type_name(value)}")


def boolean(value: Any, path: str, rep: Report) -> None:
    if not isinstance(value, bool):
        rep.error(path, f"expected boolean, got {_type_name(value)}")


def number(value: Any, path: str, rep: Report) -> None:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        rep.error(path, f"expected number, got {_type_name(value)}")


def integer(value: Any, path: str, rep: Report) -> None:
    if isinstance(value, bool) or not isinstance(value, int):
        rep.error(path, f"expected integer, got {_type_name(value)}")


def anything(_value: Any, _path: str, _rep: Report) -> None:
    return


def iso_utc(value: Any, path: str, rep: Report) -> None:
    if not isinstance(value, str):
        rep.error(path, f"expected ISO-8601 UTC string, got {_type_name(value)}")
    elif not ISO_UTC_RE.match(value):
        rep.error(path, f"expected ISO-8601 UTC (2026-12-20T18:00:00Z), got {value!r}")


def const(expected: Any) -> Check:
    def check(value: Any, path: str, rep: Report) -> None:
        if value != expected or isinstance(value, bool) != isinstance(expected, bool):
            rep.error(path, f"expected {expected!r}, got {value!r}")

    return check


def enum(*allowed: str) -> Check:
    def check(value: Any, path: str, rep: Report) -> None:
        if not isinstance(value, str):
            rep.error(path, f"expected one of {', '.join(allowed)}; got {_type_name(value)}")
        elif value not in allowed:
            rep.error(path, f"expected one of {', '.join(allowed)}; got {value!r}")

    return check


def nullable(inner: Check) -> Check:
    def check(value: Any, path: str, rep: Report) -> None:
        if value is not None:
            inner(value, path, rep)

    return check


def array(item: Check) -> Check:
    def check(value: Any, path: str, rep: Report) -> None:
        if not isinstance(value, list):
            rep.error(path, f"expected array, got {_type_name(value)}")
            return
        for idx, entry in enumerate(value):
            item(entry, f"{path}[{idx}]", rep)

    return check


def record(item: Check) -> Check:
    def check(value: Any, path: str, rep: Report) -> None:
        if not isinstance(value, dict):
            rep.error(path, f"expected object, got {_type_name(value)}")
            return
        for key, entry in value.items():
            item(entry, f"{path}.{key}", rep)

    return check


def obj(required: dict[str, Check], optional: dict[str, Check] | None = None) -> Check:
    """An object with named fields. Fields the contract does not name are warnings."""
    optional = optional or {}

    def check(value: Any, path: str, rep: Report) -> None:
        if not isinstance(value, dict):
            rep.error(path, f"expected object, got {_type_name(value)}")
            return
        for key, inner in required.items():
            if key not in value:
                rep.error(path, f"missing required field {key!r}")
            else:
                inner(value[key], f"{path}.{key}", rep)
        for key, inner in optional.items():
            if key in value:
                inner(value[key], f"{path}.{key}", rep)
        for key in value:
            if key not in required and key not in optional:
                rep.warn(path, f"field {key!r} is not in the contract")

    return check


def flow_name(value: Any, path: str, rep: Report) -> None:
    """Flow names are data: any non-empty string passes, unknown ones are flagged."""
    if not isinstance(value, str) or not value:
        rep.error(path, f"expected a flow name, got {value!r}")
    elif value not in FLOW_NAMES:
        rep.warn(path, f"flow {value!r} is not one of {', '.join(FLOW_NAMES)}")


def flow_name_or_unknown(value: Any, path: str, rep: Report) -> None:
    if value != "unknown":
        flow_name(value, path, rep)


def step_id(value: Any, path: str, rep: Report) -> None:
    if not isinstance(value, str) or not value:
        rep.error(path, f"expected a step id, got {value!r}")
    elif not STEP_ID_RE.match(value):
        rep.warn(path, f"step id {value!r} is not kebab-case")


actor = enum(*ACTORS)

# ── FlowState ───────────────────────────────────────────────────────────────

_POD_REQUIRED: dict[str, Check] = {
    "name": string,
    "phase": enum(*POD_PHASES),
    "ready": boolean,
    "lifecycle": enum(*POD_LIFECYCLES),
    "image": string,
    "version": nullable(string),
    "restarts": integer,
    "k8sNode": nullable(string),
    "startedAt": nullable(string),
}
_POD_OPTIONAL: dict[str, Check] = {"reason": string}

pod_state = obj(_POD_REQUIRED, _POD_OPTIONAL)

es_node = obj(
    {
        **_POD_REQUIRED,
        "roles": array(string),
        "joined": boolean,
        "esVersion": nullable(string),
        "isElectedMaster": boolean,
    },
    {**_POD_OPTIONAL, "shards": integer},
)

node_set = obj(
    {
        "name": string,
        "roles": array(string),
        "desiredCount": integer,
        "statefulSet": string,
        "nodes": array(es_node),
    }
)

elasticsearch_state = obj(
    {
        "name": string,
        "namespace": string,
        "specVersion": string,
        "statusVersion": nullable(string),
        "phase": nullable(string),
        "health": enum(*HEALTHS),
        "availableNodes": integer,
        "conditions": array(
            obj(
                {"type": string, "status": string},
                {"message": string, "lastTransitionTime": string},
            )
        ),
        "upgradeInProgress": array(
            obj({"name": string}, {"status": string, "message": string, "predicate": string})
        ),
        "nodeSets": array(node_set),
    },
    {
        "cluster": obj(
            {
                "numberOfNodes": integer,
                "activeShards": integer,
                "relocatingShards": integer,
                "initializingShards": integer,
                "unassignedShards": integer,
                "activeShardsPercent": number,
            },
            {"shardAllocation": string},
        ),
        "docs": integer,
        # Added by the bridge (optional): lets the UI tell "spec changed, the
        # operator has not looked yet" from "the operator is working on it".
        "generation": integer,
        "observedGeneration": integer,
    },
)

kibana_state = obj(
    {
        "name": string,
        "namespace": string,
        "specVersion": string,
        "statusVersion": nullable(string),
        "health": enum(*HEALTHS),
        "pods": array(pod_state),
    }
)

operator_state = obj(
    {
        "namespace": string,
        "version": nullable(string),
        "ready": boolean,
        "pod": nullable(pod_state),
        "installedBy": nullable(enum("helm", "manifest")),
    }
)

ingress_state = obj(
    {
        "controllerReady": boolean,
        "className": nullable(string),
        "hosts": array(obj({"host": string, "service": string, "url": string})),
    }
)

app_state = obj(
    {
        "name": string,
        "namespace": string,
        "desiredReplicas": integer,
        "readyReplicas": integer,
        "trafficMode": nullable(enum(*TRAFFIC_MODES)),
    },
    {"stats": record(anything)},
)

snapshot_state = obj(
    {
        "repository": nullable(string),
        "count": integer,
        "latest": nullable(
            obj(
                {
                    "name": string,
                    "state": string,
                    "startTime": string,
                    "endTime": nullable(string),
                    "indices": integer,
                }
            )
        ),
    }
)

helm_state = obj(
    {
        "releases": array(
            obj(
                {
                    "name": string,
                    "namespace": string,
                    "chart": string,
                    "appVersion": string,
                    "revision": integer,
                    "status": string,
                    "updated": string,
                }
            )
        ),
        "history": array(
            obj(
                {
                    "release": string,
                    "revision": integer,
                    "status": string,
                    "chart": string,
                    "description": string,
                    "updated": string,
                }
            )
        ),
    }
)

argo_state = obj(
    {
        "app": string,
        "syncStatus": string,
        "healthStatus": string,
        "targetRevision": string,
        "revision": nullable(string),
        "operationPhase": nullable(string),
        "operationMessage": nullable(string),
        "resources": array(
            obj(
                {
                    "kind": string,
                    "name": string,
                    "status": string,
                    "health": nullable(string),
                    "syncWave": nullable(string),
                    "hookPhase": nullable(string),
                }
            )
        ),
    }
)

git_state = obj({"targetRevision": string, "scratchBranches": array(string)})

k8s_event = obj(
    {
        "ts": string,
        "type": enum("Normal", "Warning"),
        "reason": string,
        "object": string,
        "message": string,
        "source": string,
    }
)

_note = obj({"ts": string, "detail": string}, {"actor": actor, "target": string})

step_state = obj(
    {
        "id": step_id,
        "title": string,
        "actor": nullable(actor),
        "status": enum(*STEP_STATUSES),
        "startedAt": nullable(string),
        "endedAt": nullable(string),
        "notes": array(_note),
    },
    {"target": string, "explain": string, "command": string, "detail": string},
)

run_state = obj(
    {
        "id": string,
        "flow": flow_name_or_unknown,
        "kind": string,
        "title": string,
        "status": enum(*RUN_STATUSES),
        "startedAt": string,
        "endedAt": nullable(string),
        "currentStep": nullable(string),
        "steps": array(step_state),
    },
    {
        "scenario": string,
        "from": string,
        "to": string,
        # Added by the bridge (optional).
        "command": string,
        "notes": array(_note),
    },
)

kubectl_state = obj(
    {
        "dir": string,
        "current": nullable(integer),
        "applied": array(
            obj(
                {
                    "revision": integer,
                    "appliedAt": string,
                    "result": enum("applied", "rejected", "removed"),
                    "healthy": boolean,
                    "elasticsearch": string,
                    "kibana": string,
                    "description": string,
                }
            )
        ),
    }
)


def non_empty_string(value: Any, path: str, rep: Report) -> None:
    if not isinstance(value, str) or not value:
        rep.error(path, f"expected non-empty string, got {value!r}")


def ece_deployment_name(value: Any, path: str, rep: Report) -> None:
    if not isinstance(value, str) or not value:
        rep.error(path, f"expected deployment name string, got {value!r}")
    elif not value.startswith("eck-flow-"):
        rep.error(path, f"ECE deploymentName must start with 'eck-flow-', got {value!r}")


ece_actor = enum(*ECE_ACTORS)

ece_instance = obj(
    {
        "name": non_empty_string,
        "resource": enum(*ECE_RESOURCES),
        "zone": non_empty_string,
        "allocatorId": nullable(string),
        "version": nullable(string),
        "running": boolean,
        "healthy": boolean,
        "containerStarted": boolean,
        "maintenanceMode": boolean,
        "roles": array(string),
        "memoryMb": nullable(integer),
    },
    {"isMaster": boolean},
)

ece_zone = obj(
    {
        "zone": non_empty_string,
        "allocatorIds": array(string),
        "healthy": boolean,
        "instances": array(ece_instance),
    }
)

ece_resource_summary = obj(
    {
        "refId": string,
        "status": nullable(string),
        "healthy": boolean,
        "currentVersion": nullable(string),
        "targetVersion": nullable(string),
        "zoneCount": integer,
        "instances": array(ece_instance),
    },
    {
        "masterInstance": nullable(string),
        "endpoint": nullable(string),
    },
)

ece_plan_step = obj(
    {
        "id": non_empty_string,
        "label": non_empty_string,
        "known": boolean,
        "resource": enum(*ECE_RESOURCES),
        "actor": ece_actor,
        "phase": enum(*ECE_PHASES),
        "status": enum(*ECE_STEP_STATUSES),
        "stage": nullable(string),
        "startedAt": nullable(iso_utc),
        "endedAt": nullable(iso_utc),
        "durationMs": nullable(number),
    },
    {"detail": string},
)

ece_failed_attempt = obj(
    {
        "attemptId": nullable(string),
        "targetVersion": nullable(string),
        "failedStepId": nullable(string),
        "failedStepLabel": nullable(string),
        "error": string,
        "startedAt": nullable(iso_utc),
        "endedAt": nullable(iso_utc),
        "rolledBack": boolean,
        "stayedOnPreviousVersion": boolean,
        "previousVersion": nullable(string),
    }
)

ece_attempt_summary = obj(
    {
        "attemptId": string,
        "version": nullable(string),
        "status": enum(*ECE_ATTEMPT_STATUSES),
        "healthy": boolean,
        "startedAt": nullable(iso_utc),
        "endedAt": nullable(iso_utc),
        "durationMs": nullable(number),
    },
    {"error": string},
)

ece_traffic = obj(
    {
        "mode": nullable(enum(*ECE_TRAFFIC_MODES)),
        "readsOk": integer,
        "readsErr": integer,
        "writesOk": integer,
        "writesErr": integer,
        "failedWindows": integer,
        "failedWindow": nullable(
            obj(
                {
                    "firstAt": iso_utc,
                    "lastAt": iso_utc,
                    "seconds": integer,
                }
            )
        ),
    }
)

ece_state = obj(
    {
        "deploymentId": nullable(string),
        "deploymentName": nullable(ece_deployment_name),
        "region": nullable(string),
        "status": nullable(string),
        "healthy": boolean,
        "degraded": boolean,
        "error": nullable(string),
        "currentVersion": nullable(string),
        "targetVersion": nullable(string),
        "previousVersion": nullable(string),
        "kibanaVersion": nullable(string),
        "kibanaTargetVersion": nullable(string),
        "hopKind": nullable(enum(*ECE_HOP_KINDS)),
        "phase": enum(*ECE_PHASES),
        "planAttemptId": nullable(string),
        "planStatus": enum(*ECE_PLAN_STATUSES),
        "stayedOnPreviousVersion": boolean,
        "failedAttempt": nullable(ece_failed_attempt),
        "startedAt": nullable(iso_utc),
        "endedAt": nullable(iso_utc),
        "elapsedSeconds": nullable(number),
        "zoneCount": integer,
        "zones": array(ece_zone),
        "elasticsearch": nullable(ece_resource_summary),
        "kibana": nullable(ece_resource_summary),
        "steps": array(ece_plan_step),
        "history": array(ece_attempt_summary),
    },
    {
        "traffic": ece_traffic,
        "source": string,
    },
)

_flow_state_shape = obj(
    {
        "v": const(1),
        "generatedAt": iso_utc,
        "mode": enum("live", "idle"),
        "flow": nullable(flow_name),
        "detected": record(boolean),
        "cluster": nullable(
            obj(
                {
                    "name": string,
                    "context": string,
                    "nodes": array(
                        obj({"name": string, "role": enum("server", "agent"), "ready": boolean})
                    ),
                }
            )
        ),
        "operator": nullable(operator_state),
        "elasticsearch": array(elasticsearch_state),
        "kibana": nullable(kibana_state),
        "ingress": nullable(ingress_state),
        "app": nullable(app_state),
        "snapshots": nullable(snapshot_state),
        "helm": nullable(helm_state),
        "argocd": nullable(argo_state),
        "git": nullable(git_state),
        "events": array(k8s_event),
        "run": nullable(run_state),
        "errors": array(string),
    },
    {
        "kubectl": nullable(kubectl_state),
        "ece": nullable(ece_state),
    },
)

# ── FlowEvent ───────────────────────────────────────────────────────────────

plan_step = obj(
    {"id": step_id, "title": string, "actor": actor},
    {"target": string, "explain": string},
)

_EVENT_REQUIRED: dict[str, Check] = {
    "v": const(1),
    "ts": iso_utc,
    "flow": flow_name_or_unknown,
    "run_id": string,
    "type": enum(*EVENT_TYPES),
}
_EVENT_OPTIONAL: dict[str, Check] = {
    "seq": integer,
    "step": string,
    "title": string,
    "status": enum(*EVENT_STATUSES),
    "actor": actor,
    "target": string,
    "detail": string,
    "command": string,
    "data": record(anything),
}

_flow_event_shape = obj(_EVENT_REQUIRED, _EVENT_OPTIONAL)
_replay_event_shape = obj({**_EVENT_REQUIRED, "t": number}, _EVENT_OPTIONAL)


def _check_event_semantics(event: Any, path: str, rep: Report) -> None:
    if not isinstance(event, dict):
        return
    etype = event.get("type")
    eflow = event.get("flow")
    if eflow == "ece" and event.get("actor") == "make":
        rep.error(f"{path}.actor", "the 'ece' flow does not use the 'make' actor")
    if etype in ("step.start", "step.end") and not event.get("step"):
        rep.error(path, f"{etype} needs a 'step'")
    if etype == "run.start":
        data = event.get("data")
        if not isinstance(data, dict):
            rep.error(path, "run.start needs 'data' with kind and plan")
            return
        if not isinstance(data.get("kind"), str) or not data.get("kind"):
            rep.error(f"{path}.data", "run.start data needs a 'kind'")
        elif data["kind"] not in RUN_KINDS:
            rep.warn(f"{path}.data.kind", f"kind {data['kind']!r} is not one of {', '.join(RUN_KINDS)}")
        if "plan" not in data:
            rep.error(f"{path}.data", "run.start data needs a 'plan' array")
        else:
            array(plan_step)(data["plan"], f"{path}.data.plan", rep)
            if isinstance(data["plan"], list):
                seen: set[str] = set()
                for idx, step in enumerate(data["plan"]):
                    if eflow == "ece" and isinstance(step, dict) and step.get("actor") == "make":
                        rep.error(f"{path}.data.plan[{idx}].actor", "the 'ece' flow does not use the 'make' actor")
                    sid = step.get("id") if isinstance(step, dict) else None
                    if isinstance(sid, str):
                        if sid in seen:
                            rep.error(f"{path}.data.plan[{idx}].id", f"duplicate step id {sid!r}")
                        seen.add(sid)
    if etype in ("step.end", "run.end") and "status" not in event:
        rep.error(path, f"{etype} needs a 'status'")
    if etype == "run.end" and event.get("status") in ("running", "skipped"):
        rep.error(f"{path}.status", f"a run cannot end as {event.get('status')!r}")


def validate_flow_event(event: Any, path: str = "$", rep: Report | None = None) -> Report:
    rep = rep or Report()
    _flow_event_shape(event, path, rep)
    _check_event_semantics(event, path, rep)
    return rep


def validate_flow_state(state: Any, path: str = "$", rep: Report | None = None) -> Report:
    rep = rep or Report()
    _flow_state_shape(state, path, rep)
    if not isinstance(state, dict):
        return rep
    mode, flow = state.get("mode"), state.get("flow")
    if mode == "live" and flow is None:
        rep.error(path, "mode is 'live' but flow is null")
    if mode == "idle" and flow is not None:
        rep.error(path, "mode is 'idle' but flow is set")
    if mode == "live" and flow == "ece":
        if state.get("ece") is None:
            rep.error(path, "mode is 'live' and flow is 'ece' but ece is null")
    elif mode == "live" and state.get("cluster") is None:
        rep.error(path, "mode is 'live' but cluster is null")
    detected = state.get("detected")
    if isinstance(detected, dict) and isinstance(flow, str) and detected.get(flow) is not True:
        rep.error(f"{path}.detected", f"flow is {flow!r} but detected.{flow} is not true")
    events = state.get("events")
    if isinstance(events, list) and len(events) > 50:
        rep.error(f"{path}.events", f"holds {len(events)} events; the contract caps it at 50")
    ece = state.get("ece")
    if isinstance(ece, dict):
        zc = ece.get("zoneCount")
        if isinstance(zc, int) and not isinstance(zc, bool):
            if zc < 0 or zc > 3:
                rep.error(f"{path}.ece.zoneCount", f"expected 0..3 availability zones, got {zc}")
    run = state.get("run")
    if isinstance(run, dict):
        _check_run_semantics(run, f"{path}.run", rep)
    return rep


def _check_run_semantics(run: dict[str, Any], path: str, rep: Report) -> None:
    steps = run.get("steps")
    if not isinstance(steps, list):
        return
    rflow = run.get("flow")
    for idx, step in enumerate(steps):
        if rflow == "ece" and isinstance(step, dict) and step.get("actor") == "make":
            rep.error(f"{path}.steps[{idx}].actor", "the 'ece' flow does not use the 'make' actor")
    ids = [s.get("id") for s in steps if isinstance(s, dict)]
    for sid in sorted({i for i in ids if isinstance(i, str) and ids.count(i) > 1}):
        rep.error(f"{path}.steps", f"duplicate step id {sid!r}")
    current = run.get("currentStep")
    if isinstance(current, str) and current not in ids:
        rep.error(f"{path}.currentStep", f"{current!r} is not one of the run's steps")
    if run.get("status") == "running" and run.get("endedAt") is not None:
        rep.error(path, "status is 'running' but endedAt is set")
    if run.get("status") in ("ok", "failed", "rolled-back") and run.get("endedAt") is None:
        rep.error(path, f"status is {run.get('status')!r} but endedAt is null")


# ── Replay ──────────────────────────────────────────────────────────────────

replay_meta = obj(
    {
        "id": string,
        "title": string,
        "flow": flow_name,
        "kind": string,
        "source": enum(*REPLAY_SOURCES),
        "recordedAt": string,
        "durationMs": number,
        "outcome": enum(*REPLAY_OUTCOMES),
    },
    {
        "scenario": string,
        "from": string,
        "to": string,
        "origin": string,
        "note": string,
        "basedOn": string,
    },
)


def validate_replay(replay: Any, path: str = "$", rep: Report | None = None) -> Report:
    rep = rep or Report()
    if not isinstance(replay, dict):
        rep.error(path, f"expected object, got {_type_name(replay)}")
        return rep
    for key in replay:
        if key not in ("v", "meta", "frames", "events"):
            rep.warn(path, f"field {key!r} is not in the contract")
    for key in ("v", "meta", "frames", "events"):
        if key not in replay:
            rep.error(path, f"missing required field {key!r}")
    if "v" in replay:
        const(1)(replay["v"], f"{path}.v", rep)
    if "meta" in replay:
        replay_meta(replay["meta"], f"{path}.meta", rep)

    last_t = -1.0
    frames = replay.get("frames")
    if "frames" in replay and not isinstance(frames, list):
        rep.error(f"{path}.frames", f"expected array, got {_type_name(frames)}")
    elif isinstance(frames, list):
        if not frames:
            rep.error(f"{path}.frames", "a replay needs at least one frame")
        for idx, frame in enumerate(frames):
            fpath = f"{path}.frames[{idx}]"
            if not isinstance(frame, dict):
                rep.error(fpath, f"expected object, got {_type_name(frame)}")
                continue
            for key in frame:
                if key not in ("t", "state"):
                    rep.warn(fpath, f"field {key!r} is not in the contract")
            t = frame.get("t")
            if isinstance(t, bool) or not isinstance(t, (int, float)):
                rep.error(f"{fpath}.t", f"expected number, got {_type_name(t)}")
            else:
                if t < 0:
                    rep.error(f"{fpath}.t", "must not be negative")
                if t < last_t:
                    rep.error(f"{fpath}.t", f"frames must be in time order ({t} after {last_t})")
                last_t = max(last_t, float(t))
            if "state" not in frame:
                rep.error(fpath, "missing required field 'state'")
            else:
                validate_flow_state(frame["state"], f"{fpath}.state", rep)

    last_event_t = -1.0
    events = replay.get("events")
    if "events" in replay and not isinstance(events, list):
        rep.error(f"{path}.events", f"expected array, got {_type_name(events)}")
    elif isinstance(events, list):
        for idx, event in enumerate(events):
            epath = f"{path}.events[{idx}]"
            _replay_event_shape(event, epath, rep)
            _check_event_semantics(event, epath, rep)
            t = event.get("t") if isinstance(event, dict) else None
            if isinstance(t, (int, float)) and not isinstance(t, bool):
                if t < 0:
                    rep.error(f"{epath}.t", "must not be negative")
                if t < last_event_t:
                    rep.error(f"{epath}.t", f"events must be in time order ({t} after {last_event_t})")
                last_event_t = max(last_event_t, float(t))

    meta = replay.get("meta")
    if isinstance(meta, dict):
        duration = meta.get("durationMs")
        if isinstance(duration, (int, float)) and not isinstance(duration, bool):
            if duration < max(last_t, last_event_t):
                rep.error(
                    f"{path}.meta.durationMs",
                    f"{duration} is shorter than the last frame or event ({max(last_t, last_event_t)})",
                )
        if isinstance(frames, list) and frames and isinstance(meta.get("flow"), str):
            flows = {
                f["state"].get("flow")
                for f in frames
                if isinstance(f, dict) and isinstance(f.get("state"), dict) and f["state"].get("flow")
            }
            if flows and meta["flow"] not in flows:
                rep.warn(f"{path}.meta.flow", f"{meta['flow']!r} does not match the frames ({sorted(flows)})")
    return rep


# ── Files ───────────────────────────────────────────────────────────────────


def detect_kind(doc: Any) -> str:
    """Work out which contract shape a parsed JSON document is meant to be."""
    if isinstance(doc, dict):
        if "frames" in doc or "meta" in doc:
            return "replay"
        if "mode" in doc or "detected" in doc:
            return "state"
        if isinstance(doc.get("events"), list) and set(doc) <= {"events", "generation", "lastSeq"}:
            return "events"
        if "type" in doc and "run_id" in doc:
            return "event"
    if isinstance(doc, list):
        return "events"
    return "unknown"


def validate_document(doc: Any, kind: str | None = None) -> tuple[str, Report]:
    kind = kind or detect_kind(doc)
    rep = Report()
    if kind == "replay":
        validate_replay(doc, "$", rep)
    elif kind == "state":
        validate_flow_state(doc, "$", rep)
    elif kind == "event":
        validate_flow_event(doc, "$", rep)
    elif kind == "events":
        items = doc.get("events") if isinstance(doc, dict) else doc
        for idx, event in enumerate(items or []):
            validate_flow_event(event, f"$[{idx}]", rep)
    else:
        rep.error("$", "not a FlowState, Replay or FlowEvent document")
    return kind, rep


def validate_file(path: Path, kind: str | None = None) -> tuple[str, Report]:
    """Validate a .json file (FlowState, Replay, events) or a .jsonl events file."""
    rep = Report()
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        rep.error("$", f"cannot read {path}: {exc}")
        return kind or "unknown", rep

    if path.suffix == ".jsonl" or kind == "jsonl":
        for lineno, line in enumerate(text.splitlines(), start=1):
            if not line.strip():
                continue
            try:
                event = json.loads(line)
            except ValueError as exc:
                rep.error(f"line {lineno}", f"not JSON: {exc}")
                continue
            validate_flow_event(event, f"line {lineno}", rep)
        return "events", rep

    try:
        doc = json.loads(text)
    except ValueError as exc:
        rep.error("$", f"not JSON: {exc}")
        return kind or "unknown", rep
    return validate_document(doc, kind)
