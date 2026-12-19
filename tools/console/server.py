#!/usr/bin/env python3
"""Zero-dependency local web console for the ECK GitOps demo."""

from __future__ import annotations

import argparse
from collections import OrderedDict
from datetime import datetime, timezone
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import queue
import re
import signal
import socket
import subprocess
import sys
import threading
import time
from typing import Any
from urllib.parse import urlparse

_SCRIPTS_DIR = Path(__file__).resolve().parents[2] / "scripts"
if str(_SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(_SCRIPTS_DIR))

import version_catalog  # noqa: E402


class ValidationError(ValueError):
    """Raised when a target, parameter, or request fails allowlist checks."""


class JobConflictError(RuntimeError):
    """Raised when attempting to start a job while another job is active."""


TARGET_SPECS: OrderedDict[str, dict[str, Any]] = OrderedDict(
    [
        ("up", {"group": "lifecycle", "label": "Bootstrap (up)", "confirm": False, "params": ()}),
        ("creds", {"group": "lifecycle", "label": "Credentials", "confirm": False, "params": ()}),
        ("status", {"group": "lifecycle", "label": "Status", "confirm": False, "params": ()}),
        ("gate0", {"group": "lifecycle", "label": "Gate 0", "confirm": False, "params": ("CLUSTER", "RUN_ID")}),
        (
            "upgrade",
            {
                "group": "upgrade",
                "label": "Upgrade",
                "confirm": False,
                "params": ("CLUSTER", "TARGET_VERSION", "RUN_ID"),
            },
        ),
        (
            "patch",
            {
                "group": "upgrade",
                "label": "Patch Upgrade",
                "confirm": False,
                "params": ("CLUSTER", "TARGET_VERSION", "RUN_ID"),
            },
        ),
        (
            "upgrade-gated",
            {
                "group": "upgrade",
                "label": "Gated Upgrade",
                "confirm": False,
                "params": ("CLUSTER", "TARGET_VERSION", "RUN_ID", "GATED_YES"),
            },
        ),
        (
            "scenario-happy",
            {
                "group": "scenario",
                "label": "Scenario 1: Happy",
                "confirm": False,
                "params": ("RUN_ID",),
            },
        ),
        (
            "scenario-bad-tag",
            {
                "group": "scenario",
                "label": "Scenario 2: Bad Tag",
                "confirm": False,
                "params": ("RUN_ID",),
            },
        ),
        (
            "scenario-mid-upgrade-fail",
            {
                "group": "scenario",
                "label": "Scenario 3: Mid-Upgrade Fail",
                "confirm": False,
                "params": ("RUN_ID",),
            },
        ),
        (
            "scenario-restore-rollback",
            {
                "group": "scenario",
                "label": "Scenario 4: Restore Rollback",
                "confirm": False,
                "params": ("RUN_ID",),
            },
        ),
        (
            "scenario-kibana-fail",
            {
                "group": "scenario",
                "label": "Scenario 5: Kibana Fail",
                "confirm": False,
                "params": ("RUN_ID",),
            },
        ),
        (
            "traffic-peak",
            {"group": "traffic", "label": "Traffic: Peak", "confirm": False, "params": ()},
        ),
        (
            "traffic-offpeak",
            {"group": "traffic", "label": "Traffic: Off-Peak", "confirm": False, "params": ()},
        ),
        (
            "traffic-pause",
            {"group": "traffic", "label": "Traffic: Pause", "confirm": False, "params": ()},
        ),
        (
            "evidence",
            {"group": "evidence", "label": "Collect Evidence", "confirm": False, "params": ("RUN_ID",)},
        ),
        (
            "publish-sample",
            {"group": "evidence", "label": "Publish Sample", "confirm": False, "params": ("RUN_ID",)},
        ),
        (
            "teardown",
            {"group": "lifecycle", "label": "Teardown", "confirm": True, "params": ()},
        ),
    ]
)

ALLOWED_TARGETS: frozenset[str] = frozenset(TARGET_SPECS.keys())
ALLOWED_CLUSTERS: tuple[str, ...] = version_catalog.VALID_CLUSTERS
ALLOWED_CLUSTERS_SET: frozenset[str] = frozenset(ALLOWED_CLUSTERS)


def load_version_catalog(repo_root: Path | None = None) -> version_catalog.VersionCatalog:
    """Load config/versions.yaml from repo_root, falling back to this repository's catalog."""
    if repo_root is not None:
        candidate = repo_root / "config" / "versions.yaml"
        if candidate.is_file():
            return version_catalog.load_catalog(candidate)
    return version_catalog.load_catalog()


DEFAULT_CATALOG = load_version_catalog()
ALLOWED_TARGET_VERSIONS: tuple[str, ...] = DEFAULT_CATALOG.versions
ALLOWED_TARGET_VERSIONS_SET: frozenset[str] = DEFAULT_CATALOG.version_set
ALLOWED_GATED_YES: frozenset[str] = frozenset({"0", "1"})
RUN_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$")
HOST_HEADER_RE = re.compile(r"^(localhost|127\.0\.0\.1|\[::1\])(?::(\d{1,5}))?$", re.IGNORECASE)
JOB_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")

