"""Elastic Cloud Enterprise (ECE) collector for the flow bridge.

Polls the ECE REST API (`GET /api/v1/deployments` and
`GET /api/v1/deployments/{id}?show_plan_logs=true&show_plans=true&show_plan_history=true`)
over HTTPS with certificate verification disabled (ECE uses self-signed TLS),
keeps only `eck-flow-*` deployments, reads optional traffic stats from
`generated/ece/traffic.{stats,mode}`, and builds the `EceState` object of
`docs/flow/CONTRACT.md`.

Strictly read-only (HTTP GET only) and credential-safe: `ECE_PASSWORD`,
`elastic` passwords, tokens and auth headers are registered with the redactor
and never returned, logged or written.
"""

from __future__ import annotations

import base64
from datetime import datetime, timezone
import http.client
import json
from pathlib import Path
import re
import ssl
import time
from typing import Any, Protocol
from urllib.parse import urlparse

import flow_contract

DEPLOYMENT_PREFIX = "eck-flow-"
MAX_ECE_HTTP_BODY = 8 * 1024 * 1024
SEMVER_RE = re.compile(r"^v?(\d+)\.(\d+)\.(\d+)(?:[-+][0-9A-Za-z.-]+)?$")
SENSITIVE_KEY_RE = re.compile(
    r"(?i)(password|passwd|pwd|secret|token|api[_-]?key|credentials|authorization|keystore|auth_header)"
)
ISO_PARSE_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(?:\.(\d+))?\s*(Z|[+-]\d{2}:?\d{2})?$"
)


class _RedactorLike(Protocol):
    def add(self, secret: str | None) -> None: ...
    def text(self, value: str) -> str: ...
    def deep(self, value: Any) -> Any: ...


class EceCollectError(Exception):
    """Safe, credential-scrubbed error raised when polling ECE fails."""


def _short(text: str, limit: int = 200) -> str:
    line = " ".join(str(text).split())
    return line if len(line) <= limit else line[: limit - 1] + "…"


def _parse_dt(value: Any) -> datetime | None:
    if not isinstance(value, str) or not value.strip():
        return None
    match = ISO_PARSE_RE.match(value.strip())
    if not match:
        return None
    day, clock, frac, zone = match.groups()
    zone = zone or "Z"
    zone = "+00:00" if zone == "Z" else (zone if ":" in zone else f"{zone[:3]}:{zone[3:]}")
    try:
        return datetime.fromisoformat(f"{day}T{clock}.{(frac or '0')[:6]:0<6}{zone}").astimezone(timezone.utc)
    except ValueError:
        return None


