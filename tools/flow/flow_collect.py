"""Cluster collectors for the flow bridge.

Works out which flow's k3d cluster is up, then reads each part of `FlowState`
(docs/flow/CONTRACT.md) with `kubectl get`, `helm list/history`, HTTP GET and,
on the kubectl path, the applied-manifest history under generated/kubectl/;
through ingress. Everything here is read-only towards the cluster. Every read
has a timeout and fails soft: the section becomes null (or empty) and a line
goes into `errors`.
"""

from __future__ import annotations

import base64
from concurrent.futures import Executor
from dataclasses import dataclass, field
from datetime import datetime, timezone
import http.client
import json
import os
from pathlib import Path
import re
import shutil
import ssl
import subprocess
import threading
import time
from typing import Any, Callable
from urllib.parse import urlparse

from ece_collect import EceCollector

KNOWN_FLOWS = ("gitops", "helm", "kubectl", "ece")
MAX_K8S_EVENTS = 50
MAX_HTTP_BODY = 8 * 1024 * 1024
MAX_HELM_HISTORY_RELEASES = 8
HELM_HISTORY_MAX = 10
APP_STATS_MINUTES = 15

IMAGE_ERROR_REASONS = frozenset(
    {"ImagePullBackOff", "ErrImagePull", "InvalidImageName", "ErrImageNeverPull", "ImageInspectError"}
)
ABSENT_RE = re.compile(
    r"NotFound|not found|doesn't have a resource type|No resources found|no matches for kind",
    re.IGNORECASE,
)
SSLIP_RE = re.compile(r"(?:^|[.-])(\d{1,3})-(\d{1,3})-(\d{1,3})-(\d{1,3})\.sslip\.io$", re.IGNORECASE)
VERSION_TAG_RE = re.compile(r"^v?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?)$")
HELM_VERSION_RE = re.compile(r"^v[34]\.")
HELM_LIST_TIME_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2}:\d{2})(?:\.(\d+))?\s*(Z|[+-]\d{2}:?\d{2})?"
)

SECRET_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"\bgh[ps]_[a-zA-Z0-9_]{16,}\b"), "[REDACTED_TOKEN]"),
    (re.compile(r"\bglpat-[a-zA-Z0-9_-]{16,}\b"), "[REDACTED_TOKEN]"),
    (re.compile(r"\bBearer\s+[a-zA-Z0-9_\-\.]{16,}\b", re.IGNORECASE), "Bearer [REDACTED_TOKEN]"),
    (re.compile(r"\b(ApiKey|Basic)\s+[a-zA-Z0-9_\-+/=]{12,}", re.IGNORECASE), r"\1 [REDACTED_TOKEN]"),
    (re.compile(r"(https?://)[^/\s:@]+:[^/\s@]+@"), r"\1[REDACTED_AUTH]@"),
    (re.compile(r"(-u\s+[a-zA-Z0-9_.-]+:)[^\s\n\r]+"), r"\1[REDACTED_PASSWORD]"),
    (
        re.compile(r'(?i)("(?:password|pass|pwd|secret|secret_key|token)"\s*:\s*)"[^"]+"'),
        r'\1"[REDACTED]"',
    ),
    (
        re.compile(
            r"(?i)\b((?:password|passwd|secret_key|secret|token)\s*[:=]\s*)[\"']?(?!\[REDACTED)[^\"'\s]+[\"']?"
        ),
        r"\1[REDACTED]",
    ),
)


def now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class CollectError(Exception):
    """A collector could not read its section; the message is safe to display."""