SECRET_LINE_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"\bghp_[a-zA-Z0-9_]{16,}\b"), "[REDACTED_TOKEN]"),
    (re.compile(r"\bghs_[a-zA-Z0-9_]{16,}\b"), "[REDACTED_TOKEN]"),
    (re.compile(r"\bglpat-[a-zA-Z0-9_-]{16,}\b"), "[REDACTED_TOKEN]"),
    (re.compile(r"\bBearer\s+[a-zA-Z0-9_\-\.]{16,}\b", re.IGNORECASE), "Bearer [REDACTED_TOKEN]"),
    (re.compile(r"\bApiKey\s+[a-zA-Z0-9_\-+/=]{16,}", re.IGNORECASE), "ApiKey [REDACTED_TOKEN]"),
    (re.compile(r"(https?://)[^/\s:@]+:[^/\s@]+@"), r"\1[REDACTED_AUTH]@"),
    (re.compile(r"(-u\s+[a-zA-Z0-9_.-]+:)[^\s\n\r]+"), r"\1[REDACTED_PASSWORD]"),
    (
        re.compile(
            r'(?i)("(?:password|pass|pwd|secret|secret_key|elastic_pass|admin_pass|token)"\s*:\s*)"[^"]+"'
        ),
        r'\1"[REDACTED]"',
    ),
    (
        re.compile(
            r"(?i)\b((?:password|pass|secret_key|elastic_pass|admin_password|gitea_admin_password|minio_secret_key)\s*[:=]\s*)[\"']?(?!\[REDACTED)[^\"'\s\n\r]+[\"']?"
        ),
        r"\1[REDACTED]",
    ),
    (re.compile(r"\bminioadmin\b"), "[REDACTED]"),
)

URL_RE = re.compile(r"https?://[^\s)\"'>]+")


def is_local_host_header(host: str | None) -> bool:
    """Return True only when the HTTP Host header targets loopback."""
    if not host or not isinstance(host, str):
        return False
    m = HOST_HEADER_RE.fullmatch(host.strip())
    if not m:
        return False
    port_str = m.group(2)
    if port_str is not None:
        port = int(port_str)
        if port < 1 or port > 65535:
            return False
    return True


def is_local_origin(origin: str | None) -> bool:
    """Reject browser Origin/Referer headers from non-local hosts."""
    if not origin:
        return True
    try:
        parsed = urlparse(origin.strip())
    except Exception:
        return False
    if parsed.scheme not in ("http", "https"):
        return False
    return (parsed.hostname or "").lower() in ("localhost", "127.0.0.1", "::1")


def is_allowed_fetch_site(sec_fetch_site: str | None) -> bool:
    """Reject cross-site browser Fetch Metadata headers on state-changing requests."""
    if not sec_fetch_site:
        return True
    return sec_fetch_site.strip().lower() in ("same-origin", "same-site", "none")


def validate_job_request(
    target: Any,
    params: Any = None,
    *,
    catalog: version_catalog.VersionCatalog | None = None,
    current_version: str | None = None,
) -> tuple[str, dict[str, str]]:
    """Validate target and parameters strictly against allowlists and catalog rules."""
    if not isinstance(target, str) or target not in ALLOWED_TARGETS:
        raise ValidationError(f"Target not in allowlist: {target!r}")

    if params is None:
        raw_params: dict[str, Any] = {}
    elif isinstance(params, dict):
        raw_params = params
    else:
        raise ValidationError("params must be an object")

    cat = catalog or load_version_catalog()
    allowed_keys = set(TARGET_SPECS[target]["params"])
    validated: dict[str, str] = {}

    for key, val in raw_params.items():
        if val is None or val == "":
            continue
        if not isinstance(key, str) or key not in allowed_keys:
            raise ValidationError(f"Parameter {key!r} is not allowed for target {target!r}")
        if not isinstance(val, str):
            raise ValidationError(f"Parameter {key!r} must be a string")

        if key == "CLUSTER":
            if val not in ALLOWED_CLUSTERS_SET:
                raise ValidationError(
                    f"CLUSTER {val!r} is not in allowlist ({', '.join(ALLOWED_CLUSTERS)})"
                )
            validated[key] = val
        elif key == "TARGET_VERSION":
            if val not in cat.version_set:
                raise ValidationError(
                    f"TARGET_VERSION {val!r} is not in config/versions.yaml ({', '.join(cat.versions)})"
                )
            validated[key] = val
        elif key == "RUN_ID":
            if not RUN_ID_RE.fullmatch(val) or "main" in val.lower():
                raise ValidationError(f"Invalid RUN_ID: {val!r}")
            validated[key] = val
        elif key == "GATED_YES":
            if val not in ALLOWED_GATED_YES:
                raise ValidationError(f"Invalid GATED_YES: {val!r}")
            validated[key] = val
        else:
            raise ValidationError(f"Unhandled parameter {key!r}")

    if "TARGET_VERSION" in validated and current_version:
        try:
            version_catalog.parse_semver(current_version)
        except ValueError:
            current_version = None
        if current_version:
            mode = "patch" if target == "patch" else "upgrade"
            ok, _move_type, msg = version_catalog.classify_upgrade(
                current_version, validated["TARGET_VERSION"], cat, mode=mode
            )
            if not ok:
                sugg = version_catalog.format_suggestions(current_version, cat, mode=mode)
                raise ValidationError(f"{msg} {sugg}")

    return target, validated


def build_make_command(target: str, validated_params: dict[str, str]) -> list[str]:
    """Build an execve-safe argv list for make (never shell-interpolated)."""
    argv = ["make", "--no-print-directory", target]
    if "CLUSTER" in validated_params:
        argv.append(f"CLUSTER={validated_params['CLUSTER']}")
    if "TARGET_VERSION" in validated_params:
        ver = validated_params["TARGET_VERSION"]
        if target == "patch":
            argv.append(f"PATCH_VERSION={ver}")
        argv.append(f"ES_VERSION_TO={ver}")
        argv.append(f"TARGET_VERSION={ver}")
    if "RUN_ID" in validated_params:
        argv.append(f"RUN_ID={validated_params['RUN_ID']}")
    if target == "upgrade-gated":
        gated_yes = validated_params.get("GATED_YES", "1")
        argv.append(f"GATED_YES={gated_yes}")
    return argv