def normalize_iso(value: Any) -> str | None:
    dt = _parse_dt(value)
    if dt is None:
        return None
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def epoch_to_iso(epoch: float) -> str:
    return datetime.fromtimestamp(epoch, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def classify_hop(from_version: str | None, to_version: str | None) -> str | None:
    """Classify a stack version transition as 'patch', 'minor', 'major' or None."""
    if not from_version or not to_version or from_version == to_version:
        return None
    m_from = SEMVER_RE.match(from_version.strip())
    m_to = SEMVER_RE.match(to_version.strip())
    if not m_from or not m_to:
        return None
    maj1, min1, _pat1 = (int(x) for x in m_from.groups())
    maj2, min2, _pat2 = (int(x) for x in m_to.groups())
    if maj1 != maj2:
        return "major"
    if min1 != min2:
        return "minor"
    return "patch"


def scrub_raw_payload(value: Any) -> Any:
    """Drop secret-bearing keys from raw ECE API dictionaries before processing."""
    if isinstance(value, dict):
        out: dict[str, Any] = {}
        for k, v in value.items():
            if SENSITIVE_KEY_RE.search(str(k)):
                continue
            out[k] = scrub_raw_payload(v)
        return out
    if isinstance(value, list):
        return [scrub_raw_payload(item) for item in value]
    return value


def sanitize_endpoint(raw: Any) -> str | None:
    """Strip any userinfo or query parameters from an endpoint/URL string."""
    if not isinstance(raw, str) or not raw.strip():
        return None
    text = raw.strip()
    if "://" in text:
        parsed = urlparse(text)
        if not parsed.hostname:
            return None
        port = f":{parsed.port}" if parsed.port else ""
        return f"{parsed.scheme}://{parsed.hostname}{port}"
    # Plain hostname (e.g. "<id>.<ip>.ip.es.io"): strip any accidental user@ prefix.
    return text.rsplit("@", 1)[-1].split("/", 1)[0]


class EceApiClient:
    """Read-only HTTPS/HTTP GET client for the ECE API with TLS verification off."""

    def __init__(
        self,
        base_url: str,
        user: str | None,
        password: str | None,
        redactor: _RedactorLike,
        timeout: float = 5.0,
    ) -> None:
        self.redactor = redactor
        self.timeout = timeout
        self.user = user or ""
        self.password = password or ""
        if self.password:
            self.redactor.add(self.password)
        if self.user and self.password:
            combo = f"{self.user}:{self.password}"
            self.redactor.add(combo)
            self.redactor.add(base64.b64encode(combo.encode("utf-8")).decode("ascii"))

        parsed = urlparse(base_url.strip())
        if parsed.password:
            self.redactor.add(parsed.password)
        if parsed.username and parsed.password:
            self.redactor.add(f"{parsed.username}:{parsed.password}")
        self.scheme = (parsed.scheme or "https").lower()
        self.hostname = parsed.hostname or ""
        self.port = parsed.port or (443 if self.scheme == "https" else 80)
        self.base_path = parsed.path.rstrip("/")

        # ECE always uses self-signed certificates; never verify TLS.
        self._tls = ssl.create_default_context()
        self._tls.check_hostname = False
        self._tls.verify_mode = ssl.CERT_NONE

    def get_json(self, path: str) -> Any:
        label_path = path.split("?", 1)[0]
        if not self.hostname:
            raise EceCollectError("ece: ECE_URL has no hostname")
        conn: http.client.HTTPConnection
        if self.scheme == "https":
            conn = http.client.HTTPSConnection(
                self.hostname, self.port, timeout=self.timeout, context=self._tls
            )
        else:
            conn = http.client.HTTPConnection(self.hostname, self.port, timeout=self.timeout)

        headers = {"Accept": "application/json", "Connection": "close"}
        if self.user and self.password:
            token = base64.b64encode(f"{self.user}:{self.password}".encode("utf-8")).decode("ascii")
            headers["Authorization"] = f"Basic {token}"

        try:
            conn.request("GET", f"{self.base_path}{path}", headers=headers)
            resp = conn.getresponse()
            body = resp.read(MAX_ECE_HTTP_BODY + 1)
            if len(body) > MAX_ECE_HTTP_BODY:
                raise EceCollectError(f"ece: GET {label_path}: response too large")
            status = resp.status
        except EceCollectError:
            raise
        except (OSError, http.client.HTTPException) as exc:
            reason = "timed out" if isinstance(exc, TimeoutError) else (str(exc) or type(exc).__name__)
            safe = _short(self.redactor.text(reason), 120)
            raise EceCollectError(f"ece: GET {label_path}: {safe}") from exc
        finally:
            conn.close()

        if status >= 400:
            detail = f"HTTP {status}"
            try:
                err_doc = scrub_raw_payload(json.loads(body.decode("utf-8", errors="replace")))
                if isinstance(err_doc, dict):
                    errs = err_doc.get("errors")
                    if isinstance(errs, list) and errs and isinstance(errs[0], dict):
                        msg = errs[0].get("message") or errs[0].get("code")
                        if isinstance(msg, str) and msg.strip():
                            detail = f"HTTP {status} ({_short(self.redactor.text(msg), 100)})"
                    elif isinstance(err_doc.get("message"), str) and err_doc["message"].strip():
                        detail = f"HTTP {status} ({_short(self.redactor.text(err_doc['message']), 100)})"
            except ValueError:
                pass
            raise EceCollectError(f"ece: GET {label_path}: {detail}")

        try:
            parsed_json = json.loads(body.decode("utf-8", errors="replace"))
        except ValueError as exc:
            raise EceCollectError(f"ece: GET {label_path}: unreadable JSON") from exc
        return scrub_raw_payload(parsed_json)


# ── Pure builders: ECE API JSON → EceState ──────────────────────────────────


def is_in_scope_deployment(dep: Any) -> bool:
    """Only deployments named `eck-flow-*` are in scope."""
    if not isinstance(dep, dict):
        return False
    name = dep.get("name")
    return isinstance(name, str) and name.startswith(DEPLOYMENT_PREFIX)


def _deployment_status(dep: dict[str, Any]) -> str:
    resources = dep.get("resources")
    if isinstance(resources, dict):
        es_list = resources.get("elasticsearch") or []
        if es_list and isinstance(es_list[0], dict):
            status = (es_list[0].get("info") or {}).get("status")
            if isinstance(status, str) and status:
                return status.lower()
    elif isinstance(resources, list):
        for res in resources:
            if isinstance(res, dict) and res.get("kind") == "elasticsearch":
                status = (res.get("info") or {}).get("status") or res.get("status")
                if isinstance(status, str) and status:
                    return status.lower()
    return "unknown"


def _deployment_sort_key(dep: dict[str, Any]) -> tuple[int, str, str, str]:
    status = _deployment_status(dep)
    active_rank = 0 if status in ("stopped", "stopping") else 1
    meta = dep.get("metadata") if isinstance(dep.get("metadata"), dict) else {}
    created = str(meta.get("created_at") or meta.get("last_modified") or "")
    modified = str(meta.get("last_modified") or "")
    name = str(dep.get("name") or "")
    return (active_rank, created, modified, name)


def rank_deployments(
    deployments: list[Any],
    selector: str | None = None,
) -> list[dict[str, Any]]:
    """Return in-scope `eck-flow-*` deployments ordered newest-first."""
    scoped = [d for d in deployments if is_in_scope_deployment(d)]
    if selector:
        wanted = selector.strip()
        scoped = [d for d in scoped if d.get("name") == wanted or d.get("id") == wanted]
    scoped.sort(key=_deployment_sort_key, reverse=True)
    return scoped


def choose_deployment(
    deployments: list[Any],
    selector: str | None = None,
    *,
    include_stopped: bool = False,
) -> dict[str, Any] | None:
    """Pick the target `eck-flow-*` deployment, ignoring platform deployments."""
    ranked = rank_deployments(deployments, selector)
    if not ranked:
        return None
    if selector or include_stopped:
        return ranked[0]
    active = [d for d in ranked if _deployment_status(d) not in ("stopped", "stopping")]
    return active[0] if active else None


def _plan_version(attempt: Any, resource: str = "elasticsearch") -> str | None:
    if not isinstance(attempt, dict):
        return None
    plan = attempt.get("plan")
    if not isinstance(plan, dict):
        return None
    block = plan.get(resource)
    if isinstance(block, dict) and isinstance(block.get("version"), str) and block["version"]:
        return block["version"]
    return None


def _plan_zone_count(attempt: Any) -> int | None:
    if not isinstance(attempt, dict):
        return None
    plan = attempt.get("plan")
    if not isinstance(plan, dict):
        return None
    if isinstance(plan.get("zone_count"), int) and 1 <= plan["zone_count"] <= 3:
        return int(plan["zone_count"])
    topo = plan.get("cluster_topology")
    if isinstance(topo, list):
        active_counts: list[int] = []
        any_counts: list[int] = []
        for elem in topo:
            if not isinstance(elem, dict):
                continue
            zc = elem.get("zone_count")
            if not isinstance(zc, int) or isinstance(zc, bool) or zc < 1:
                continue
            capped = min(zc, 3)
            any_counts.append(capped)
            size_val = ((elem.get("size") or {}).get("value")) if isinstance(elem.get("size"), dict) else None
            if isinstance(size_val, (int, float)) and size_val > 0:
                active_counts.append(capped)
        if active_counts:
            return max(active_counts)
        if any_counts:
            return max(any_counts)
    return None


def _attempt_has_error(attempt: Any) -> bool:
    if not isinstance(attempt, dict):
        return False
    if attempt.get("failed") is True or attempt.get("healthy") is False:
        return True
    if attempt.get("error"):
        return True
    for step in attempt.get("plan_attempt_log") or []:
        if not isinstance(step, dict):
            continue
        if step.get("failed") is True or str(step.get("status") or "").lower() in ("error", "failed"):
            return True
    return False


def _attempt_rolled_back(attempt: Any, pending_present: bool) -> bool:
    if not isinstance(attempt, dict):
        return False
    for step in attempt.get("plan_attempt_log") or []:
        if isinstance(step, dict) and step.get("step_id") == "rollback-clean-up":
            if str(step.get("status") or "").lower() in ("success", "completed", "ok"):
                return True
        for msg_entry in (step.get("info_log") or []) if isinstance(step, dict) else []:
            if isinstance(msg_entry, dict):
                msg = str(msg_entry.get("message") or "").lower()
                if "aborted by deletion of pending plan" in msg or "finished rollback" in msg:
                    return True
    return not pending_present


def _extract_attempt_error(attempt: dict[str, Any], redactor: _RedactorLike) -> tuple[str | None, str | None, str]:
    """Return (failed_step_id, failed_step_label, error_text) for a failed attempt."""
    failed_sid: str | None = None
    messages: list[str] = []

    top_err = attempt.get("error")
    if isinstance(top_err, str) and top_err.strip():
        messages.append(top_err.strip())
    elif isinstance(top_err, dict):
        msg = top_err.get("message") or top_err.get("reason")
        if isinstance(msg, str) and msg.strip():
            messages.append(msg.strip())

    log = [s for s in (attempt.get("plan_attempt_log") or []) if isinstance(s, dict)]
    # Prefer the step that actually stalled/errored before generic `plan-completed`.
    for step in log:
        sid = str(step.get("step_id") or "")
        st = str(step.get("status") or "").lower()
        stage = str(step.get("stage") or "").lower()
        is_err = step.get("failed") is True or st in ("error", "failed")
        is_aborted_midflight = sid != "plan-completed" and stage == "in_progress" and st == "pending"
        if (is_err or is_aborted_midflight) and sid:
            if failed_sid is None or failed_sid == "plan-completed":
                failed_sid = sid
        if is_err:
            for entry in reversed(step.get("info_log") or []):
                if not isinstance(entry, dict):
                    continue
                msg = entry.get("message")
                if isinstance(msg, str) and msg.strip():
                    messages.append(msg.strip())
                details = entry.get("details")
                if isinstance(details, dict):
                    for inst_key, inst_msg in details.items():
                        if isinstance(inst_msg, str) and inst_msg.strip():
                            messages.append(f"{inst_key}: {inst_msg.strip()}")
                break

    label = flow_contract.ece_step_meta(failed_sid)[0] if failed_sid else None
    combined = " — ".join(dict.fromkeys(m for m in messages if m)) or "Plan attempt failed"
    return failed_sid, label, _short(redactor.text(combined), 280)


def _step_status(raw: dict[str, Any], *, attempt_failed_done: bool) -> str:
    st = str(raw.get("status") or "").lower()
    stage = str(raw.get("stage") or "").lower()
    if raw.get("failed") is True or st in ("error", "failed"):
        return "failed"
    if st in ("success", "completed", "ok"):
        return "ok"
    if st in ("in_progress", "running") or stage in ("starting", "in_progress"):
        return "failed" if attempt_failed_done else "running"
    return "pending"


def build_plan_steps(
    attempt: Any,
    resource: str,
    redactor: _RedactorLike,
    *,
    attempt_failed_done: bool = False,
) -> list[dict[str, Any]]:
    if not isinstance(attempt, dict):
        return []
    out: list[dict[str, Any]] = []
    for raw in attempt.get("plan_attempt_log") or []:
        if not isinstance(raw, dict):
            continue
        sid = str(raw.get("step_id") or "").strip()
        if not sid:
            continue
        status = _step_status(raw, attempt_failed_done=attempt_failed_done)
        label, known, actor, phase = flow_contract.ece_step_meta(sid, resource=resource)
        if sid == "plan-completed" and status == "failed":
            phase = "failed"
        started = normalize_iso(raw.get("started"))
        ended = normalize_iso(raw.get("completed")) if status in ("ok", "failed") else None
        dur_raw = raw.get("duration_in_millis")
        duration_ms: float | int | None = None
        if status in ("ok", "failed") and isinstance(dur_raw, (int, float)) and not isinstance(dur_raw, bool):
            duration_ms = max(0, int(dur_raw)) if isinstance(dur_raw, int) else max(0.0, float(dur_raw))

        detail = ""
        info_log = raw.get("info_log")
        if isinstance(info_log, list) and info_log:
            last = info_log[-1]
            if isinstance(last, dict) and isinstance(last.get("message"), str):
                detail = _short(redactor.text(last["message"]), 240)

        step_obj: dict[str, Any] = {
            "id": sid,
            "label": label,
            "known": known,
            "resource": resource,
            "actor": actor,
            "phase": phase,
            "status": status,
            "stage": str(raw.get("stage")) if isinstance(raw.get("stage"), str) and raw.get("stage") else None,
            "startedAt": started,
            "endedAt": ended,
            "durationMs": duration_ms,
        }
        if detail:
            step_obj["detail"] = detail
        out.append(step_obj)
    return out


def build_instances(
    info: dict[str, Any],
    resource: str,
    master_name: str | None = None,
) -> list[dict[str, Any]]:
    topo = info.get("topology") if isinstance(info.get("topology"), dict) else {}
    raw_instances = topo.get("instances") if isinstance(topo.get("instances"), list) else []
    out: list[dict[str, Any]] = []
    for inst in raw_instances:
        if not isinstance(inst, dict):
            continue
        name = str(inst.get("instance_name") or inst.get("id") or "").strip()
        if not name:
            continue
        zone = str(inst.get("zone") or inst.get("logical_zone") or "zone-1").strip() or "zone-1"
        roles_raw = inst.get("node_roles") or inst.get("service_roles") or (["kibana"] if resource == "kibana" else [])
        roles = [str(r) for r in roles_raw] if isinstance(roles_raw, list) else []
        mem = inst.get("memory") if isinstance(inst.get("memory"), dict) else {}
        cap = mem.get("instance_capacity")
        mem_mb = int(cap) if isinstance(cap, (int, float)) and not isinstance(cap, bool) else None
        entry: dict[str, Any] = {
            "name": name,
            "resource": resource,
            "zone": zone,
            "allocatorId": str(inst["allocator_id"]) if inst.get("allocator_id") else None,
            "version": str(inst["service_version"]) if inst.get("service_version") else None,
            "running": bool(inst.get("service_running")),
            "healthy": bool(inst.get("healthy")),
            "containerStarted": bool(inst.get("container_started")),
            "maintenanceMode": bool(inst.get("maintenance_mode")),
            "roles": roles,
            "memoryMb": mem_mb,
        }
        if resource == "elasticsearch":
            entry["isMaster"] = bool(master_name and name == master_name)
        out.append(entry)
    out.sort(key=lambda item: (item["zone"], item["name"]))
    return out


def build_zones(instances: list[dict[str, Any]], zone_count: int) -> list[dict[str, Any]]:
    by_zone: dict[str, list[dict[str, Any]]] = {}
    for inst in instances:
        by_zone.setdefault(inst["zone"], []).append(inst)
    zones: list[dict[str, Any]] = []
    for zone_name in sorted(by_zone):
        members = by_zone[zone_name]
        allocators = sorted({m["allocatorId"] for m in members if m.get("allocatorId")})
        healthy = bool(members) and all(m["running"] and m["healthy"] for m in members)
        zones.append(
            {
                "zone": zone_name,
                "allocatorIds": allocators,
                "healthy": healthy,
                "instances": members,
            }
        )
    # If topology has not populated instances yet (initializing/stopped), still
    # surface the declared zone slots when zone_count is known and zones is empty.
    if not zones and 1 <= zone_count <= 3:
        for idx in range(1, zone_count + 1):
            zones.append(
                {
                    "zone": f"zone-{idx}",
                    "allocatorIds": [],
                    "healthy": False,
                    "instances": [],
                }
            )
    return zones


def read_traffic(ece_state_dir: Path | None) -> dict[str, Any] | None:
    """Read optional `generated/ece/traffic.{stats,mode}`. None when absent."""
    if ece_state_dir is None:
        return None
    stats_file = ece_state_dir / "traffic.stats"
    mode_file = ece_state_dir / "traffic.mode"
    has_stats = stats_file.is_file()
    has_mode = mode_file.is_file()
    if not has_stats and not has_mode:
        return None

    mode: str | None = None
    if has_mode:
        try:
            raw_mode = mode_file.read_text(encoding="utf-8", errors="replace").strip().lower()
            if raw_mode in flow_contract.ECE_TRAFFIC_MODES:
                mode = raw_mode
        except OSError:
            mode = None

    raw_stats: dict[str, Any] = {}
    if has_stats:
        try:
            loaded = json.loads(stats_file.read_text(encoding="utf-8", errors="replace"))
            if isinstance(loaded, dict):
                raw_stats = loaded
        except (OSError, ValueError):
            raw_stats = {}

    def _count(key: str) -> int:
        val = raw_stats.get(key)
        if isinstance(val, (int, float)) and not isinstance(val, bool):
            return max(0, int(val))
        return 0

    windows = [
        float(ts)
        for ts in (raw_stats.get("failed_windows") or [])
        if isinstance(ts, (int, float)) and not isinstance(ts, bool) and ts > 0
    ]
    failed_window = None
    if windows:
        failed_window = {
            "firstAt": epoch_to_iso(min(windows)),
            "lastAt": epoch_to_iso(max(windows)),
            "seconds": len(windows),
        }

    return {
        "mode": mode,
        "readsOk": _count("reads_ok"),
        "readsErr": _count("reads_err"),
        "writesOk": _count("writes_ok"),
        "writesErr": _count("writes_err"),
        "failedWindows": len(windows),
        "failedWindow": failed_window,
    }


def _derive_phase(
    *,
    has_deployment: bool,
    es_status: str | None,
    es_healthy: bool,
    pending_active: bool,
    failed_attempt: dict[str, Any] | None,
    steps: list[dict[str, Any]],
    es_instances: list[dict[str, Any]],
) -> str:
    if not has_deployment:
        return "preflight"
    if failed_attempt is not None:
        return "failed"
    if pending_active:
        running = [s for s in steps if s["status"] == "running"]
        if not steps:
            return "submit-plan"
        if any(s["phase"] == "per-zone-rolling" for s in running):
            return "per-zone-rolling"
        versions_live = {i["version"] for i in es_instances if i.get("version")}
        if len(versions_live) > 1 or any(i["maintenanceMode"] for i in es_instances):
            return "per-zone-rolling"
        if any(s["phase"] == "verify" for s in running):
            return "verify"
        if any(s["phase"] == "submit-plan" for s in running):
            return "submit-plan"
        if running:
            return running[-1]["phase"]
        last = steps[-1]
        if last["phase"] == "done":
            return "verify"
        return last["phase"]
    if es_status in ("initializing", None) and not es_healthy and not steps:
        return "preflight"
    if es_healthy:
        return "done"
    return "verify" if steps else "preflight"


def build_ece_state(
    dep: dict[str, Any] | None,
    redactor: _RedactorLike,
    *,
    degraded: bool = False,
    error: str | None = None,
    traffic: dict[str, Any] | None = None,
    source_label: str | None = None,
    now_epoch: float | None = None,
) -> dict[str, Any]:
    """Turn a scrubbed `/api/v1/deployments/{id}` payload into `EceState`."""
    now_dt = datetime.fromtimestamp(now_epoch if now_epoch is not None else time.time(), timezone.utc)
    safe_error = _short(redactor.text(error), 220) if error else None

    if dep is None or not is_in_scope_deployment(dep):
        base: dict[str, Any] = {
            "deploymentId": None,
            "deploymentName": None,
            "region": None,
            "status": None,
            "healthy": False,
            "degraded": degraded,
            "error": safe_error,
            "currentVersion": None,
            "targetVersion": None,
            "previousVersion": None,
            "kibanaVersion": None,
            "kibanaTargetVersion": None,
            "hopKind": None,
            "phase": "preflight",
            "planAttemptId": None,
            "planStatus": "idle",
            "stayedOnPreviousVersion": False,
            "failedAttempt": None,
            "startedAt": None,
            "endedAt": None,
            "elapsedSeconds": None,
            "zoneCount": 0,
            "zones": [],
            "elasticsearch": None,
            "kibana": None,
            "steps": [],
            "history": [],
        }
        if traffic is not None:
            base["traffic"] = traffic
        if source_label:
            base["source"] = source_label
        return redactor.deep(base)

    resources = dep.get("resources") if isinstance(dep.get("resources"), dict) else {}
    es_res = ((resources.get("elasticsearch") or [None])[0]) or {}
    kb_res = ((resources.get("kibana") or [None])[0])
    es_info = es_res.get("info") if isinstance(es_res.get("info"), dict) else {}
    kb_info = kb_res.get("info") if isinstance(kb_res, dict) and isinstance(kb_res.get("info"), dict) else {}

    es_pi = es_info.get("plan_info") if isinstance(es_info.get("plan_info"), dict) else {}
    kb_pi = kb_info.get("plan_info") if isinstance(kb_info.get("plan_info"), dict) else {}

    master_name: str | None = None
    masters = (((es_info.get("elasticsearch") or {}).get("master_info") or {}).get("masters")) or []
    if isinstance(masters, list) and masters and isinstance(masters[0], dict):
        m_inst = masters[0].get("master_instance_name")
        if isinstance(m_inst, str) and m_inst:
            master_name = m_inst

    es_instances = build_instances(es_info, "elasticsearch", master_name=master_name)
    kb_instances = build_instances(kb_info, "kibana") if kb_res else []

    current_att = es_pi.get("current") if isinstance(es_pi.get("current"), dict) else None
    pending_att = es_pi.get("pending") if isinstance(es_pi.get("pending"), dict) else None
    raw_history = [h for h in (es_pi.get("history") or []) if isinstance(h, dict)]

    # Build ordered history summaries and locate the last known healthy plan version.
    history_summaries: list[dict[str, Any]] = []
    healthy_versions: list[str] = []
    for hist in raw_history:
        hid = str(hist.get("plan_attempt_id") or "")
        if not hid:
            continue
        h_ver = _plan_version(hist, "elasticsearch")
        h_err = _attempt_has_error(hist)
        h_rolled = h_err and _attempt_rolled_back(hist, pending_present=False)
        h_status = "rolled-back" if h_rolled else ("failed" if h_err else "succeeded")
        if not h_err and h_ver:
            healthy_versions.append(h_ver)
        h_start = _parse_dt(hist.get("attempt_start_time"))
        h_end = _parse_dt(hist.get("attempt_end_time"))
        h_dur: int | None = None
        if h_start and h_end:
            h_dur = max(0, int((h_end - h_start).total_seconds() * 1000))
        summary: dict[str, Any] = {
            "attemptId": hid,
            "version": h_ver,
            "status": h_status,
            "healthy": bool(hist.get("healthy")) and not h_err,
            "startedAt": normalize_iso(hist.get("attempt_start_time")),
            "endedAt": normalize_iso(hist.get("attempt_end_time")),
            "durationMs": h_dur,
        }
        if h_err:
            summary["error"] = _extract_attempt_error(hist, redactor)[2]
        history_summaries.append(summary)

    # Live version: running healthy ES instances are authoritative when a plan failed.
    running_versions = [i["version"] for i in es_instances if i.get("running") and i.get("version")]
    any_inst_versions = [i["version"] for i in es_instances if i.get("version")]
    current_plan_ver = _plan_version(current_att, "elasticsearch")
    pending_plan_ver = _plan_version(pending_att, "elasticsearch")

    last_healthy_ver = healthy_versions[-1] if healthy_versions else None
    if current_att and not _attempt_has_error(current_att) and current_plan_ver:
        last_healthy_ver = current_plan_ver

    if pending_att is not None:
        # While a pending plan is running (or failed), current_att is the prior plan.
        live_version = current_plan_ver or (running_versions[0] if running_versions else last_healthy_ver)
    elif current_att and _attempt_has_error(current_att):
        # ECE placed the failed attempt into `current`, while instances kept the prior version.
        live_version = (running_versions[0] if running_versions else None) or last_healthy_ver or current_plan_ver
    else:
        live_version = current_plan_ver or (running_versions[0] if running_versions else None) or (
            any_inst_versions[0] if any_inst_versions else last_healthy_ver
        )

    # Identify active vs failed attempt.
    failed_att_raw: dict[str, Any] | None = None
    if pending_att is not None and _attempt_has_error(pending_att):
        failed_att_raw = pending_att
    elif pending_att is None and current_att is not None and _attempt_has_error(current_att):
        failed_att_raw = current_att
    elif pending_att is None and raw_history and _attempt_has_error(raw_history[-1]):
        # Cancelled pending plan (`DELETE .../plan/pending`) moves into history[-1]
        # while `current` stays on the older healthy plan.
        last_hist = raw_history[-1]
        if current_att is None or last_hist.get("plan_attempt_id") != current_att.get("plan_attempt_id"):
            cur_end = str((current_att or {}).get("attempt_end_time") or "")
            hist_start = str(last_hist.get("attempt_start_time") or "")
            if not cur_end or not hist_start or hist_start >= cur_end:
                failed_att_raw = last_hist

    kb_pend_att = kb_pi.get("pending") if isinstance(kb_pi.get("pending"), dict) else None
    kb_pending_active = kb_pend_att is not None and not _attempt_has_error(kb_pend_att)
    pending_active = (pending_att is not None and failed_att_raw is None) or kb_pending_active
    display_att = pending_att if pending_att is not None else (failed_att_raw or current_att)
    attempt_failed_done = failed_att_raw is not None and (
        pending_att is None or bool(failed_att_raw.get("attempt_end_time"))
    )

    es_steps = build_plan_steps(
        display_att, "elasticsearch", redactor, attempt_failed_done=attempt_failed_done
    )
    kb_display_att = kb_pend_att if kb_pend_att is not None else (
        kb_pi.get("current") if isinstance(kb_pi.get("current"), dict) else None
    )
    # Include Kibana's plan steps when Kibana is upgrading or waiting on ES version.
    kb_steps: list[dict[str, Any]] = []
    if kb_display_att is not None:
        kb_ver = _plan_version(kb_display_att, "kibana")
        es_disp_ver = _plan_version(display_att, "elasticsearch")
        if kb_pend_att is not None or (kb_ver and kb_ver == es_disp_ver):
            kb_steps = build_plan_steps(
                kb_display_att,
                "kibana",
                redactor,
                attempt_failed_done=_attempt_has_error(kb_display_att) and kb_pend_att is None,
            )
    steps = es_steps + kb_steps

    # Previous, target and hopKind.
    previous_version: str | None = None
    target_version: str | None = None
    if pending_att is not None:
        previous_version = live_version
        target_version = pending_plan_ver
    elif kb_pending_active:
        # ES finished rolling to the new version while Kibana is still rolling to match it.
        prior = [v for v in healthy_versions if v and v != live_version]
        previous_version = prior[-1] if prior else None
        target_version = _plan_version(kb_pend_att, "kibana") or live_version
    elif failed_att_raw is not None:
        previous_version = last_healthy_ver or live_version
        target_version = _plan_version(failed_att_raw, "elasticsearch")
    else:
        prior = [v for v in healthy_versions if v and v != live_version]
        previous_version = prior[-1] if prior else None
        target_version = None

    hop_from = previous_version
    hop_to = target_version if (pending_att is not None or failed_att_raw is not None) else live_version
    hop_kind = classify_hop(hop_from, hop_to)

    # Rollback / stayed-on-previous-version semantics.
    es_instances_healthy = bool(es_instances) and all(i["running"] and i["healthy"] for i in es_instances)
    stayed_on_previous = False
    failed_attempt_obj: dict[str, Any] | None = None
    if failed_att_raw is not None:
        rolled_back = _attempt_rolled_back(failed_att_raw, pending_present=pending_att is not None)
        prev_v = last_healthy_ver or live_version
        stayed_on_previous = bool(
            prev_v
            and live_version == prev_v
            and (es_instances_healthy or bool(es_info.get("healthy")) or rolled_back)
        )
        f_sid, f_label, f_err = _extract_attempt_error(failed_att_raw, redactor)
        failed_attempt_obj = {
            "attemptId": str(failed_att_raw.get("plan_attempt_id")) if failed_att_raw.get("plan_attempt_id") else None,
            "targetVersion": _plan_version(failed_att_raw, "elasticsearch"),
            "failedStepId": f_sid,
            "failedStepLabel": f_label,
            "error": f_err,
            "startedAt": normalize_iso(failed_att_raw.get("attempt_start_time")),
            "endedAt": normalize_iso(failed_att_raw.get("attempt_end_time")),
            "rolledBack": rolled_back,
            "stayedOnPreviousVersion": stayed_on_previous,
            "previousVersion": prev_v,
        }

    if failed_attempt_obj is not None:
        plan_status = "rolled-back" if failed_attempt_obj["rolledBack"] else "failed"
    elif pending_active:
        plan_status = "running"
    elif display_att is not None:
        plan_status = "succeeded"
    else:
        plan_status = "idle"

    # Zone count (1..3).
    zone_count = (
        _plan_zone_count(pending_att)
        or _plan_zone_count(current_att)
        or (len({i["zone"] for i in es_instances}) if es_instances else 1)
    )
    zone_count = max(1, min(3, int(zone_count)))
    zones = build_zones(es_instances + kb_instances, zone_count)

    es_status = str(es_info.get("status")) if es_info.get("status") else None
    es_healthy = bool(
        es_instances_healthy
        if (es_instances and failed_attempt_obj is not None)
        else (es_info.get("healthy") and es_pi.get("healthy", True))
    )
    overall_healthy = bool(dep.get("healthy")) if dep.get("healthy") is not None else es_healthy
    if failed_attempt_obj is not None and es_instances_healthy:
        # Cluster data-plane stayed healthy on the previous version even though the plan attempt failed.
        es_healthy = True

    phase = _derive_phase(
        has_deployment=True,
        es_status=es_status,
        es_healthy=es_healthy,
        pending_active=pending_active,
        failed_attempt=failed_attempt_obj,
        steps=steps,
        es_instances=es_instances,
    )

    started_iso = normalize_iso((display_att or {}).get("attempt_start_time"))
    ended_iso = (
        None
        if pending_active
        else normalize_iso((display_att or {}).get("attempt_end_time"))
    )
    elapsed_seconds: float | None = None
    start_dt = _parse_dt((display_att or {}).get("attempt_start_time"))
    if start_dt is not None:
        end_dt = None if pending_active else _parse_dt((display_att or {}).get("attempt_end_time"))
        ref_dt = end_dt or now_dt
        elapsed_seconds = round(max(0.0, (ref_dt - start_dt).total_seconds()), 1)

    es_endpoint = sanitize_endpoint(((es_info.get("metadata") or {}).get("service_url")) or ((es_info.get("metadata") or {}).get("endpoint")))
    es_summary: dict[str, Any] = {
        "refId": str(es_res.get("ref_id") or "main-elasticsearch"),
        "status": es_status,
        "healthy": es_healthy,
        "currentVersion": live_version,
        "targetVersion": pending_plan_ver,
        "zoneCount": zone_count,
        "instances": es_instances,
        "masterInstance": master_name,
        "endpoint": es_endpoint,
    }

    kb_summary: dict[str, Any] | None = None
    kb_live_ver: str | None = None
    kb_target_ver: str | None = None
    if kb_res is not None:
        kb_cur_att = kb_pi.get("current") if isinstance(kb_pi.get("current"), dict) else None
        kb_pend_att = kb_pi.get("pending") if isinstance(kb_pi.get("pending"), dict) else None
        kb_inst_vers = [i["version"] for i in kb_instances if i.get("version")]
        kb_live_ver = _plan_version(kb_cur_att, "kibana") or (kb_inst_vers[0] if kb_inst_vers else None)
        kb_target_ver = _plan_version(kb_pend_att, "kibana")
        kb_zc = _plan_zone_count(kb_pend_att) or _plan_zone_count(kb_cur_att) or max(1, min(3, len({i["zone"] for i in kb_instances}) or 1))
        kb_endpoint = sanitize_endpoint(((kb_info.get("metadata") or {}).get("service_url")) or ((kb_info.get("metadata") or {}).get("endpoint")))
        kb_summary = {
            "refId": str(kb_res.get("ref_id") or "main-kibana"),
            "status": str(kb_info.get("status")) if kb_info.get("status") else None,
            "healthy": bool(kb_info.get("healthy")) and bool(kb_pi.get("healthy", True)),
            "currentVersion": kb_live_ver,
            "targetVersion": kb_target_ver,
            "zoneCount": kb_zc,
            "instances": kb_instances,
            "endpoint": kb_endpoint,
        }

    out: dict[str, Any] = {
        "deploymentId": str(dep.get("id")) if dep.get("id") else None,
        "deploymentName": str(dep.get("name")) if dep.get("name") else None,
        "region": str(es_res.get("region") or "ece-region"),
        "status": es_status,
        "healthy": bool(overall_healthy and failed_attempt_obj is None),
        "degraded": degraded,
        "error": safe_error,
        "currentVersion": live_version,
        "targetVersion": target_version,
        "previousVersion": previous_version,
        "kibanaVersion": kb_live_ver,
        "kibanaTargetVersion": kb_target_ver,
        "hopKind": hop_kind,
        "phase": phase,
        "planAttemptId": str((display_att or {}).get("plan_attempt_id")) if (display_att or {}).get("plan_attempt_id") else None,
        "planStatus": plan_status,
        "stayedOnPreviousVersion": stayed_on_previous,
        "failedAttempt": failed_attempt_obj,
        "startedAt": started_iso,
        "endedAt": ended_iso,
        "elapsedSeconds": elapsed_seconds,
        "zoneCount": zone_count,
        "zones": zones,
        "elasticsearch": es_summary,
        "kibana": kb_summary,
        "steps": steps,
        "history": history_summaries,
    }
    if traffic is not None:
        out["traffic"] = traffic
    if source_label:
        out["source"] = source_label
    return redactor.deep(out)


# ── Stateful poller wired into flow_collect.Collector ───────────────────────


class EceCollector:
    """Polls ECE (or an offline fake) for the newest in-scope `eck-flow-*` deployment."""

    def __init__(
        self,
        *,
        ece_url: str | None,
        ece_user: str | None,
        ece_password: str | None,
        deployment_selector: str | None,
        state_dir: Path | None,
        redactor: _RedactorLike,
        http_timeout: float = 4.0,
        fake_source: Any = None,
    ) -> None:
        self.ece_url = (ece_url or "").strip() or None
        self.ece_user = (ece_user or "").strip() or None
        self.ece_password = ece_password or None
        self.deployment_selector = (deployment_selector or "").strip() or None
        self.state_dir = state_dir
        self.redactor = redactor
        self.http_timeout = http_timeout
        self.fake_source = fake_source
        self._client = (
            EceApiClient(self.ece_url, self.ece_user, self.ece_password, self.redactor, timeout=http_timeout)
            if self.ece_url
            else None
        )
        self._register_local_secrets()
        self.last_good_dep: dict[str, Any] | None = None
        self.last_degraded_state: dict[str, Any] | None = None

    @property
    def configured(self) -> bool:
        return self.fake_source is not None or bool(self.ece_url and self.ece_user and self.ece_password)

    def _register_local_secrets(self) -> None:
        if self.ece_password:
            self.redactor.add(self.ece_password)
        if self.state_dir is not None:
            for fname in ("elastic_password",):
                try:
                    secret = (self.state_dir / fname).read_text(encoding="utf-8", errors="ignore").strip()
                except OSError:
                    secret = ""
                if secret:
                    self.redactor.add(secret)

    def _get_json(self, path: str) -> Any:
        self._register_local_secrets()
        if self.fake_source is not None:
            return scrub_raw_payload(self.fake_source.get_json(path))
        if self._client is None or not (self.ece_user and self.ece_password):
            raise EceCollectError("ece: ECE_URL, ECE_USER and ECE_PASSWORD are required")
        return self._client.get_json(path)

    @property
    def source_label(self) -> str:
        return "synthetic (fake ECE)" if self.fake_source is not None else "live ECE"

    def empty_state(self, *, degraded: bool = False, error: str | None = None) -> dict[str, Any]:
        return build_ece_state(
            None,
            self.redactor,
            degraded=degraded,
            error=error,
            traffic=read_traffic(self.state_dir),
            source_label=self.source_label,
        )

    def _select_live_detail(self, *, include_stopped: bool) -> dict[str, Any] | None:
        listing = self._get_json("/api/v1/deployments?show_metadata=true")
        deployments = (
            listing.get("deployments")
            if isinstance(listing, dict) and isinstance(listing.get("deployments"), list)
            else []
        )
        candidates = rank_deployments(deployments, self.deployment_selector)
        if not candidates:
            return None

        fallback_stopped: dict[str, Any] | None = None
        # Inspect newest candidates first; `/api/v1/deployments` list omits `info.status`,
        # so check detail to prefer non-stopped deployments unless stopped is allowed.
        for summary in candidates[:6]:
            dep_id = str(summary.get("id") or "").strip()
            if not dep_id:
                continue
            try:
                detail = self._get_json(
                    f"/api/v1/deployments/{dep_id}?show_plan_logs=true&show_plans=true&show_plan_history=true&show_metadata=true"
                )
            except EceCollectError as exc:
                if "HTTP 404" in str(exc):
                    continue
                raise
            if not isinstance(detail, dict) or not is_in_scope_deployment(detail):
                continue
            if _deployment_status(detail) not in ("stopped", "stopping"):
                return detail
            if fallback_stopped is None:
                fallback_stopped = detail

        if include_stopped or self.deployment_selector:
            return fallback_stopped
        return None

    def probe(self, *, force_ece: bool = False) -> tuple[bool, dict[str, Any] | None, list[str]]:
        """Check whether an active `eck-flow-*` deployment exists on ECE.

        Returns `(live, degraded_or_initial_state, errors)`. Never raises.
        """
        if not self.configured:
            if force_ece:
                msg = "ece: ECE_URL, ECE_USER and ECE_PASSWORD are not configured"
                state = self.empty_state(degraded=True, error=msg)
                self.last_degraded_state = state
                return True, state, [msg]
            self.last_degraded_state = None
            return False, None, []

        try:
            detail = self._select_live_detail(include_stopped=force_ece or bool(self.deployment_selector))
        except EceCollectError as exc:
            err = _short(self.redactor.text(str(exc)), 200)
            state = build_ece_state(
                self.last_good_dep,
                self.redactor,
                degraded=True,
                error=err,
                traffic=read_traffic(self.state_dir),
                source_label=self.source_label,
            )
            self.last_degraded_state = state
            return force_ece, state, [err]
        except Exception as exc:  # noqa: BLE001
            err = _short(self.redactor.text(f"ece: {type(exc).__name__}: {exc}"), 200)
            state = build_ece_state(
                self.last_good_dep,
                self.redactor,
                degraded=True,
                error=err,
                traffic=read_traffic(self.state_dir),
                source_label=self.source_label,
            )
            self.last_degraded_state = state
            return force_ece, state, [err]

        self.last_degraded_state = None
        if detail is None:
            if force_ece:
                return True, self.empty_state(), []
            return False, None, []
        self.last_good_dep = detail
        return True, None, []

    def collect(self, *, include_stopped: bool = False) -> tuple[dict[str, Any], list[str]]:
        """Poll the selected `eck-flow-*` deployment and return `(EceState, errors)`."""
        traffic = read_traffic(self.state_dir)
        src_lbl = self.source_label
        if not self.configured:
            msg = "ece: ECE_URL, ECE_USER and ECE_PASSWORD are not configured"
            state = build_ece_state(None, self.redactor, degraded=True, error=msg, traffic=traffic, source_label=src_lbl)
            self.last_degraded_state = state
            return state, [msg]

        try:
            detail = self._select_live_detail(include_stopped=include_stopped or bool(self.deployment_selector))
            if detail is None:
                self.last_good_dep = None
                self.last_degraded_state = None
                return build_ece_state(None, self.redactor, traffic=traffic, source_label=src_lbl), []

            self.last_good_dep = detail
            self.last_degraded_state = None
            return build_ece_state(detail, self.redactor, traffic=traffic, source_label=src_lbl), []
        except EceCollectError as exc:
            err = _short(self.redactor.text(str(exc)), 200)
            state = build_ece_state(
                self.last_good_dep,
                self.redactor,
                degraded=True,
                error=err,
                traffic=traffic,
                source_label=src_lbl,
            )
            self.last_degraded_state = state
            return state, [err]
        except Exception as exc:  # noqa: BLE001
            err = _short(self.redactor.text(f"ece: {type(exc).__name__}: {exc}"), 200)
            state = build_ece_state(
                self.last_good_dep,
                self.redactor,
                degraded=True,
                error=err,
                traffic=traffic,
                source_label=src_lbl,
            )
            self.last_degraded_state = state
            return state, [err]