class Redactor:
    """Scrubs known secrets and secret-looking text from anything displayed or saved."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._secrets: set[str] = set()

    def add(self, secret: str | None) -> None:
        if secret and len(secret) >= 4:
            with self._lock:
                self._secrets.add(secret)

    def text(self, value: str) -> str:
        with self._lock:
            secrets = sorted(self._secrets, key=len, reverse=True)
        out = value
        for secret in secrets:
            if secret in out:
                out = out.replace(secret, "[REDACTED]")
        for pattern, repl in SECRET_PATTERNS:
            out = pattern.sub(repl, out)
        return out

    def deep(self, value: Any) -> Any:
        if isinstance(value, str):
            return self.text(value)
        if isinstance(value, list):
            return [self.deep(v) for v in value]
        if isinstance(value, dict):
            return {k: self.deep(v) for k, v in value.items()}
        return value


def short(text: str, limit: int = 240) -> str:
    """One displayable line."""
    line = " ".join(str(text).split())
    return line if len(line) <= limit else line[: limit - 1] + "…"


# ── Configuration ───────────────────────────────────────────────────────────


def read_env_file(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    try:
        lines = path.read_text(encoding="utf-8", errors="ignore").splitlines()
    except OSError:
        return values
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        if key.startswith("export "):
            key = key[len("export ") :].strip()
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", key):
            values[key] = val.strip().strip("\"'")
    return values


@dataclass(frozen=True)
class FlowSpec:
    """Where one flow keeps its things. Names come from docs/flow/CONTRACT.md."""

    name: str
    cluster: str
    stack_ns: str = "elastic-stack"
    operator_ns: str = "elastic-system"
    ingress_ns: str = "ingress-nginx"
    app_ns: str = "search-demo"
    app_name: str = "search-demo"
    argocd_ns: str | None = None
    argocd_app: str = "eck-gitops"

    @property
    def context(self) -> str:
        return f"k3d-{self.cluster}"


@dataclass
class Config:
    repo_root: Path
    flows: tuple[FlowSpec, ...]
    events_file: Path
    replays_dir: Path
    ui_dist: Path
    # Where the kubectl path keeps its applied-manifest history (applied.tsv).
    kubectl_state_dir: Path | None = None
    # Where the ece path keeps optional traffic.{stats,mode} and local runtime files.
    ece_state_dir: Path | None = None
    ece_deployment: str | None = None
    ece_fake: str | None = None
    # Optional explicit path selector ("gitops" | "helm" | "kubectl" | "ece" | None for auto).
    flow_selector: str | None = None
    env: dict[str, str] = field(default_factory=dict)
    # http://127.0.0.1:8081 style override for every ingress call (tests, remapped ports).
    ingress_url: str | None = None
    host_ip: str | None = None
    kubectl_timeout: float = 4.0
    helm_timeout: float = 8.0
    http_timeout: float = 3.0
    detect_timeout: float = 5.0

    @classmethod
    def from_env(cls, repo_root: Path, environ: dict[str, str] | None = None) -> "Config":
        environ = dict(os.environ if environ is None else environ)
        env = read_env_file(repo_root / ".env")
        env.update(read_env_file(repo_root / "generated" / "runtime.env"))
        env.update({k: v for k, v in environ.items() if v != ""})

        def pick(key: str, default: str) -> str:
            return env.get(key) or default

        gitops = FlowSpec(
            name="gitops",
            cluster=pick("FLOW_GITOPS_CLUSTER", pick("CLUSTER_NAME", "eck-gitops")),
            stack_ns=pick("STACK_NAMESPACE", "elastic-stack"),
            app_ns=pick("APP_NAMESPACE", "search-demo"),
            app_name=pick("APP_SERVICE", "search-demo"),
            argocd_ns=pick("ARGOCD_NAMESPACE", "argocd"),
            argocd_app=pick("ARGOCD_APP_NAME", "eck-gitops"),
        )
        helm = FlowSpec(name="helm", cluster=pick("FLOW_HELM_CLUSTER", "eck-helm"))
        kubectl = FlowSpec(name="kubectl", cluster=pick("FLOW_KUBECTL_CLUSTER", "eck-kubectl"))
        raw_selector = (env.get("FLOW_PATH") or "").strip().lower()
        selector = raw_selector if raw_selector in KNOWN_FLOWS else None
        flow_dir = Path(pick("FLOW_DIR", str(repo_root / "generated" / "flow")))
        return cls(
            repo_root=repo_root,
            flows=(gitops, helm, kubectl),
            events_file=Path(pick("FLOW_EVENTS_FILE", str(flow_dir / "events.jsonl"))),
            replays_dir=Path(pick("FLOW_REPLAYS_DIR", str(repo_root / "tools" / "flow" / "replays"))),
            ui_dist=Path(pick("FLOW_UI_DIST", str(repo_root / "ui" / "flow" / "dist"))),
            kubectl_state_dir=Path(pick("FLOW_KUBECTL_STATE_DIR", str(repo_root / "generated" / "kubectl"))),
            ece_state_dir=Path(pick("FLOW_ECE_STATE_DIR", str(repo_root / "generated" / "ece"))),
            ece_deployment=env.get("FLOW_ECE_DEPLOYMENT") or None,
            ece_fake=env.get("FLOW_ECE_FAKE") or None,
            flow_selector=selector,
            env=env,
            ingress_url=env.get("FLOW_INGRESS_URL") or None,
            host_ip=env.get("HOST_IP") or None,
        )


# ── Running tools (read-only by construction) ───────────────────────────────


@dataclass
class CmdResult:
    rc: int
    out: str
    err: str
    timed_out: bool = False

    @property
    def ok(self) -> bool:
        return self.rc == 0

    @property
    def absent(self) -> bool:
        """The thing asked for does not exist (as opposed to: could not be read)."""
        return self.rc != 0 and not self.timed_out and bool(ABSENT_RE.search(self.err))

    def problem(self) -> str:
        if self.timed_out:
            return "timed out"
        return short(self.err or self.out or f"exit code {self.rc}")


def run_cmd(argv: list[str], timeout: float, env: dict[str, str] | None = None) -> CmdResult:
    try:
        res = subprocess.run(
            argv,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=timeout,
            shell=False,
            env=env,
        )
        return CmdResult(res.returncode, res.stdout or "", res.stderr or "")
    except subprocess.TimeoutExpired:
        return CmdResult(-1, "", f"timed out after {timeout:.0f}s", timed_out=True)
    except FileNotFoundError:
        return CmdResult(127, "", f"{argv[0]}: not found on PATH")
    except OSError as exc:
        return CmdResult(126, "", f"{argv[0]}: {exc}")


class Tools:
    """kubectl, k3d, helm and git, restricted to the read-only verbs the bridge needs."""

    HELM_VERBS = frozenset({"list", "history"})

    def __init__(self, config: Config) -> None:
        self.config = config
        self.kubectl_bin = config.env.get("KUBECTL") or "kubectl"
        self.k3d_bin = config.env.get("K3D") or "k3d"
        self._helm_bin: str | None = None
        self._helm_checked_at = 0.0
        self._helm_major = 3
        self._lock = threading.Lock()

    def kubectl_get(self, context: str, args: list[str], timeout: float | None = None) -> CmdResult:
        """`kubectl --context <ctx> get …`. The context is always explicit."""
        timeout = timeout or self.config.kubectl_timeout
        argv = [
            self.kubectl_bin,
            "--context",
            context,
            f"--request-timeout={max(1, int(timeout))}s",
            "get",
            *args,
        ]
        return run_cmd(argv, timeout + 2.0)

    def kubectl_json(self, context: str, args: list[str], timeout: float | None = None) -> Any:
        """Parsed `kubectl get … -o json`; None when the resource does not exist."""
        res = self.kubectl_get(context, [*args, "-o", "json"], timeout)
        if not res.ok:
            if res.absent:
                return None
            raise CollectError(f"kubectl get {' '.join(args)}: {res.problem()}")
        try:
            return json.loads(res.out)
        except ValueError as exc:
            raise CollectError(f"kubectl get {' '.join(args)}: unreadable JSON ({exc})") from exc

    def k3d_clusters(self) -> CmdResult:
        return run_cmd([self.k3d_bin, "cluster", "list", "-o", "json"], self.config.detect_timeout)

    def helm_bin(self) -> str | None:
        """The Kubernetes Helm CLI (v3/v4), resolved the way scripts/common.sh does:
        $HELM, then helm on PATH, then /opt/homebrew/bin/helm. Other things named
        `helm` are skipped."""
        with self._lock:
            recently = self._helm_checked_at and time.monotonic() - self._helm_checked_at < 30
            if self._helm_bin or recently:
                return self._helm_bin
            self._helm_checked_at = time.monotonic()
            candidates: list[str] = []
            explicit = self.config.env.get("HELM")
            if explicit:
                candidates.append(explicit)
            else:
                for folder in (os.environ.get("PATH") or "").split(os.pathsep):
                    if folder:
                        candidates.append(str(Path(folder) / "helm"))
                candidates.append("/opt/homebrew/bin/helm")
            seen: set[str] = set()
            for candidate in candidates:
                resolved = shutil.which(candidate) if os.sep not in candidate else candidate
                if not resolved or resolved in seen or not os.access(resolved, os.X_OK):
                    continue
                seen.add(resolved)
                res = run_cmd([resolved, "version", "--short"], 5.0)
                if res.ok and HELM_VERSION_RE.match(res.out.strip()):
                    self._helm_bin = resolved
                    self._helm_major = 4 if res.out.strip().startswith("v4") else 3
                    break
            return self._helm_bin

    def helm(self, context: str, verb: str, args: list[str]) -> CmdResult:
        if verb not in self.HELM_VERBS:
            raise ValueError(f"helm {verb} is not a read-only verb")
        binary = self.helm_bin()
        if not binary:
            return CmdResult(127, "", "no Helm v3/v4 CLI found (set HELM=/path/to/helm)")
        return run_cmd([binary, verb, *args, "--kube-context", context], self.config.helm_timeout)

    def helm_list(self, context: str) -> CmdResult:
        """Every release in every namespace, including ones mid-upgrade. Helm 3
        hides pending releases unless asked with -a; Helm 4 lists them anyway
        and no longer accepts the flag."""
        args = ["-A", "-o", "json"]
        if self.helm_bin() and self._helm_major == 3:
            args.insert(1, "-a")
        return self.helm(context, "list", args)

    def git_scratch_branches(self) -> list[str]:
        res = run_cmd(
            [
                "git",
                "-C",
                str(self.config.repo_root),
                "for-each-ref",
                "--format=%(refname:short)",
                "refs/heads/scratch",
            ],
            5.0,
        )
        if not res.ok:
            raise CollectError(f"git for-each-ref: {res.problem()}")
        return sorted({line.strip() for line in res.out.splitlines() if line.strip()})


class _PinnedHTTPSConnection(http.client.HTTPSConnection):
    """HTTPS to a fixed address while presenting another name for SNI."""

    def __init__(self, address: str, port: int, server_name: str, context: ssl.SSLContext, timeout: float) -> None:
        super().__init__(address, port, timeout=timeout, context=context)
        self._flow_server_name = server_name
        self._flow_context = context

    def connect(self) -> None:
        http.client.HTTPConnection.connect(self)
        self.sock = self._flow_context.wrap_socket(self.sock, server_hostname=self._flow_server_name)


class IngressClient:
    """HTTP GET through the cluster's ingress, addressed by ingress host name.

    sslip.io names carry their address (`es01.127-0-0-1.sslip.io`), so no DNS
    lookup is needed. TLS is not verified: the ingress serves a self-signed
    certificate, exactly as `curl -k` is used in scripts/common.sh.
    """

    def __init__(self, config: Config) -> None:
        self.config = config
        self._tls = ssl.create_default_context()
        self._tls.check_hostname = False
        self._tls.verify_mode = ssl.CERT_NONE

    def _endpoint(self, host: str, scheme: str) -> tuple[str, str, int]:
        if self.config.ingress_url:
            parsed = urlparse(self.config.ingress_url)
            use = parsed.scheme or "http"
            port = parsed.port or (443 if use == "https" else 80)
            return use, parsed.hostname or "127.0.0.1", port
        match = SSLIP_RE.search(host)
        if match:
            address = ".".join(match.groups())
        else:
            address = self.config.host_ip or host
        return scheme, address, 443 if scheme == "https" else 80

    def get(
        self,
        host: str,
        path: str,
        *,
        scheme: str = "https",
        auth: tuple[str, str] | None = None,
        timeout: float | None = None,
        headers: dict[str, str] | None = None,
    ) -> tuple[int, bytes]:
        timeout = timeout or self.config.http_timeout
        use, address, port = self._endpoint(host, scheme)
        conn: http.client.HTTPConnection
        if use == "https":
            conn = _PinnedHTTPSConnection(address, port, host, self._tls, timeout)
        else:
            conn = http.client.HTTPConnection(address, port, timeout=timeout)
        send = {"Host": host, "Accept": "application/json", "Connection": "close"}
        if auth:
            token = base64.b64encode(f"{auth[0]}:{auth[1]}".encode("utf-8")).decode("ascii")
            send["Authorization"] = f"Basic {token}"
        send.update(headers or {})
        try:
            conn.request("GET", path, headers=send)
            resp = conn.getresponse()
            body = resp.read(MAX_HTTP_BODY + 1)
            if len(body) > MAX_HTTP_BODY:
                raise CollectError(f"GET {host}{path.split('?')[0]}: response too large")
            return resp.status, body
        except (OSError, http.client.HTTPException) as exc:
            reason = "timed out" if isinstance(exc, TimeoutError) else (str(exc) or type(exc).__name__)
            raise CollectError(f"GET {host}{path.split('?')[0]}: {short(reason, 120)}") from exc
        finally:
            conn.close()

    def get_json(self, host: str, path: str, **kwargs: Any) -> Any:
        status, body = self.get(host, path, **kwargs)
        if status >= 400:
            raise HttpStatusError(status, f"GET {host}{path.split('?')[0]}: HTTP {status}")
        try:
            return json.loads(body.decode("utf-8", errors="replace"))
        except ValueError as exc:
            raise CollectError(f"GET {host}{path.split('?')[0]}: unreadable JSON") from exc


class HttpStatusError(CollectError):
    def __init__(self, status: int, message: str) -> None:
        super().__init__(message)
        self.status = status


# ── Pure builders: Kubernetes JSON → contract shapes ────────────────────────


def iso_utc(value: Any) -> str | None:
    """Normalise Kubernetes, Elasticsearch and Helm timestamps to `…Z` seconds."""
    if not isinstance(value, str) or not value.strip():
        return None
    text = value.strip()
    match = HELM_LIST_TIME_RE.match(text)
    if not match:
        return text
    day, clock, frac, zone = match.groups()
    zone = zone or "Z"
    zone = "+00:00" if zone == "Z" else (zone if ":" in zone else f"{zone[:3]}:{zone[3:]}")
    try:
        stamp = datetime.fromisoformat(f"{day}T{clock}.{(frac or '0')[:6]:0<6}{zone}")
    except ValueError:
        return text
    return stamp.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def image_version(image: str | None) -> str | None:
    """Stack version from an image reference's tag (`…/elasticsearch:8.19.5` → `8.19.5`)."""
    if not image:
        return None
    ref = image.split("@", 1)[0]
    last = ref.rsplit("/", 1)[-1]
    if ":" not in last:
        return None
    match = VERSION_TAG_RE.match(last.rsplit(":", 1)[1])
    return match.group(1) if match else None