def build_catalog_payload(
    repo_root: Path,
    status_payload: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Return version catalog metadata and valid next targets for each cluster."""
    cat = load_version_catalog(repo_root)
    clusters_status = (status_payload or {}).get("clusters") or {}
    valid_by_cluster: dict[str, dict[str, Any]] = {}

    for cname in ALLOWED_CLUSTERS:
        entry = clusters_status.get(cname) if isinstance(clusters_status, dict) else None
        if entry is None and cname == "es01":
            entry = (status_payload or {}).get("elasticsearch")
        cur_ver = ""
        if isinstance(entry, dict):
            raw_v = str(entry.get("version") or "").strip()
            try:
                version_catalog.parse_semver(raw_v)
                cur_ver = raw_v
            except ValueError:
                cur_ver = ""
        if not cur_ver:
            values_path = repo_root / "charts" / "eck-stack" / "values.yaml"
            if values_path.is_file():
                try:
                    v = version_catalog.read_values_version(values_path, cname)
                    version_catalog.parse_semver(v)
                    cur_ver = v
                except Exception:
                    cur_ver = ""
        if not cur_ver:
            cur_ver = cat.baseline

        valid_by_cluster[cname] = {
            "current_version": cur_ver,
            "targets": version_catalog.valid_targets(cur_ver, cat, mode="upgrade"),
            "patch_targets": version_catalog.valid_targets(cur_ver, cat, mode="patch"),
        }

    return {
        "baseline": cat.baseline,
        "latest_8_19": cat.latest_8_19,
        "versions": list(cat.versions),
        "clusters": list(ALLOWED_CLUSTERS),
        "valid_targets_by_cluster": valid_by_cluster,
    }


def _read_env_values(path: Path, keys: set[str]) -> list[str]:
    found: list[str] = []
    if not path.is_file():
        return found
    try:
        for raw_line in path.read_text(encoding="utf-8", errors="ignore").splitlines():
            line = raw_line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            k = k.strip()
            v = v.strip().strip("\"'")
            if k in keys and len(v) >= 4 and not v.startswith("replace-with-"):
                found.append(v)
    except OSError:
        pass
    return found


def parse_access_text(text: str) -> list[dict[str, str | None]]:
    """Parse generated/access.txt or `make creds` text into structured UI items."""
    items: list[dict[str, str | None]] = []
    current: dict[str, str | None] | None = None

    def flush_current() -> None:
        nonlocal current
        if current is not None:
            items.append(current)
            current = None

    for raw_line in text.splitlines():
        if not raw_line.strip():
            flush_current()
            continue
        stripped = raw_line.strip()
        if stripped.startswith("#"):
            continue

        is_indented = raw_line[0].isspace()

        # Fixed-width table emitted by scripts/access.sh.
        columns = re.split(r"\s{2,}", stripped)
        if (
            len(columns) >= 4
            and columns[0] != "SERVICE"
            and URL_RE.fullmatch(columns[1])
        ):
            username = columns[2] if columns[2] != "-" else None
            secret = columns[3] if columns[3] != "-" else None
            items.append(
                {
                    "label": columns[0],
                    "url": columns[1],
                    "username": username,
                    "secret": secret,
                    "note": None,
                }
            )
            continue
        if columns and (columns[0] == "SERVICE" or set(columns[0]) == {"-"}):
            continue

        # Env-style KEY=VALUE lines
        if "=" in stripped and ":" not in stripped.split("=", 1)[0]:
            k, v = stripped.split("=", 1)
            k = k.strip()
            v = v.strip().strip("\"'")
            upper_k = k.upper()
            is_secret = any(s in upper_k for s in ("PASS", "SECRET", "TOKEN"))
            url_m = URL_RE.search(v)
            items.append(
                {
                    "label": k,
                    "url": url_m.group(0) if url_m else None,
                    "username": v if "USER" in upper_k else None,
                    "secret": v if is_secret else None,
                    "note": None if (url_m or is_secret or "USER" in upper_k) else v,
                }
            )
            continue

        if ":" in stripped:
            key, val = stripped.split(":", 1)
            key = key.strip()
            val = val.strip()
            lower_k = key.lower()

            if is_indented and current is not None:
                if lower_k in ("url", "endpoint", "host"):
                    url_m = URL_RE.search(val)
                    current["url"] = url_m.group(0) if url_m else val
                    continue
                if lower_k in ("user", "username", "login"):
                    current["username"] = val
                    continue
                if any(s in lower_k for s in ("password", "pass", "secret", "token")):
                    current["secret"] = val
                    continue

            flush_current()
            if lower_k == "service":
                current = {"label": val, "url": None, "username": None, "secret": None, "note": None}
                continue

            url_m = URL_RE.search(val)
            url = url_m.group(0) if url_m else None
            username = None
            secret = None
            note = val

            user_m = re.search(r"(?i)\b(?:user|username)\s*[:=]\s*([^\s,)]+)", val)
            if user_m:
                username = user_m.group(1)
            pass_m = re.search(r"(?i)\b(?:password|pass|secret|token)\s*[:=]\s*([^\s,)]+)", val)
            if pass_m:
                secret = pass_m.group(1)
            elif any(s in lower_k for s in ("password", "pass", "secret", "token")) and val and not url:
                secret = val
                note = None
            elif url:
                remainder = URL_RE.sub("", val).strip(" ()")
                note = remainder or None

            if secret:
                note = re.sub(
                    r"(?i)\b(?:password|pass|secret|token)\s*[:=]\s*[^\s,)]+",
                    "",
                    note or "",
                ).strip(" ,()") or None

            items.append(
                {
                    "label": key,
                    "url": url,
                    "username": username,
                    "secret": secret,
                    "note": note,
                }
            )

    flush_current()
    return items


def collect_known_secrets(repo_root: Path) -> list[str]:
    """Collect active local secrets so job logs never expose them."""
    secrets: set[str] = set()
    gen = repo_root / "generated"

    for fname in ("es_pass", "es02_pass", "search_demo_es_password"):
        p = gen / fname
        if p.is_file():
            try:
                val = p.read_text(encoding="utf-8", errors="ignore").strip()
                if len(val) >= 4:
                    secrets.add(val)
            except OSError:
                pass

    for val in _read_env_values(gen / "gitea.env", {"GITEA_ADMIN_PASSWORD"}):
        secrets.add(val)

    for val in _read_env_values(
        repo_root / ".env", {"GITHUB_TOKEN", "MINIO_SECRET_KEY", "MINIO_ACCESS_KEY"}
    ):
        secrets.add(val)

    access_file = gen / "access.txt"
    if access_file.is_file():
        try:
            for item in parse_access_text(access_file.read_text(encoding="utf-8", errors="ignore")):
                sec = item.get("secret")
                if sec and len(sec) >= 4:
                    secrets.add(sec)
        except OSError:
            pass

    return sorted(secrets, key=len, reverse=True)


def redact_log_line(line: str, extra_secrets: list[str] | tuple[str, ...] = ()) -> str:
    """Scrub passwords, tokens, and known secrets from a single log line."""
    out = line
    for secret in extra_secrets:
        if secret and len(secret) >= 4 and secret in out:
            out = out.replace(secret, "[REDACTED]")
    for pat, repl in SECRET_LINE_PATTERNS:
        out = pat.sub(repl, out)
    return out


def gather_access_info(repo_root: Path, *, reveal: bool = False) -> dict[str, Any]:
    """Return access URLs and credentials for the Access panel only."""
    access_file = repo_root / "generated" / "access.txt"
    source = "generated/access.txt"
    raw_text = ""
    error_msg: str | None = None

    if access_file.is_file():
        try:
            raw_text = access_file.read_text(encoding="utf-8", errors="ignore")
            items = parse_access_text(raw_text)
        except OSError as exc:
            items = []
            error_msg = f"Unable to read {source}: {exc}"
    else:
        source = "make creds"
        try:
            res = subprocess.run(
                ["make", "--no-print-directory", "creds"],
                cwd=str(repo_root),
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=5,
                shell=False,
            )
            raw_text = res.stdout or ""
            if res.returncode != 0 and not raw_text.strip():
                err_detail = (res.stderr or "").strip() or f"exit code {res.returncode}"
                error_msg = f"make creds failed: {err_detail}"
        except subprocess.TimeoutExpired:
            raw_text = ""
            error_msg = "Timed out running make creds (cluster may be unreachable)"
        except Exception as exc:  # noqa: BLE001
            raw_text = ""
            error_msg = f"Error running make creds: {exc}"
        items = parse_access_text(raw_text)

        # Supplement with local generated credential files when access.txt is not yet present.
        es_pass_file = repo_root / "generated" / "es_pass"
        if es_pass_file.is_file():
            try:
                es_pass = es_pass_file.read_text(encoding="utf-8", errors="ignore").strip()
                if es_pass:
                    items.append(
                        {
                            "label": "Elastic Superuser",
                            "url": None,
                            "username": "elastic",
                            "secret": es_pass,
                            "note": "from generated/es_pass",
                        }
                    )
            except OSError:
                pass

        gitea_env = repo_root / "generated" / "gitea.env"
        if gitea_env.is_file():
            try:
                kv: dict[str, str] = {}
                for line in gitea_env.read_text(encoding="utf-8", errors="ignore").splitlines():
                    if "=" in line and not line.strip().startswith("#"):
                        k, v = line.split("=", 1)
                        kv[k.strip()] = v.strip().strip("\"'")
                if kv.get("GITEA_ADMIN_PASSWORD"):
                    items.append(
                        {
                            "label": "Gitea Admin Credentials",
                            "url": kv.get("GITEA_URL"),
                            "username": kv.get("GITEA_ADMIN_USER", "gitea_admin"),
                            "secret": kv["GITEA_ADMIN_PASSWORD"],
                            "note": "from generated/gitea.env",
                        }
                    )
            except OSError:
                pass

    out_items: list[dict[str, Any]] = []
    for item in items:
        entry = dict(item)
        raw_secret = entry.get("secret")
        if raw_secret in ("<not found>", "-"):
            entry["secret"] = None
            entry["note"] = entry.get("note") or "credential not available (cluster offline)"
            raw_secret = None
        has_secret = bool(raw_secret)
        entry["has_secret"] = has_secret
        if has_secret and not reveal:
            entry["secret"] = "••••••••••••"
            entry["masked"] = True
        else:
            entry["masked"] = False
        out_items.append(entry)

    payload: dict[str, Any] = {"source": source, "revealed": reveal, "items": out_items}
    if error_msg:
        payload["error"] = error_msg
    return payload


class JobManager:
    """Runs one allowlisted make job at a time, streams SSE logs, and persists history."""

    MAX_HISTORY = 50

    def __init__(self, repo_root: Path, state_dir: Path | None = None) -> None:
        self.repo_root = repo_root
        self.state_dir = state_dir or (repo_root / "generated" / "console")
        self.state_dir.mkdir(parents=True, exist_ok=True)
        self.jobs_file = self.state_dir / "jobs.json"

        self._lock = threading.Lock()
        self._seq_counter = 0
        self._current_job_id: str | None = None
        self._current_proc: subprocess.Popen[str] | None = None
        self._subscribers: dict[str, list[queue.Queue[tuple[str, dict[str, Any]]]]] = {}
        self._active_lines: dict[str, list[str]] = {}
        self._jobs: list[dict[str, Any]] = self._load_jobs()

    def _load_jobs(self) -> list[dict[str, Any]]:
        if not self.jobs_file.is_file():
            return []
        try:
            data = json.loads(self.jobs_file.read_text(encoding="utf-8"))
            if not isinstance(data, list):
                return []
        except Exception:
            return []

        changed = False
        now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        for job in data:
            if isinstance(job, dict) and job.get("status") == "running":
                job["status"] = "failed"
                job["exit_code"] = -1
                job["finished_at"] = now
                changed = True
        if changed:
            self._write_jobs_unlocked(data)
        return data

    def _ensure_state_dir(self) -> None:
        self.state_dir.mkdir(parents=True, exist_ok=True)

    def _write_jobs_unlocked(self, jobs: list[dict[str, Any]]) -> None:
        self._ensure_state_dir()
        tmp = self.jobs_file.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(jobs[: self.MAX_HISTORY], indent=2) + "\n", encoding="utf-8")
        os.replace(tmp, self.jobs_file)

    def _log_path(self, job_id: str) -> Path:
        if not JOB_ID_RE.fullmatch(job_id):
            raise ValidationError(f"Invalid job id: {job_id!r}")
        return self.state_dir / f"{job_id}.log"

    def list_jobs(self) -> dict[str, Any]:
        with self._lock:
            return {
                "running_job_id": self._current_job_id,
                "jobs": [dict(j) for j in self._jobs],
            }

    def get_job(self, job_id: str) -> dict[str, Any] | None:
        if not JOB_ID_RE.fullmatch(job_id):
            return None
        with self._lock:
            for job in self._jobs:
                if job["id"] == job_id:
                    return dict(job)
        return None

    def start_job(
        self,
        target: Any,
        params: Any = None,
        argv_override: list[str] | None = None,
        *,
        current_version: str | None = None,
    ) -> dict[str, Any]:
        cat = load_version_catalog(self.repo_root)
        clean_target, clean_params = validate_job_request(
            target, params, catalog=cat, current_version=current_version
        )
        argv = argv_override if argv_override is not None else build_make_command(clean_target, clean_params)

        with self._lock:
            if self._current_job_id is not None:
                raise JobConflictError(f"Job {self._current_job_id} is already running")

            self._seq_counter += 1
            now_dt = datetime.now(timezone.utc)
            job_id = f"{now_dt.strftime('%Y%m%d-%H%M%S')}-{self._seq_counter:03d}"
            job: dict[str, Any] = {
                "id": job_id,
                "target": clean_target,
                "params": clean_params,
                "command": " ".join(argv),
                "status": "running",
                "exit_code": None,
                "started_at": now_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
                "finished_at": None,
                "duration_s": None,
            }

            self._ensure_state_dir()
            log_path = self._log_path(job_id)
            log_path.write_text("", encoding="utf-8")

            env = os.environ.copy()
            env.setdefault("TERM", "xterm-256color")

            proc = subprocess.Popen(
                argv,
                cwd=str(self.repo_root),
                env=env,
                shell=False,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                encoding="utf-8",
                errors="replace",
                bufsize=1,
                start_new_session=True,
            )

            self._current_job_id = job_id
            self._current_proc = proc
            self._subscribers[job_id] = []
            self._active_lines[job_id] = []
            self._jobs.insert(0, job)
            self._jobs = self._jobs[: self.MAX_HISTORY]
            try:
                self._write_jobs_unlocked(self._jobs)
            except OSError:
                pass

        t = threading.Thread(
            target=self._pump_process,
            args=(job_id, proc, time.monotonic()),
            daemon=True,
            name=f"job-{job_id}",
        )
        t.start()
        return dict(job)

    def _pump_process(self, job_id: str, proc: subprocess.Popen[str], start_mono: float) -> None:
        log_path = self._log_path(job_id)
        secrets = collect_known_secrets(self.repo_root)
        seq = 0
        try:
            self._ensure_state_dir()
            with log_path.open("a", encoding="utf-8") as log_fh:
                assert proc.stdout is not None
                for raw_line in proc.stdout:
                    seq += 1
                    clean_line = redact_log_line(raw_line, secrets)
                    log_fh.write(clean_line)
                    log_fh.flush()
                    self._broadcast(job_id, "log", {"seq": seq, "line": clean_line.rstrip("\n")})
        except Exception as exc:  # noqa: BLE001
            err_line = f"[console] error reading job output: {exc}\n"
            try:
                self._ensure_state_dir()
                with log_path.open("a", encoding="utf-8") as log_fh:
                    log_fh.write(err_line)
            except OSError:
                pass
            self._broadcast(job_id, "log", {"seq": seq + 1, "line": err_line.rstrip("\n")})
        finally:
            if proc.stdout is not None:
                try:
                    proc.stdout.close()
                except OSError:
                    pass
            rc = proc.wait()
            duration = round(time.monotonic() - start_mono, 2)
            finished_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            status = "succeeded" if rc == 0 else "failed"

            with self._lock:
                job_copy: dict[str, Any] = {}
                for job in self._jobs:
                    if job["id"] == job_id:
                        job["status"] = status
                        job["exit_code"] = rc
                        job["finished_at"] = finished_at
                        job["duration_s"] = duration
                        job_copy = dict(job)
                        break
                if self._current_job_id == job_id:
                    self._current_job_id = None
                    self._current_proc = None
                subs = list(self._subscribers.get(job_id, []))
                self._subscribers.pop(job_id, None)
                self._active_lines.pop(job_id, None)
                try:
                    self._write_jobs_unlocked(self._jobs)
                except OSError as exc:
                    sys.stderr.write(f"[console] warning: failed to persist jobs.json: {exc}\n")

            for q in subs:
                q.put(("done", job_copy))

    def _broadcast(self, job_id: str, event: str, data: dict[str, Any]) -> None:
        with self._lock:
            if event == "log" and job_id in self._active_lines:
                self._active_lines[job_id].append(str(data.get("line", "")))
            subs = list(self._subscribers.get(job_id, []))
            for q in subs:
                q.put((event, data))

    def cancel_running_job(self) -> dict[str, Any] | None:
        with self._lock:
            proc = self._current_proc
            job_id = self._current_job_id
        if proc is None or job_id is None:
            return None
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except OSError:
            pass
        return self.get_job(job_id)

    def subscribe(self, job_id: str) -> tuple[dict[str, Any] | None, list[str], queue.Queue[tuple[str, dict[str, Any]]] | None]:
        """Return (job_meta, existing_lines, live_queue_if_running)."""
        if not JOB_ID_RE.fullmatch(job_id):
            return None, [], None
        with self._lock:
            job_meta = None
            for job in self._jobs:
                if job["id"] == job_id:
                    job_meta = dict(job)
                    break
            if job_meta is None:
                return None, [], None

            if job_meta["status"] == "running" and job_id in self._subscribers:
                lines = list(self._active_lines.get(job_id, []))
                q: queue.Queue[tuple[str, dict[str, Any]]] = queue.Queue()
                self._subscribers[job_id].append(q)
                return job_meta, lines, q

            log_path = self._log_path(job_id)
            lines = []
            if log_path.is_file():
                try:
                    lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
                except OSError as exc:
                    lines = [f"[console] unable to read saved log: {exc}"]
            return job_meta, lines, None

    def unsubscribe(self, job_id: str, q: queue.Queue[tuple[str, dict[str, Any]]]) -> None:
        with self._lock:
            subs = self._subscribers.get(job_id)
            if subs and q in subs:
                subs.remove(q)


class StatusCache:
    """Runs tools/console/status.sh with short caching so multi-client polls stay light."""

    def __init__(self, repo_root: Path, ttl_seconds: float = 2.0, timeout_seconds: float = 8.0) -> None:
        self.status_script = repo_root / "tools" / "console" / "status.sh"
        self.repo_root = repo_root
        self.ttl_seconds = ttl_seconds
        self.timeout_seconds = timeout_seconds
        self._lock = threading.Lock()
        self._last_at = 0.0
        self._last_payload: dict[str, Any] | None = None

    def _error_payload(self, message: str) -> dict[str, Any]:
        cluster_name = os.environ.get("CLUSTER_NAME", "eck-gitops")
        return {
            "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "error": message,
            "cluster": {
                "name": cluster_name,
                "context": f"k3d-{cluster_name}",
                "reachable": False,
            },
            "elasticsearch": {
                "name": "es01",
                "health": "unreachable",
                "version": "unknown",
                "nodes": None,
                "node_versions": {},
                "has_kibana": True,
            },
            "es02": {
                "name": "es02",
                "health": "unreachable",
                "version": "unknown",
                "nodes": None,
                "node_versions": {},
                "has_kibana": False,
            },
            "clusters": {
                "es01": {
                    "name": "es01",
                    "health": "unreachable",
                    "version": "unknown",
                    "nodes": None,
                    "node_versions": {},
                    "has_kibana": True,
                },
                "es02": {
                    "name": "es02",
                    "health": "unreachable",
                    "version": "unknown",
                    "nodes": None,
                    "node_versions": {},
                    "has_kibana": False,
                },
            },
            "kibana": {
                "health": "unreachable",
                "version": "unknown",
            },
            "argocd": {
                "sync": "unreachable",
                "health": "unreachable",
                "target_revision": "unknown",
                "synced_revision": "",
            },
            "app": {
                "reachable": False,
                "traffic_mode": "unknown",
                "writes": None,
                "searches": None,
                "failures": None,
                "retried_ok": None,
                "p95_ms": None,
            },
        }

    def get(self, force: bool = False) -> dict[str, Any]:
        with self._lock:
            now = time.monotonic()
            if not force and self._last_payload is not None and (now - self._last_at) < self.ttl_seconds:
                return self._last_payload

            if not self.status_script.is_file():
                payload = self._error_payload(f"status script missing: {self.status_script}")
            else:
                try:
                    res = subprocess.run(
                        ["bash", str(self.status_script)],
                        cwd=str(self.repo_root),
                        stdin=subprocess.DEVNULL,
                        capture_output=True,
                        text=True,
                        timeout=self.timeout_seconds,
                        shell=False,
                    )
                    if res.returncode == 0 and res.stdout.strip():
                        parsed = json.loads(res.stdout)
                        if isinstance(parsed, dict):
                            payload = parsed
                        else:
                            payload = self._error_payload("status probe returned non-object JSON")
                    else:
                        detail = (res.stderr or res.stdout or f"exit code {res.returncode}").strip()
                        payload = self._error_payload(f"status probe failed: {detail}")
                except subprocess.TimeoutExpired:
                    payload = self._error_payload(
                        f"status probe timed out after {self.timeout_seconds:.0f}s (cluster may be unreachable)"
                    )
                except Exception as exc:  # noqa: BLE001
                    payload = self._error_payload(f"status probe error: {exc}")

            self._last_payload = payload
            self._last_at = time.monotonic()
            return payload


class ConsoleHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(
        self,
        server_address: tuple[str, int],
        handler_cls: type[BaseHTTPRequestHandler],
        *,
        repo_root: Path,
        job_manager: JobManager,
        status_cache: StatusCache,
        index_html: bytes,
    ) -> None:
        self.repo_root = repo_root
        self.job_manager = job_manager
        self.status_cache = status_cache
        self.index_html = index_html
        super().__init__(server_address, handler_cls)


class ConsoleHTTPServerV6(ConsoleHTTPServer):
    address_family = socket.AF_INET6

    def server_bind(self) -> None:
        if hasattr(socket, "IPV6_V6ONLY"):
            try:
                self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            except OSError:
                pass
        super().server_bind()


class DualStackConsoleServer:
    """Runs IPv4 (127.0.0.1) and IPv6 (::1) loopback HTTP servers together."""

    def __init__(
        self,
        ipv4_server: ConsoleHTTPServer,
        ipv6_server: ConsoleHTTPServerV6 | None = None,
    ) -> None:
        self._ipv4 = ipv4_server
        self._ipv6 = ipv6_server
        self._servers: list[ConsoleHTTPServer] = [ipv4_server]
        if ipv6_server is not None:
            self._servers.append(ipv6_server)
        self._extra_threads: list[threading.Thread] = []

    @property
    def server_address(self) -> tuple[str, int]:
        host, port = self._ipv4.server_address[:2]
        return (str(host), int(port))

    @property
    def addresses(self) -> list[tuple[str, int]]:
        return [(str(s.server_address[0]), int(s.server_address[1])) for s in self._servers]

    @property
    def job_manager(self) -> JobManager:
        return self._ipv4.job_manager

    @property
    def status_cache(self) -> StatusCache:
        return self._ipv4.status_cache

    @property
    def repo_root(self) -> Path:
        return self._ipv4.repo_root

    def serve_forever(self, poll_interval: float = 0.5) -> None:
        if self._ipv6 is not None:
            t = threading.Thread(
                target=self._ipv6.serve_forever,
                kwargs={"poll_interval": poll_interval},
                daemon=True,
                name="console-http-ipv6",
            )
            self._extra_threads.append(t)
            t.start()
        self._ipv4.serve_forever(poll_interval=poll_interval)
        for t in self._extra_threads:
            t.join(timeout=2.0)

    def shutdown(self) -> None:
        for srv in self._servers:
            srv.shutdown()

    def server_close(self) -> None:
        for srv in self._servers:
            srv.server_close()


class ConsoleHandler(BaseHTTPRequestHandler):
    server: ConsoleHTTPServer
    protocol_version = "HTTP/1.1"
    timeout = 30

    def log_message(self, fmt: str, *args: object) -> None:
        return

    def _drain_request_body(self) -> None:
        """Drain bounded unread POST bodies before returning early errors to avoid TCP RST."""
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            return
        if 0 < length <= 65536:
            try:
                self.rfile.read(length)
            except OSError:
                pass

    def _send_json(self, code: int, payload: Any) -> None:
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _check_local_request(self, check_origin: bool = False) -> bool:
        if not is_local_host_header(self.headers.get("Host")):
            if check_origin:
                self._drain_request_body()
            self._send_json(HTTPStatus.FORBIDDEN, {"error": "non-local Host header rejected"})
            return False
        if check_origin:
            if not is_allowed_fetch_site(self.headers.get("Sec-Fetch-Site")):
                self._drain_request_body()
                self._send_json(HTTPStatus.FORBIDDEN, {"error": "cross-site request rejected"})
                return False
            origin = self.headers.get("Origin") or self.headers.get("Referer")
            if not is_local_origin(origin):
                self._drain_request_body()
                self._send_json(HTTPStatus.FORBIDDEN, {"error": "non-local Origin rejected"})
                return False
        return True

    def _read_json_body(self) -> dict[str, Any]:
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError as exc:
            raise ValidationError("Invalid Content-Length") from exc
        if length < 0 or length > 65536:
            raise ValidationError("Request body too large")
        raw = self.rfile.read(length) if length else b"{}"
        try:
            parsed = json.loads(raw.decode("utf-8"))
        except Exception as exc:
            raise ValidationError("Invalid JSON body") from exc
        if not isinstance(parsed, dict):
            raise ValidationError("JSON body must be an object")
        return parsed

    def send_response(self, code: int, message: str | None = None) -> None:
        self._response_started = True
        super().send_response(code, message)

    def _handle_unexpected_error(self, exc: Exception) -> None:
        sys.stderr.write(f"[console] unhandled error on {self.command} {self.path}: {exc!r}\n")
        if getattr(self, "_response_started", False):
            self.close_connection = True
            return
        try:
            self._send_json(
                HTTPStatus.INTERNAL_SERVER_ERROR,
                {"error": f"Internal server error: {exc}"},
            )
        except OSError:
            pass

    def do_GET(self) -> None:  # noqa: N802
        self._response_started = False
        try:
            if not self._check_local_request():
                return

            parsed = urlparse(self.path)
            path = parsed.path

            if path in ("/", "/index.html"):
                body = self.server.index_html
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return

            if path == "/api/health":
                self._send_json(HTTPStatus.OK, {"ok": True, "pid": os.getpid()})
                return

            if path == "/api/targets":
                targets = [
                    {
                        "name": name,
                        "group": spec["group"],
                        "label": spec["label"],
                        "confirm": spec["confirm"],
                        "params": list(spec["params"]),
                    }
                    for name, spec in TARGET_SPECS.items()
                ]
                cached_status = self.server.status_cache._last_payload
                cat_info = build_catalog_payload(self.server.repo_root, cached_status)
                self._send_json(
                    HTTPStatus.OK,
                    {
                        "targets": targets,
                        "allowed_versions": cat_info["versions"],
                        "baseline": cat_info["baseline"],
                        "latest_8_19": cat_info["latest_8_19"],
                        "clusters": cat_info["clusters"],
                        "valid_targets_by_cluster": cat_info["valid_targets_by_cluster"],
                    },
                )
                return

            if path == "/api/status":
                force = "force=1" in (parsed.query or "")
                status_payload = dict(self.server.status_cache.get(force=force))
                status_payload["version_catalog"] = build_catalog_payload(
                    self.server.repo_root, status_payload
                )
                self._send_json(HTTPStatus.OK, status_payload)
                return

            if path == "/api/access":
                reveal = "reveal=1" in (parsed.query or "")
                self._send_json(
                    HTTPStatus.OK,
                    gather_access_info(self.server.repo_root, reveal=reveal),
                )
                return

            if path == "/api/jobs":
                self._send_json(HTTPStatus.OK, self.server.job_manager.list_jobs())
                return

            if path.startswith("/api/jobs/") and path.endswith("/stream"):
                job_id = path[len("/api/jobs/") : -len("/stream")].strip("/")
                self._handle_job_stream(job_id)
                return

            if path.startswith("/api/jobs/"):
                job_id = path[len("/api/jobs/") :].strip("/")
                job = self.server.job_manager.get_job(job_id)
                if job is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "job not found"})
                    return
                self._send_json(HTTPStatus.OK, job)
                return

            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not found"})
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:  # noqa: BLE001
            self._handle_unexpected_error(exc)

    def do_POST(self) -> None:  # noqa: N802
        self._response_started = False
        try:
            if not self._check_local_request(check_origin=True):
                return

            path = urlparse(self.path).path

            if path == "/api/jobs":
                try:
                    body = self._read_json_body()
                    req_params = body.get("params")
                    current_ver = None
                    if isinstance(req_params, dict) and req_params.get("TARGET_VERSION"):
                        sel_cluster = str(req_params.get("CLUSTER") or "es01")
                        cached = self.server.status_cache._last_payload
                        if isinstance(cached, dict) and (cached.get("cluster") or {}).get("reachable"):
                            c_entry = (cached.get("clusters") or {}).get(sel_cluster)
                            if c_entry is None and sel_cluster == "es01":
                                c_entry = cached.get("elasticsearch")
                            if isinstance(c_entry, dict):
                                v = str(c_entry.get("version") or "").strip()
                                if v and v != "unknown":
                                    current_ver = v
                    job = self.server.job_manager.start_job(
                        body.get("target"),
                        req_params,
                        current_version=current_ver,
                    )
                    self._send_json(HTTPStatus.ACCEPTED, job)
                except ValidationError as exc:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
                except JobConflictError as exc:
                    self._send_json(HTTPStatus.CONFLICT, {"error": str(exc)})
                return

            if path == "/api/jobs/cancel":
                self._drain_request_body()
                job = self.server.job_manager.cancel_running_job()
                if job is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "no job running"})
                    return
                self._send_json(HTTPStatus.OK, {"cancelling": job["id"]})
                return

            self._drain_request_body()
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not found"})
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:  # noqa: BLE001
            self._handle_unexpected_error(exc)

    def _write_sse(self, event: str, data: dict[str, Any]) -> None:
        chunk = f"event: {event}\ndata: {json.dumps(data)}\n\n".encode("utf-8")
        self.wfile.write(chunk)
        self.wfile.flush()

    def _handle_job_stream(self, job_id: str) -> None:
        job_meta, existing_lines, q = self.server.job_manager.subscribe(job_id)
        if job_meta is None:
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "job not found"})
            return

        self.connection.settimeout(None)
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()

        try:
            for idx, line in enumerate(existing_lines, start=1):
                self._write_sse("log", {"seq": idx, "line": line})

            if q is None:
                self._write_sse("done", job_meta)
                return

            last_seq = len(existing_lines)
            while True:
                try:
                    event, payload = q.get(timeout=15.0)
                except queue.Empty:
                    self.wfile.write(b": keepalive\n\n")
                    self.wfile.flush()
                    continue

                if event == "log":
                    seq = int(payload.get("seq", 0))
                    if seq <= last_seq:
                        continue
                    last_seq = seq
                    self._write_sse("log", payload)
                elif event == "done":
                    self._write_sse("done", payload)
                    break
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            self.close_connection = True
            if q is not None:
                self.server.job_manager.unsubscribe(job_id, q)


def create_server(
    repo_root: Path,
    port: int = 8099,
    state_dir: Path | None = None,
    enable_ipv6: bool = True,
) -> DualStackConsoleServer:
    index_path = Path(__file__).resolve().parent / "index.html"
    index_html = index_path.read_bytes()
    job_manager = JobManager(repo_root=repo_root, state_dir=state_dir)
    status_cache = StatusCache(repo_root=repo_root)
    ipv4 = ConsoleHTTPServer(
        ("127.0.0.1", port),
        ConsoleHandler,
        repo_root=repo_root,
        job_manager=job_manager,
        status_cache=status_cache,
        index_html=index_html,
    )
    bound_port = int(ipv4.server_address[1])
    ipv6: ConsoleHTTPServerV6 | None = None
    if enable_ipv6 and socket.has_ipv6:
        try:
            ipv6 = ConsoleHTTPServerV6(
                ("::1", bound_port),
                ConsoleHandler,
                repo_root=repo_root,
                job_manager=job_manager,
                status_cache=status_cache,
                index_html=index_html,
            )
        except OSError as exc:
            # Fail loudly if an explicit port is already in use on ::1; otherwise degrade to IPv4-only
            # when IPv6 loopback is disabled/unavailable (or on ephemeral port collision).
            import errno as _errno

            if port != 0 and exc.errno == _errno.EADDRINUSE:
                ipv4.server_close()
                raise
            ipv6 = None
    return DualStackConsoleServer(ipv4, ipv6)


def main() -> None:
    parser = argparse.ArgumentParser(description="Local console UI server (loopback 127.0.0.1 + ::1 only)")
    parser.add_argument("--port", type=int, default=int(os.environ.get("UI_PORT", "8099")))
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=Path(__file__).resolve().parents[2],
    )
    args = parser.parse_args()

    repo_root = args.repo_root.resolve()
    server = create_server(repo_root=repo_root, port=args.port)

    def handle_sig(signum: int, _frame: Any) -> None:
        server.job_manager.cancel_running_job()
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, handle_sig)
    signal.signal(signal.SIGINT, handle_sig)

    try:
        server.serve_forever()
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