def split_kinds(doc: Any) -> dict[str, list[dict[str, Any]]]:
    """Group a `kubectl get a,b,c -o json` List (or a single object) by kind."""
    out: dict[str, list[dict[str, Any]]] = {}
    if not isinstance(doc, dict):
        return out
    items = doc.get("items") if isinstance(doc.get("items"), list) else [doc]
    for item in items:
        if isinstance(item, dict) and isinstance(item.get("kind"), str):
            out.setdefault(item["kind"], []).append(item)
    return out


def _labels(item: dict[str, Any]) -> dict[str, str]:
    labels = (item.get("metadata") or {}).get("labels")
    return labels if isinstance(labels, dict) else {}


def _name(item: dict[str, Any]) -> str:
    return str((item.get("metadata") or {}).get("name") or "")


def _condition(item: dict[str, Any], kind: str) -> dict[str, Any]:
    for cond in (item.get("status") or {}).get("conditions") or []:
        if isinstance(cond, dict) and cond.get("type") == kind:
            return cond
    return {}


def _int(value: Any, default: int = 0) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def build_nodes(doc: Any) -> list[dict[str, Any]]:
    nodes = []
    for node in (doc or {}).get("items") or []:
        labels = _labels(node)
        server = any(
            key in labels
            for key in ("node-role.kubernetes.io/control-plane", "node-role.kubernetes.io/master")
        )
        nodes.append(
            {
                "name": _name(node),
                "role": "server" if server else "agent",
                "ready": _condition(node, "Ready").get("status") == "True",
            }
        )
    return sorted(nodes, key=lambda n: (n["role"] != "server", n["name"]))


def build_pod(
    pod: dict[str, Any],
    main: tuple[str, ...] = (),
    pod_events: dict[str, str] | None = None,
) -> dict[str, Any]:
    """PodState for one pod. `pod_events` maps pod name to its latest kubelet event reason."""
    meta = pod.get("metadata") or {}
    spec = pod.get("spec") or {}
    status = pod.get("status") or {}
    name = str(meta.get("name") or "")
    phase = status.get("phase") if status.get("phase") in ("Pending", "Running", "Succeeded", "Failed") else "Unknown"

    containers = [c for c in spec.get("containers") or [] if isinstance(c, dict)]
    chosen = next((c for c in containers if c.get("name") in main), containers[0] if containers else {})
    image = str(chosen.get("image") or "")
    statuses = [s for s in status.get("containerStatuses") or [] if isinstance(s, dict)]
    init_statuses = [s for s in status.get("initContainerStatuses") or [] if isinstance(s, dict)]
    chosen_status = next((s for s in statuses if s.get("name") == chosen.get("name")), {})

    waiting = [
        str(((s.get("state") or {}).get("waiting") or {}).get("reason") or "")
        for s in init_statuses + statuses
    ]
    waiting = [r for r in waiting if r]
    last_terminated = str(
        (((chosen_status.get("lastState") or {}).get("terminated")) or {}).get("reason") or ""
    )
    terminating = bool(meta.get("deletionTimestamp"))
    ready = _condition(pod, "Ready").get("status") == "True" and not terminating
    scheduled = _condition(pod, "PodScheduled")
    reason = ""

    image_error = next((r for r in waiting if r in IMAGE_ERROR_REASONS), "")
    if terminating:
        lifecycle = "terminating"
    elif image_error:
        lifecycle, reason = "image-error", image_error
    elif "CrashLoopBackOff" in waiting:
        lifecycle, reason = "crashloop", "CrashLoopBackOff"
    elif phase == "Failed":
        lifecycle, reason = "failed", str(status.get("reason") or last_terminated or "")
    elif phase == "Succeeded":
        # Finished and on its way out; the contract has no state for a completed pod.
        lifecycle, reason = "terminating", "Completed"
    elif phase == "Pending":
        if scheduled.get("status") != "True":
            lifecycle, reason = "pending", str(scheduled.get("reason") or "")
        elif (pod_events or {}).get(name) == "Pulling":
            lifecycle, reason = "pulling", "Pulling"
        else:
            lifecycle, reason = "starting", (waiting[0] if waiting else "")
    elif phase == "Running":
        if ready:
            lifecycle = "running"
        else:
            lifecycle, reason = "starting", (waiting[0] if waiting else last_terminated)
    else:
        lifecycle = "pending"

    out: dict[str, Any] = {
        "name": name,
        "phase": phase,
        "ready": ready,
        "lifecycle": lifecycle,
        "image": image,
        "version": image_version(image),
        "restarts": sum(_int(s.get("restartCount")) for s in statuses),
        "k8sNode": spec.get("nodeName") or None,
        "startedAt": iso_utc(status.get("startTime")),
    }
    if reason:
        out["reason"] = reason
    return out


def _ordinal(name: str) -> tuple[str, int]:
    base, _, tail = name.rpartition("-")
    return (base, int(tail)) if tail.isdigit() else (name, 0)


def _nodeset_roles(node_set: dict[str, Any], pods: list[dict[str, Any]]) -> list[str]:
    config = node_set.get("config") if isinstance(node_set.get("config"), dict) else {}
    roles = config.get("node.roles")
    if roles is None and isinstance(config.get("node"), dict):
        roles = config["node"].get("roles")
    if isinstance(roles, list):
        return [str(r) for r in roles]
    if isinstance(roles, str):
        return [r.strip() for r in roles.split(",") if r.strip()]
    # No roles configured: the node has every role; ECK says which on the pod labels.
    prefix = "elasticsearch.k8s.elastic.co/node-"
    found: set[str] = set()
    for pod in pods:
        for key, val in _labels(pod).items():
            if key.startswith(prefix) and val == "true":
                found.add(key[len(prefix) :])
    return sorted(found)


def build_elasticsearch(
    cr: dict[str, Any],
    pods: list[dict[str, Any]],
    api: dict[str, Any] | None,
    pod_events: dict[str, str] | None = None,
) -> dict[str, Any]:
    """ElasticsearchState from the CR, its pods and (when reachable) the cluster's own API."""
    meta = cr.get("metadata") or {}
    spec = cr.get("spec") or {}
    status = cr.get("status") or {}
    name = str(meta.get("name") or "")
    api = api or {}
    api_nodes: dict[str, Any] = api.get("nodes") or {}
    have_api = bool(api.get("health"))

    mine = [p for p in pods if _labels(p).get("elasticsearch.k8s.elastic.co/cluster-name") == name]
    by_sts: dict[str, list[dict[str, Any]]] = {}
    for pod in mine:
        sts = _labels(pod).get("elasticsearch.k8s.elastic.co/statefulset-name") or ""
        by_sts.setdefault(sts, []).append(pod)

    def nodes_for(sts: str, roles: list[str]) -> list[dict[str, Any]]:
        out = []
        for pod in sorted(by_sts.get(sts, []), key=lambda p: _ordinal(_name(p))):
            node = build_pod(pod, ("elasticsearch",), pod_events)
            seen = api_nodes.get(node["name"])
            node["roles"] = list(seen.get("roles") or roles) if seen else list(roles)
            # Without the API, a Ready pod is the best evidence of membership:
            # the readiness probe only passes once the node has joined.
            node["joined"] = bool(seen) if have_api else node["ready"]
            node["esVersion"] = (seen or {}).get("version") or None
            node["isElectedMaster"] = bool(api.get("master")) and api.get("master") == node["name"]
            shards = (api.get("shards") or {}).get(node["name"])
            if isinstance(shards, int):
                node["shards"] = shards
            out.append(node)
        return out

    node_sets = []
    declared: set[str] = set()
    for node_set in spec.get("nodeSets") or []:
        if not isinstance(node_set, dict):
            continue
        sts = f"{name}-es-{node_set.get('name')}"
        declared.add(sts)
        roles = _nodeset_roles(node_set, by_sts.get(sts, []))
        node_sets.append(
            {
                "name": str(node_set.get("name") or ""),
                "roles": roles,
                "desiredCount": _int(node_set.get("count")),
                "statefulSet": sts,
                "nodes": nodes_for(sts, roles),
            }
        )
    # Pods of a nodeSet that is no longer in the spec (being drained away).
    for sts in sorted(set(by_sts) - declared):
        roles = _nodeset_roles({}, by_sts[sts])
        prefix = f"{name}-es-"
        node_sets.append(
            {
                "name": sts[len(prefix) :] if sts.startswith(prefix) else sts,
                "roles": roles,
                "desiredCount": 0,
                "statefulSet": sts,
                "nodes": nodes_for(sts, roles),
            }
        )

    health = str((api.get("health") or {}).get("status") or status.get("health") or "unknown").lower()
    upgrade = (((status.get("inProgressOperations") or {}).get("upgrade")) or {}).get("nodes") or []
    out: dict[str, Any] = {
        "name": name,
        "namespace": str(meta.get("namespace") or ""),
        "specVersion": str(spec.get("version") or ""),
        "statusVersion": status.get("version") or None,
        "phase": status.get("phase") or None,
        "health": health if health in ("green", "yellow", "red") else "unknown",
        "availableNodes": _int(status.get("availableNodes")),
        "conditions": [
            {
                k: str(cond[k])
                for k in ("type", "status", "message", "lastTransitionTime")
                if cond.get(k) not in (None, "")
            }
            for cond in status.get("conditions") or []
            if isinstance(cond, dict) and cond.get("type") and cond.get("status")
        ],
        "upgradeInProgress": [
            {k: str(node[k]) for k in ("name", "status", "message", "predicate") if node.get(k) not in (None, "")}
            for node in upgrade
            if isinstance(node, dict) and node.get("name")
        ],
        "nodeSets": node_sets,
    }
    if isinstance(meta.get("generation"), int):
        out["generation"] = meta["generation"]
    if isinstance(status.get("observedGeneration"), int):
        out["observedGeneration"] = status["observedGeneration"]
    if have_api:
        h = api["health"]
        cluster: dict[str, Any] = {
            "numberOfNodes": _int(h.get("number_of_nodes")),
            "activeShards": _int(h.get("active_shards")),
            "relocatingShards": _int(h.get("relocating_shards")),
            "initializingShards": _int(h.get("initializing_shards")),
            "unassignedShards": _int(h.get("unassigned_shards")),
            "activeShardsPercent": round(float(h.get("active_shards_percent_as_number") or 0.0), 1),
        }
        if api.get("allocation"):
            cluster["shardAllocation"] = api["allocation"]
        out["cluster"] = cluster
    if isinstance(api.get("docs"), int):
        out["docs"] = api["docs"]
    return out


def kibana_level_to_health(level: Any) -> str | None:
    return {
        "available": "green",
        "green": "green",
        "degraded": "yellow",
        "yellow": "yellow",
        "unavailable": "red",
        "critical": "red",
        "red": "red",
    }.get(str(level or "").lower())


def build_kibana(
    cr: dict[str, Any],
    pods: list[dict[str, Any]],
    api: dict[str, Any] | None,
    pod_events: dict[str, str] | None = None,
) -> dict[str, Any]:
    meta = cr.get("metadata") or {}
    status = cr.get("status") or {}
    name = str(meta.get("name") or "")
    mine = [p for p in pods if _labels(p).get("kibana.k8s.elastic.co/name") == name]
    health = (api or {}).get("health") or str(status.get("health") or "unknown").lower()
    return {
        "name": name,
        "namespace": str(meta.get("namespace") or ""),
        "specVersion": str((cr.get("spec") or {}).get("version") or ""),
        "statusVersion": status.get("version") or None,
        "health": health if health in ("green", "yellow", "red") else "unknown",
        "pods": [
            build_pod(p, ("kibana",), pod_events) for p in sorted(mine, key=lambda p: _name(p))
        ],
    }


def build_operator(namespace: str, doc: Any) -> dict[str, Any] | None:
    kinds = split_kinds(doc)
    workloads = kinds.get("StatefulSet", []) + kinds.get("Deployment", [])
    workload = next((w for w in workloads if "operator" in _name(w)), workloads[0] if workloads else None)
    pods = kinds.get("Pod", [])
    pod = next((p for p in pods if "operator" in _name(p)), pods[0] if pods else None)
    if workload is None and pod is None:
        return None
    pod_state = build_pod(pod, ("manager",)) if pod else None
    labels = _labels(workload) if workload else {}
    version = (pod_state or {}).get("version") or labels.get("app.kubernetes.io/version") or None
    if not version and workload:
        containers = ((((workload.get("spec") or {}).get("template") or {}).get("spec") or {}).get("containers")) or []
        version = image_version((containers[0] or {}).get("image")) if containers else None
    by_helm = labels.get("app.kubernetes.io/managed-by") == "Helm" or "helm.sh/chart" in labels
    ready = bool(pod_state and pod_state["ready"])
    if workload and not pod_state:
        ready = _int((workload.get("status") or {}).get("readyReplicas")) >= 1
    return {
        "namespace": namespace,
        "version": version,
        "ready": ready,
        "pod": pod_state,
        "installedBy": ("helm" if by_helm else "manifest") if workload else None,
    }


def build_ingress(ingress_doc: Any, controller_pods: Any) -> dict[str, Any]:
    hosts: list[dict[str, str]] = []
    class_name: str | None = None
    seen: set[tuple[str, str]] = set()
    for ing in (ingress_doc or {}).get("items") or []:
        spec = ing.get("spec") or {}
        annotations = (ing.get("metadata") or {}).get("annotations") or {}
        class_name = class_name or spec.get("ingressClassName") or annotations.get("kubernetes.io/ingress.class")
        tls_hosts = {h for t in spec.get("tls") or [] for h in (t or {}).get("hosts") or []}
        backend_tls = str(annotations.get("nginx.ingress.kubernetes.io/backend-protocol") or "").upper() in (
            "HTTPS",
            "GRPCS",
        )
        for rule in spec.get("rules") or []:
            host = (rule or {}).get("host")
            if not host:
                continue
            for path in ((rule.get("http") or {}).get("paths")) or []:
                service = (((path or {}).get("backend") or {}).get("service") or {}).get("name")
                if not service or (host, service) in seen:
                    continue
                seen.add((host, service))
                scheme = "https" if host in tls_hosts or backend_tls else "http"
                hosts.append({"host": host, "service": service, "url": f"{scheme}://{host}"})
    ready = False
    for pod in (controller_pods or {}).get("items") or []:
        if _labels(pod).get("app.kubernetes.io/component", "controller") != "controller":
            continue
        if _condition(pod, "Ready").get("status") == "True" and not (pod.get("metadata") or {}).get("deletionTimestamp"):
            ready = True
    return {"controllerReady": ready, "className": class_name, "hosts": sorted(hosts, key=lambda h: h["host"])}


def build_app(spec: FlowSpec, doc: Any) -> dict[str, Any] | None:
    kinds = split_kinds(doc)
    deployments = kinds.get("Deployment", [])
    deploy = next((d for d in deployments if _name(d) == spec.app_name), deployments[0] if deployments else None)
    if deploy is None:
        return None
    mode: str | None = None
    for cm in kinds.get("ConfigMap", []):
        value = (cm.get("data") or {}).get("mode")
        if isinstance(value, str):
            match = re.search(r"\b(peak|offpeak|pause)\b", value)
            if match:
                mode = match.group(1)
                break
    return {
        "name": _name(deploy),
        "namespace": str((deploy.get("metadata") or {}).get("namespace") or spec.app_ns),
        "desiredReplicas": _int((deploy.get("spec") or {}).get("replicas"), 1),
        "readyReplicas": _int((deploy.get("status") or {}).get("readyReplicas")),
        "trafficMode": mode,
    }


def trim_app_stats(stats: Any) -> dict[str, Any] | None:
    """The app's /stats without the raw latency samples (hundreds of kilobytes)."""
    if not isinstance(stats, dict):
        return None
    out = {k: v for k, v in stats.items() if k != "per_minute"}
    buckets = stats.get("per_minute")
    if isinstance(buckets, list):
        out["per_minute"] = [
            {k: v for k, v in bucket.items() if k != "latencies_ms"}
            for bucket in buckets[-APP_STATS_MINUTES:]
            if isinstance(bucket, dict)
        ]
    return out


def build_k8s_events(doc: Any) -> tuple[list[dict[str, Any]], dict[str, str]]:
    """The newest events (oldest first) and each pod's latest kubelet event reason."""
    rows: list[tuple[str, dict[str, Any]]] = []
    for item in (doc or {}).get("items") or []:
        if not isinstance(item, dict):
            continue
        ts = (
            item.get("lastTimestamp")
            or item.get("eventTime")
            or (item.get("series") or {}).get("lastObservedTime")
            or item.get("firstTimestamp")
            or (item.get("metadata") or {}).get("creationTimestamp")
            or ""
        )
        involved = item.get("involvedObject") or item.get("regarding") or {}
        source = (
            (item.get("source") or {}).get("component")
            or item.get("reportingComponent")
            or item.get("reportingController")
            or ""
        )
        rows.append(
            (
                str(ts),
                {
                    "ts": iso_utc(str(ts)) or "",
                    "type": "Warning" if item.get("type") == "Warning" else "Normal",
                    "reason": str(item.get("reason") or ""),
                    "object": f"{str(involved.get('kind') or '').lower()}/{involved.get('name') or ''}",
                    "message": short(str(item.get("message") or item.get("note") or ""), 400),
                    "source": str(source),
                },
            )
        )
    rows.sort(key=lambda r: r[0])
    latest: dict[str, str] = {}
    for _, event in rows:
        kind, _, name = event["object"].partition("/")
        if kind == "pod" and event["reason"] in ("Scheduled", "Pulling", "Pulled", "Created", "Started"):
            latest[name] = event["reason"]
    return [e for _, e in rows[-MAX_K8S_EVENTS:]], latest


def build_helm(releases: Any, histories: dict[tuple[str, str], Any]) -> dict[str, Any]:
    out_releases = []
    for rel in releases or []:
        if not isinstance(rel, dict):
            continue
        out_releases.append(
            {
                "name": str(rel.get("name") or ""),
                "namespace": str(rel.get("namespace") or ""),
                "chart": str(rel.get("chart") or ""),
                "appVersion": str(rel.get("app_version") or ""),
                "revision": _int(rel.get("revision")),
                "status": str(rel.get("status") or ""),
                "updated": iso_utc(rel.get("updated")) or "",
            }
        )
    history = []
    for (name, _namespace), rows in histories.items():
        for row in rows or []:
            if not isinstance(row, dict):
                continue
            history.append(
                {
                    "release": name,
                    "revision": _int(row.get("revision")),
                    "status": str(row.get("status") or ""),
                    "chart": str(row.get("chart") or ""),
                    "description": short(str(row.get("description") or ""), 300),
                    "updated": iso_utc(row.get("updated")) or "",
                }
            )
    history.sort(key=lambda h: (h["release"], h["revision"]))
    return {"releases": sorted(out_releases, key=lambda r: (r["namespace"], r["name"])), "history": history}


MAX_KUBECTL_REVISIONS = 30


def _tsv_rows(path: Path) -> list[list[str]]:
    """Lines of a tab-separated file; a missing or unreadable file is no rows."""
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    return [line.split("\t") for line in text.splitlines() if line.strip()]


def build_kubectl(state_dir: Path, repo_root: Path) -> dict[str, Any]:
    """The kubectl path's applied-manifest history (scripts/kubectl/lib.sh):
    applied.tsv has one line per apply, good_revisions.tsv the revisions that
    were seen healthy. This is that path's stand-in for `helm history`."""
    healthy = {row[0] for row in _tsv_rows(state_dir / "good_revisions.tsv")}
    applied = []
    for row in _tsv_rows(state_dir / "applied.tsv"):
        if len(row) < 6 or not row[0].isdigit() or row[2] not in ("applied", "rejected", "removed"):
            continue
        result = row[2]
        applied.append(
            {
                "revision": int(row[0]),
                "appliedAt": iso_utc(row[1]) or "",
                "result": result,
                "healthy": row[0] in healthy,
                "elasticsearch": short(row[3], 120),
                "kibana": short(row[4], 120),
                "description": short(row[5], 300),
            }
        )
    applied.sort(key=lambda r: r["revision"])
    # What the cluster holds: the newest apply, unless the stack was removed since.
    current = None
    for row in applied:
        if row["result"] == "applied":
            current = row["revision"]
        elif row["result"] == "removed":
            current = None
    try:
        shown = str((state_dir / "applied").resolve().relative_to(repo_root.resolve()))
    except ValueError:
        shown = str(state_dir / "applied")
    return {"dir": shown, "current": current, "applied": applied[-MAX_KUBECTL_REVISIONS:]}


def build_argocd(app: dict[str, Any], hook_objects: list[dict[str, Any]] | None = None) -> dict[str, Any]:
    spec = app.get("spec") or {}
    status = app.get("status") or {}
    operation = status.get("operationState") or {}
    synced = {
        (r.get("kind"), r.get("name")): r
        for r in ((operation.get("syncResult") or {}).get("resources")) or []
        if isinstance(r, dict)
    }
    waves = {
        (obj.get("kind"), _name(obj)): annotations.get("argocd.argoproj.io/sync-wave")
        for obj in hook_objects or []
        if (annotations := (obj.get("metadata") or {}).get("annotations") or {}).get("argocd.argoproj.io/hook")
    }
    resources = []
    listed: set[tuple[Any, Any]] = set()
    for res in status.get("resources") or []:
        if not isinstance(res, dict):
            continue
        key = (res.get("kind"), res.get("name"))
        listed.add(key)
        result = synced.get(key) or {}
        is_hook = res.get("hook") or result.get("hookType")
        wave = res.get("syncWave")
        if is_hook and wave is None:
            wave = waves.get(key)
        resources.append(
            {
                "kind": str(res.get("kind") or ""),
                "name": str(res.get("name") or ""),
                "status": "Hook" if is_hook else str(res.get("status") or "Unknown"),
                "health": (res.get("health") or {}).get("status") or None,
                "syncWave": str(wave) if wave is not None else None,
                "hookPhase": (result.get("hookPhase") or None) if is_hook else None,
            }
        )
    # Hooks that ran in the last operation but are not tracked as app resources.
    for key, result in synced.items():
        if key in listed:
            continue
        is_hook = result.get("hookType")
        wave = waves.get(key) if is_hook else None
        resources.append(
            {
                "kind": str(result.get("kind") or ""),
                "name": str(result.get("name") or ""),
                "status": "Hook" if is_hook else str(result.get("status") or "Unknown"),
                "health": None,
                "syncWave": str(wave) if wave is not None else None,
                "hookPhase": (result.get("hookPhase") or None) if is_hook else None,
            }
        )
    source = spec.get("source") or ((spec.get("sources") or [{}])[0])
    return {
        "app": _name(app),
        "syncStatus": str((status.get("sync") or {}).get("status") or "Unknown"),
        "healthStatus": str((status.get("health") or {}).get("status") or "Unknown"),
        "targetRevision": str((source or {}).get("targetRevision") or ""),
        "revision": (status.get("sync") or {}).get("revision") or None,
        "operationPhase": operation.get("phase") or None,
        "operationMessage": short(str(operation["message"]), 400) if operation.get("message") else None,
        "resources": resources,
    }


def build_snapshots(repository: str | None, listing: Any) -> dict[str, Any]:
    if not repository or not isinstance(listing, dict):
        return {"repository": repository, "count": 0, "latest": None}
    snaps = [s for s in listing.get("snapshots") or [] if isinstance(s, dict)]
    count = _int(listing.get("total"), len(snaps))
    latest = None
    if snaps:
        snap = max(snaps, key=lambda s: s.get("start_time_in_millis") or 0)
        state = str(snap.get("state") or "")
        latest = {
            "name": str(snap.get("snapshot") or ""),
            "state": state,
            "startTime": iso_utc(snap.get("start_time")) or "",
            "endTime": None if state == "IN_PROGRESS" else iso_utc(snap.get("end_time")),
            "indices": len(snap.get("indices") or []),
        }
    return {"repository": repository, "count": count, "latest": latest}


# ── The collector ───────────────────────────────────────────────────────────


@dataclass
class _Section:
    name: str
    interval: float
    fetch: Callable[[FlowSpec], tuple[Any, list[str]]]
    value: Any = None
    errors: list[str] = field(default_factory=list)
    fetched_at: float = 0.0
    in_flight: bool = False
    done: bool = False


ECE_FLOW_SPEC = FlowSpec(name="ece", cluster="ece")


class Collector:
    """Detects the live flow and keeps a cache of every FlowState section."""

    def __init__(self, config: Config, tools: Tools | None = None, ece_fake_source: Any = None) -> None:
        self.config = config
        self.tools = tools or Tools(config)
        self.ingress = IngressClient(config)
        self.redactor = Redactor()
        if ece_fake_source is None and config.ece_fake:
            from fake_ece import DemoFakeEce

            ece_fake_source = DemoFakeEce(config.ece_fake)
        self.ece = EceCollector(
            ece_url=config.env.get("ECE_URL"),
            ece_user=config.env.get("ECE_USER"),
            ece_password=config.env.get("ECE_PASSWORD"),
            deployment_selector=config.ece_deployment,
            state_dir=config.ece_state_dir,
            redactor=self.redactor,
            http_timeout=max(config.http_timeout, 4.0),
            fake_source=ece_fake_source,
        )
        self._lock = threading.Lock()
        self._epoch = 0
        self._flow: FlowSpec | None = None
        self._detected: dict[str, bool] = {name: False for name in KNOWN_FLOWS}
        self._detect_errors: list[str] = []
        self._detected_at = 0.0
        self._misses = 0
        self._passwords: dict[str, tuple[str, float]] = {}
        self._helm_history: dict[tuple[str, str], tuple[tuple[Any, ...], Any]] = {}
        self._sections: dict[str, _Section] = {}
        for name, interval, fetch in (
            ("nodes", 5.0, self._fetch_nodes),
            ("stack", 2.0, self._fetch_stack),
            ("crs", 2.0, self._fetch_crs),
            ("events", 3.0, self._fetch_events),
            ("operator", 5.0, self._fetch_operator),
            ("ingress", 10.0, self._fetch_ingress),
            ("app", 3.0, self._fetch_app),
            ("argocd", 2.0, self._fetch_argocd),
            ("git", 10.0, self._fetch_git),
            ("helm", 8.0, self._fetch_helm),
            ("kubectl", 3.0, self._fetch_kubectl),
            ("ece", 2.5, self._fetch_ece),
            ("es_api", 2.5, self._fetch_es_api),
            ("kibana_api", 5.0, self._fetch_kibana_api),
            ("snapshots", 10.0, self._fetch_snapshots),
            ("app_stats", 5.0, self._fetch_app_stats),
        ):
            self._sections[name] = _Section(name, interval, fetch)

    # ── detection ──────────────────────────────────────────────────────────

    def detect(self) -> None:
        """Which flow's k3d cluster or ECE deployment exists and answers."""
        selector = self.config.flow_selector
        errors: list[str] = []
        found: dict[str, bool] = {name: False for name in KNOWN_FLOWS}

        if selector == "ece":
            # Explicit ECE path: skip Kubernetes probes; _fetch_ece collects state and errors.
            found["ece"] = True
            with self._lock:
                if (self._flow.name if self._flow else None) != "ece":
                    self._epoch += 1
                    for section in self._sections.values():
                        section.value, section.errors = None, []
                        section.fetched_at, section.done, section.in_flight = 0.0, False, False
                self._flow = ECE_FLOW_SPEC
                self._detected = found
                self._detect_errors = []
                self._detected_at = time.monotonic()
            return

        existing: set[str] | None = None
        res = self.tools.k3d_clusters()
        if res.ok:
            try:
                existing = {str(c.get("name")) for c in json.loads(res.out or "[]") if isinstance(c, dict)}
            except ValueError:
                errors.append("k3d cluster list: unreadable JSON; probing kube contexts instead")
        elif res.rc != 127:
            errors.append(f"k3d cluster list: {res.problem()}; probing kube contexts instead")

        k8s_specs = [s for s in self.config.flows if selector is None or s.name == selector]
        for spec in k8s_specs:
            if existing is not None and spec.cluster not in existing:
                continue
            probe = self.tools.kubectl_get(spec.context, ["--raw=/readyz"], timeout=3.0)
            found[spec.name] = probe.ok
            if not probe.ok and existing is not None:
                errors.append(f"{spec.name}: cluster {spec.cluster} exists but its API is not answering")

        ece_probe_errors: list[str] = []
        if selector is None and self.ece.configured:
            ece_live, _ece_state, ece_probe_errors = self.ece.probe(force_ece=False)
            found["ece"] = ece_live

        with self._lock:
            current = self._flow
            still_there = (
                current is not None
                and current.name != "ece"
                and (existing is None or current.cluster in existing)
            )
            if current is not None and still_there and not found.get(current.name) and self._misses < 1:
                # One missed probe is not a teardown; look again before going idle.
                self._misses += 1
                found[current.name] = True
                chosen: FlowSpec | None = current
            elif current is not None and current.name == "ece" and not found["ece"] and ece_probe_errors:
                # Keep the live ECE view up in degraded mode when a poll fails mid-session;
                # _fetch_ece will report the scrubbed error without duplicating it here.
                found["ece"] = True
                chosen = ECE_FLOW_SPEC
                ece_probe_errors = []
            else:
                self._misses = 0
                all_specs = [*k8s_specs, *([ECE_FLOW_SPEC] if selector is None else [])]
                live = [s for s in all_specs if found.get(s.name)]
                if current is not None and found.get(current.name):
                    chosen = current
                else:
                    chosen = live[0] if live else None
                if len(live) > 1:
                    errors.append(
                        "more than one flow cluster is up ("
                        + ", ".join(s.cluster for s in live)
                        + f"); showing {chosen.name if chosen else '?'}"
                    )
            if ece_probe_errors:
                errors.extend(short(self.redactor.text(e)) for e in ece_probe_errors)
            if (chosen.name if chosen else None) != (current.name if current else None):
                self._epoch += 1
                self._passwords.clear()
                self._helm_history.clear()
                for section in self._sections.values():
                    section.value, section.errors = None, []
                    section.fetched_at, section.done, section.in_flight = 0.0, False, False
            self._flow = chosen
            self._detected = found
            self._detect_errors = errors
            self._detected_at = time.monotonic()

    @property
    def flow(self) -> FlowSpec | None:
        with self._lock:
            return self._flow

    def detect_age(self) -> float:
        with self._lock:
            return time.monotonic() - self._detected_at if self._detected_at else float("inf")

    # ── scheduling ─────────────────────────────────────────────────────────

    def _enabled(self, name: str, flow: FlowSpec) -> bool:
        if flow.name == "ece":
            return name == "ece"
        if name == "ece":
            return False
        if name in ("argocd", "git"):
            return flow.argocd_ns is not None
        return True

    def tick(self, executor: Executor) -> None:
        """Start every section that is due and not already being read."""
        now = time.monotonic()
        with self._lock:
            flow, epoch = self._flow, self._epoch
            if flow is None:
                return
            due = [
                s
                for s in self._sections.values()
                if self._enabled(s.name, flow) and not s.in_flight and now - s.fetched_at >= s.interval
            ]
            for section in due:
                section.in_flight = True
        for section in due:
            executor.submit(self._run, section, flow, epoch)

    def _run(self, section: _Section, flow: FlowSpec, epoch: int) -> None:
        value: Any = None
        errors: list[str]
        try:
            value, errors = section.fetch(flow)
        except CollectError as exc:
            errors = [str(exc)]
        except Exception as exc:  # noqa: BLE001 - a collector must never take the bridge down
            errors = [f"{section.name}: {type(exc).__name__}: {exc}"]
        with self._lock:
            if epoch != self._epoch:
                return
            section.value = value
            section.errors = [short(self.redactor.text(e)) for e in errors]
            section.fetched_at = time.monotonic()
            section.in_flight = False
            section.done = True

    def refresh_all(self) -> None:
        """Detect, then read every section once, in dependency order (tests, --once)."""
        self.detect()
        with self._lock:
            flow, epoch = self._flow, self._epoch
        if flow is None:
            return
        for section in self._sections.values():
            if self._enabled(section.name, flow):
                self._run(section, flow, epoch)

    def settled(self) -> bool:
        """True once every enabled section has been read at least once."""
        with self._lock:
            flow = self._flow
            if flow is None:
                return self._detected_at > 0
            return all(s.done for s in self._sections.values() if self._enabled(s.name, flow))

    def _value(self, name: str) -> Any:
        with self._lock:
            return self._sections[name].value

    # ── section readers ────────────────────────────────────────────────────

    def _fetch_nodes(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        return build_nodes(self.tools.kubectl_json(flow.context, ["nodes"])), []

    def _fetch_stack(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        doc = self.tools.kubectl_json(flow.context, ["-n", flow.stack_ns, "pods,statefulsets.apps"])
        kinds = split_kinds(doc)
        return {"pods": kinds.get("Pod", []), "statefulsets": kinds.get("StatefulSet", [])}, []

    def _fetch_crs(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        # Separate reads: either CRD may be missing while the cluster is being built,
        # and a problem reading one must not hide the other.
        errors: list[str] = []
        docs: dict[str, Any] = {}
        for key, resource in (
            ("elasticsearch", "elasticsearches.elasticsearch.k8s.elastic.co"),
            ("kibana", "kibanas.kibana.k8s.elastic.co"),
        ):
            try:
                docs[key] = self.tools.kubectl_json(flow.context, ["-n", flow.stack_ns, resource])
            except CollectError as exc:
                docs[key] = None
                errors.append(str(exc))
        return {
            "elasticsearch": sorted(split_kinds(docs["elasticsearch"]).get("Elasticsearch", []), key=_name),
            "kibana": sorted(split_kinds(docs["kibana"]).get("Kibana", []), key=_name),
        }, errors

    def _fetch_events(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        doc = self.tools.kubectl_json(flow.context, ["-n", flow.stack_ns, "events"])
        events, latest = build_k8s_events(doc)
        return {"events": self.redactor.deep(events), "pods": latest}, []

    def _fetch_operator(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        doc = self.tools.kubectl_json(
            flow.context, ["-n", flow.operator_ns, "pods,statefulsets.apps,deployments.apps"]
        )
        return build_operator(flow.operator_ns, doc), []

    def _fetch_ingress(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        ingresses = self.tools.kubectl_json(flow.context, ["-A", "ingresses.networking.k8s.io"])
        pods = self.tools.kubectl_json(flow.context, ["-n", flow.ingress_ns, "pods"])
        if not (ingresses or {}).get("items") and not (pods or {}).get("items"):
            return None, []
        return build_ingress(ingresses, pods), []

    def _fetch_app(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        doc = self.tools.kubectl_json(flow.context, ["-n", flow.app_ns, "deployments.apps,configmaps"])
        return build_app(flow, doc), []

    def _fetch_argocd(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        doc = self.tools.kubectl_json(
            flow.context,
            ["-n", str(flow.argocd_ns), "applications.argoproj.io", flow.argocd_app],
        )
        if not isinstance(doc, dict) or doc.get("kind") != "Application":
            return None, []
        # Application status omits waves for hooks; read the chart's live annotations.
        hook_objects = {}
        try:
            hook_objects = self.tools.kubectl_json(
                flow.context, ["-n", flow.stack_ns, "jobs.batch,configmaps",
                               "-l", f"app.kubernetes.io/instance={flow.argocd_app}"],
            ) or {}
        except CollectError:
            pass  # Keep the application state even if the hook metadata is unavailable.
        return build_argocd(doc, hook_objects.get("items")), []

    def _fetch_git(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        return {"scratchBranches": self.tools.git_scratch_branches()}, []

    def _fetch_kubectl(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        if flow.name != "kubectl" or self.config.kubectl_state_dir is None:
            return None, []
        return self.redactor.deep(build_kubectl(self.config.kubectl_state_dir, self.config.repo_root)), []

    def _fetch_ece(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        if flow.name != "ece":
            return None, []
        return self.ece.collect(include_stopped=self.config.flow_selector == "ece")

    def _fetch_helm(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        if flow.name == "kubectl":
            return None, []  # Nothing on the kubectl path is a Helm release.
        res = self.tools.helm_list(flow.context)
        if not res.ok:
            raise CollectError(f"helm list: {res.problem()}")
        try:
            releases = json.loads(res.out or "[]")
        except ValueError as exc:
            raise CollectError("helm list: unreadable JSON") from exc
        errors: list[str] = []
        histories: dict[tuple[str, str], Any] = {}
        wanted = [r for r in releases if isinstance(r, dict) and r.get("name")]
        # The stack and operator first: those are the releases an upgrade touches.
        wanted.sort(key=lambda r: (r.get("namespace") not in (flow.stack_ns, flow.operator_ns), str(r.get("name"))))
        for rel in wanted[:MAX_HELM_HISTORY_RELEASES]:
            key = (str(rel["name"]), str(rel.get("namespace") or ""))
            stamp = (rel.get("revision"), rel.get("status"), rel.get("updated"))
            cached = self._helm_history.get(key)
            if cached and cached[0] == stamp:
                histories[key] = cached[1]
                continue
            hist = self.tools.helm(
                flow.context,
                "history",
                [key[0], "-n", key[1], "--max", str(HELM_HISTORY_MAX), "-o", "json"],
            )
            if not hist.ok:
                errors.append(f"helm history {key[0]}: {hist.problem()}")
                continue
            try:
                histories[key] = json.loads(hist.out or "[]")
            except ValueError:
                errors.append(f"helm history {key[0]}: unreadable JSON")
                continue
            self._helm_history[key] = (stamp, histories[key])
        return self.redactor.deep(build_helm(releases, histories)), errors

    # Reads through ingress need the route table and, for Elasticsearch, the password.

    def _route(self, service: str) -> tuple[str, str] | None:
        ingress = self._value("ingress")
        for entry in (ingress or {}).get("hosts") or []:
            if entry["service"] == service:
                return entry["host"], entry["url"].split("://", 1)[0]
        return None

    def _es_password(self, flow: FlowSpec, es_name: str) -> str | None:
        with self._lock:
            cached = self._passwords.get(es_name)
        if cached and time.monotonic() - cached[1] < 120:
            return cached[0]
        password: str | None = None
        try:
            doc = self.tools.kubectl_json(
                flow.context, ["-n", flow.stack_ns, "secret", f"{es_name}-es-elastic-user"]
            )
            raw = ((doc or {}).get("data") or {}).get("elastic")
            if raw:
                password = base64.b64decode(raw).decode("utf-8", errors="replace").strip()
        except (CollectError, ValueError):
            password = None
        if not password:
            for candidate in (
                self.config.repo_root / "generated" / ("es_pass" if es_name == "es01" else f"{es_name}_pass"),
                self.config.repo_root / "generated" / flow.name / f"{es_name}_pass",
            ):
                try:
                    password = candidate.read_text(encoding="utf-8").strip() or None
                except OSError:
                    password = None
                if password:
                    break
        if password:
            self.redactor.add(password)
            with self._lock:
                self._passwords[es_name] = (password, time.monotonic())
        return password

    def _forget_password(self, es_name: str) -> None:
        with self._lock:
            self._passwords.pop(es_name, None)

    def _es_names(self) -> list[str]:
        return [_name(cr) for cr in (self._value("crs") or {}).get("elasticsearch") or []]

    def _es_get(self, flow: FlowSpec, es_name: str, path: str) -> Any:
        route = self._route(f"{es_name}-es-http")
        if route is None:
            raise CollectError(f"{es_name}: no ingress route")
        password = self._es_password(flow, es_name)
        if not password:
            raise CollectError(f"{es_name}: elastic user password not available yet")
        try:
            return self.ingress.get_json(route[0], path, scheme=route[1], auth=("elastic", password))
        except HttpStatusError as exc:
            if exc.status in (401, 403):
                self._forget_password(es_name)
            raise

    def _fetch_es_api(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        out: dict[str, Any] = {}
        errors: list[str] = []
        for es_name in self._es_names():
            if self._route(f"{es_name}-es-http") is None:
                continue
            try:
                health = self._es_get(flow, es_name, "/_cluster/health")
            except CollectError as exc:
                errors.append(f"elasticsearch {es_name} API: {exc}")
                continue
            api: dict[str, Any] = {"health": health}
            try:
                nodes = self._es_get(
                    flow, es_name, "/_nodes?filter_path=nodes.*.name,nodes.*.version,nodes.*.roles"
                )
                api["nodes"] = {
                    str(n.get("name")): {"version": n.get("version"), "roles": n.get("roles") or []}
                    for n in ((nodes or {}).get("nodes") or {}).values()
                    if isinstance(n, dict)
                }
                master = self._es_get(flow, es_name, "/_cat/master?format=json&h=node")
                api["master"] = (master[0] or {}).get("node") if isinstance(master, list) and master else None
                allocation = self._es_get(flow, es_name, "/_cat/allocation?format=json&h=node,shards")
                api["shards"] = {
                    str(row.get("node")): _int(row.get("shards"))
                    for row in allocation or []
                    if isinstance(row, dict) and row.get("node") and row.get("node") != "UNASSIGNED"
                }
                settings = self._es_get(
                    flow,
                    es_name,
                    "/_cluster/settings?flat_settings=true&filter_path="
                    "persistent.cluster.routing.allocation.enable,transient.cluster.routing.allocation.enable",
                )
                key = "cluster.routing.allocation.enable"
                api["allocation"] = (
                    ((settings or {}).get("transient") or {}).get(key)
                    or ((settings or {}).get("persistent") or {}).get(key)
                    or "all"
                )
                count = self._es_get(flow, es_name, "/_cat/count?format=json&h=count")
                if isinstance(count, list) and count:
                    api["docs"] = _int((count[0] or {}).get("count"))
            except CollectError as exc:
                errors.append(f"elasticsearch {es_name} API: {exc}")
            out[es_name] = api
        return out, errors

    def _fetch_kibana_api(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        kibanas = (self._value("crs") or {}).get("kibana") or []
        if not kibanas:
            return None, []
        kb = kibanas[0]
        route = self._route(f"{_name(kb)}-kb-http")
        es_ref = ((kb.get("spec") or {}).get("elasticsearchRef") or {}).get("name") or next(
            iter(self._es_names()), ""
        )
        if route is None or not es_ref:
            return None, []
        password = self._es_password(flow, es_ref)
        if not password:
            return None, []
        try:
            doc = self.ingress.get_json(
                route[0], "/api/status", scheme=route[1], auth=("elastic", password)
            )
        except CollectError as exc:
            return None, [f"kibana {_name(kb)} API: {exc}"]
        overall = ((doc or {}).get("status") or {}).get("overall") or {}
        return {
            "health": kibana_level_to_health(overall.get("level") or overall.get("state")),
            "version": ((doc or {}).get("version") or {}).get("number"),
        }, []

    def _fetch_snapshots(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        names = self._es_names()
        if not names or self._route(f"{names[0]}-es-http") is None:
            return None, []
        es_name = names[0]
        try:
            repos = self._es_get(flow, es_name, "/_snapshot")
        except CollectError as exc:
            return None, [f"snapshots: {exc}"]
        repo_names = sorted(repos) if isinstance(repos, dict) else []
        if not repo_names:
            return build_snapshots(None, None), []
        repository = "minio-s3" if "minio-s3" in repo_names else repo_names[0]
        try:
            listing = self._es_get(
                flow,
                es_name,
                f"/_snapshot/{repository}/*?sort=start_time&order=desc&size=1&ignore_unavailable=true",
            )
        except CollectError as exc:
            return build_snapshots(repository, None), [f"snapshots: {exc}"]
        return build_snapshots(repository, listing), []

    def _fetch_app_stats(self, flow: FlowSpec) -> tuple[Any, list[str]]:
        route = self._route(flow.app_name)
        if route is None or self._value("app") is None:
            return None, []
        try:
            stats = self.ingress.get_json(route[0], "/stats", scheme=route[1])
        except CollectError as exc:
            return None, [f"app stats: {exc}"]
        return trim_app_stats(stats), []

    # ── assembly ───────────────────────────────────────────────────────────

    def snapshot(self) -> dict[str, Any]:
        """FlowState without `run`, built from whatever the cache holds now."""
        with self._lock:
            flow = self._flow
            detected = dict(self._detected)
            errors = list(self._detect_errors)
            values = {name: s.value for name, s in self._sections.items()}
            for section in self._sections.values():
                errors.extend(section.errors)

        state: dict[str, Any] = {
            "v": 1,
            "generatedAt": now_iso(),
            "mode": "live" if flow else "idle",
            "flow": flow.name if flow else None,
            "detected": detected,
            "cluster": None,
            "operator": None,
            "elasticsearch": [],
            "kibana": None,
            "ingress": None,
            "app": None,
            "snapshots": None,
            "helm": None,
            "argocd": None,
            "git": None,
            "events": [],
            "run": None,
            "errors": errors,
        }
        if flow is None:
            if self.ece.last_degraded_state is not None:
                state["ece"] = self.ece.last_degraded_state
            return state

        if flow.name == "ece":
            state["ece"] = values["ece"] if values["ece"] is not None else self.ece.empty_state()
            return state

        stack = values["stack"] or {}
        pods = stack.get("pods") or []
        crs = values["crs"] or {}
        event_info = values["events"] or {}
        pod_events = event_info.get("pods") or {}
        es_api = values["es_api"] or {}

        state["cluster"] = {"name": flow.cluster, "context": flow.context, "nodes": values["nodes"] or []}
        state["operator"] = values["operator"]
        state["elasticsearch"] = [
            build_elasticsearch(cr, pods, es_api.get(_name(cr)), pod_events)
            for cr in crs.get("elasticsearch") or []
        ]
        kibanas = crs.get("kibana") or []
        if kibanas:
            state["kibana"] = build_kibana(kibanas[0], pods, values["kibana_api"], pod_events)
        state["ingress"] = values["ingress"]
        app = values["app"]
        if app is not None:
            app = dict(app)
            stats = values["app_stats"]
            if stats is not None:
                app["stats"] = stats
                if app["trafficMode"] is None and stats.get("mode") in ("peak", "offpeak", "pause"):
                    app["trafficMode"] = stats["mode"]
        state["app"] = app
        state["snapshots"] = values["snapshots"]
        state["helm"] = values["helm"]
        if flow.name == "kubectl":
            state["kubectl"] = values["kubectl"]
        state["events"] = event_info.get("events") or []
        if flow.argocd_ns is not None:
            state["argocd"] = values["argocd"]
            git = values["git"]
            if git is not None or values["argocd"] is not None:
                state["git"] = {
                    "targetRevision": (values["argocd"] or {}).get("targetRevision") or "",
                    "scratchBranches": (git or {}).get("scratchBranches") or [],
                }
        return state
