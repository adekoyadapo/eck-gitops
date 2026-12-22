#!/usr/bin/env python3
"""Flow bridge: live cluster state and step events for the upgrade visualisation.

Serves the API of docs/flow/CONTRACT.md on loopback (127.0.0.1 and ::1, port
8098 by default) together with the built UI from ui/flow/dist. Python standard
library only. Strictly read-only towards clusters: `kubectl get`, `helm
list/history` and HTTP GET.

    python3 tools/flow/bridge.py                       # serve
    python3 tools/flow/bridge.py --once                # print the current FlowState
    python3 tools/flow/bridge.py --validate <file>     # check a FlowState / Replay / events file
    python3 tools/flow/bridge.py record start|stop|status
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import errno
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import http.client
import json
import mimetypes
import os
from pathlib import Path
import queue
import re
import signal
import socket
import sys
import threading
import time
from typing import Any
from urllib.parse import parse_qs, unquote, urlparse

FLOW_DIR = Path(__file__).resolve().parent
if str(FLOW_DIR) not in sys.path:
    sys.path.insert(0, str(FLOW_DIR))

import flow_contract  # noqa: E402
from flow_collect import Collector, Config, now_iso  # noqa: E402
from flow_record import Recorder, RecordingError, ReplayStore  # noqa: E402
from flow_runs import EventTail  # noqa: E402

DEFAULT_PORT = 8098
STATE_RESEND_SECONDS = 5.0
PING_SECONDS = 15.0
DETECT_SECONDS = 3.0
HOST_HEADER_RE = re.compile(r"^(localhost|127\.0\.0\.1|\[::1\])(?::(\d{1,5}))?$", re.IGNORECASE)

NO_UI_PAGE = """<!doctype html>
<meta charset="utf-8">
<title>Flow bridge</title>
<pre>
Flow bridge is running, but the UI has not been built yet.

Build it, then reload this page:

    make flow            # builds ui/flow when it is missing or stale
    # or by hand:
    cd ui/flow && npm install && npm run build

The API works without it:

    GET /api/flow/health
    GET /api/flow/state
    GET /api/flow/events?after=&lt;seq&gt;
    GET /api/flow/stream
    GET /api/flow/replays

See docs/flow/README.md.
</pre>
"""


# ── Request checks (same rules as tools/console/server.py) ──────────────────


def is_local_host_header(host: str | None) -> bool:
    """True only when the HTTP Host header names loopback."""
    if not host or not isinstance(host, str):
        return False
    match = HOST_HEADER_RE.fullmatch(host.strip())
    if not match:
        return False
    if match.group(2) is not None and not 1 <= int(match.group(2)) <= 65535:
        return False
    return True


def is_local_origin(origin: str | None) -> bool:
    """Reject browser Origin/Referer headers from non-local hosts."""
    if not origin:
        return True
    try:
        parsed = urlparse(origin.strip())
    except ValueError:
        return False
    if parsed.scheme not in ("http", "https"):
        return False
    return (parsed.hostname or "").lower() in ("localhost", "127.0.0.1", "::1")


def is_allowed_fetch_site(sec_fetch_site: str | None) -> bool:
    """Reject cross-site browser Fetch Metadata on state-changing requests."""
    if not sec_fetch_site:
        return True
    return sec_fetch_site.strip().lower() in ("same-origin", "same-site", "none")


# ── The bridge: collectors + events + recorder behind one cached state ──────


class Bridge:
    def __init__(self, config: Config, *, poll_seconds: float = 1.0, event_poll_seconds: float = 0.25) -> None:
        self.config = config
        self.poll_seconds = poll_seconds
        self.event_poll_seconds = event_poll_seconds
        self.collector = Collector(config)
        self.tail = EventTail(config.events_file, sanitize=self.collector.redactor.deep)
        self.store = ReplayStore(config.replays_dir)
        self.recorder = Recorder(self.store, self.collector.redactor.deep)
        self.last_recording: dict[str, Any] | None = None

        self._publish_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._state: dict[str, Any] | None = None
        self._state_key = ""
        self._subscribers: list[queue.Queue[tuple[str, dict[str, Any]]]] = []
        self._ready = threading.Event()
        self._stop = threading.Event()
        self._threads: list[threading.Thread] = []
        self._executor: ThreadPoolExecutor | None = None
        self._detecting = threading.Lock()

    # ── lifecycle ──────────────────────────────────────────────────────────

    def start(self) -> None:
        self._executor = ThreadPoolExecutor(max_workers=8, thread_name_prefix="flow-collect")
        for name, target in (("flow-collect-loop", self._collect_loop), ("flow-event-loop", self._event_loop)):
            thread = threading.Thread(target=target, name=name, daemon=True)
            thread.start()
            self._threads.append(thread)

    def stop(self) -> None:
        self._stop.set()
        for thread in self._threads:
            thread.join(timeout=3.0)
        if self._executor is not None:
            self._executor.shutdown(wait=False, cancel_futures=True)
        self.tail.close()
        try:
            self.last_recording = self.recorder.stop(self._state)
        except RecordingError:
            pass

    def _collect_loop(self) -> None:
        assert self._executor is not None
        while not self._stop.is_set():
            if self.collector.detect_age() >= DETECT_SECONDS:
                self._executor.submit(self._detect)
            self.collector.tick(self._executor)
            self._publish()
            if not self._ready.is_set() and self.collector.settled():
                self._publish()
                self._ready.set()
            self._stop.wait(self.poll_seconds if self._ready.is_set() else 0.1)

    def _detect(self) -> None:
        if not self._detecting.acquire(blocking=False):
            return
        try:
            self.collector.detect()
        except Exception as exc:  # noqa: BLE001 - detection must never kill the loop
            sys.stderr.write(f"[flow] detection failed: {exc!r}\n")
        finally:
            self._detecting.release()

    def _event_loop(self) -> None:
        revision = self.tail.revision
        while not self._stop.is_set():
            try:
                fresh = self.tail.poll()
            except Exception as exc:  # noqa: BLE001
                sys.stderr.write(f"[flow] reading events failed: {exc!r}\n")
                fresh = []
            if fresh:
                self._fan_out_events(fresh)
            # The run can change without a new event: the events file was
            # replaced, or a run whose events vanished was given up as lost.
            if fresh or self.tail.revision != revision:
                revision = self.tail.revision
                self._publish()
            self._stop.wait(self.event_poll_seconds)

    def _fan_out_events(self, events: list[dict[str, Any]]) -> None:
        with self._state_lock:
            subscribers = list(self._subscribers)
        for event in events:
            self.recorder.on_event(event)
            for sub in subscribers:
                sub.put(("flow", event))

    def refresh(self) -> dict[str, Any]:
        """Read everything once, synchronously (tests and --once)."""
        fresh = self.tail.poll()
        if fresh:
            self._fan_out_events(fresh)
        self.collector.refresh_all()
        self._publish()
        self._ready.set()
        return self.state(wait=0)

    # ── state ──────────────────────────────────────────────────────────────

    def _publish(self) -> None:
        with self._publish_lock:
            state = self.collector.snapshot()
            state["run"] = self.tail.current_run()
            key = json.dumps({k: v for k, v in state.items() if k != "generatedAt"}, sort_keys=True)
            with self._state_lock:
                changed = key != self._state_key
                self._state, self._state_key = state, key
                subscribers = list(self._subscribers) if changed else []
            for sub in subscribers:
                sub.put(("state", state))
            finished = self.recorder.on_state(state)
            if finished is not None:
                self.last_recording = finished

    def state(self, wait: float = 3.0) -> dict[str, Any]:
        """The cached FlowState. Only the very first call may wait, briefly, for
        detection to finish, so a UI loading at startup is not told `idle` early."""
        if wait > 0 and not self._ready.is_set():
            self._ready.wait(wait)
        with self._state_lock:
            if self._state is not None:
                return self._state
        state = self.collector.snapshot()
        state["run"] = self.tail.current_run()
        return state

    def subscribe(self) -> "queue.Queue[tuple[str, dict[str, Any]]]":
        sub: queue.Queue[tuple[str, dict[str, Any]]] = queue.Queue()
        with self._state_lock:
            self._subscribers.append(sub)
        return sub

    def unsubscribe(self, sub: "queue.Queue[tuple[str, dict[str, Any]]]") -> None:
        with self._state_lock:
            if sub in self._subscribers:
                self._subscribers.remove(sub)

    # ── recording ──────────────────────────────────────────────────────────

    def record_start(self, title: str | None = None, replay_id: str | None = None, auto_stop: bool = True) -> dict[str, Any]:
        state = self.state(wait=0)
        run = state.get("run") or {}
        events = self.tail.run_events(run["id"]) if run.get("status") == "running" else []
        return self.recorder.start(state, events, title=title, replay_id=replay_id, auto_stop=auto_stop)

    def record_stop(self) -> dict[str, Any]:
        self.last_recording = self.recorder.stop(self.state(wait=0))
        return self.last_recording

    def record_status(self) -> dict[str, Any]:
        status = self.recorder.status()
        if not status["recording"] and self.last_recording is not None:
            status["last"] = self.last_recording
        return status


# ── HTTP ────────────────────────────────────────────────────────────────────


class FlowHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, address: tuple[str, int], handler: type[BaseHTTPRequestHandler], bridge: Bridge) -> None:
        self.bridge = bridge
        super().__init__(address, handler)


class FlowHTTPServerV6(FlowHTTPServer):
    address_family = socket.AF_INET6

    def server_bind(self) -> None:
        if hasattr(socket, "IPV6_V6ONLY"):
            try:
                self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            except OSError:
                pass
        super().server_bind()


class DualStackServer:
    """IPv4 (127.0.0.1) and IPv6 (::1) loopback listeners sharing one bridge."""

    def __init__(self, ipv4: FlowHTTPServer, ipv6: FlowHTTPServerV6 | None) -> None:
        self._servers: list[FlowHTTPServer] = [ipv4] + ([ipv6] if ipv6 is not None else [])
        self.bridge = ipv4.bridge
        self._threads: list[threading.Thread] = []

    @property
    def server_address(self) -> tuple[str, int]:
        host, port = self._servers[0].server_address[:2]
        return str(host), int(port)

    @property
    def addresses(self) -> list[tuple[str, int]]:
        return [(str(s.server_address[0]), int(s.server_address[1])) for s in self._servers]

    def serve_forever(self, poll_interval: float = 0.5) -> None:
        for extra in self._servers[1:]:
            thread = threading.Thread(
                target=extra.serve_forever, kwargs={"poll_interval": poll_interval}, daemon=True
            )
            thread.start()
            self._threads.append(thread)
        self._servers[0].serve_forever(poll_interval=poll_interval)
        for thread in self._threads:
            thread.join(timeout=2.0)

    def shutdown(self) -> None:
        for server in self._servers:
            server.shutdown()

    def server_close(self) -> None:
        for server in self._servers:
            server.server_close()


class FlowHandler(BaseHTTPRequestHandler):
    server: FlowHTTPServer
    protocol_version = "HTTP/1.1"
    timeout = 30

    def log_message(self, fmt: str, *args: object) -> None:
        return

    # ── plumbing ───────────────────────────────────────────────────────────

    def send_response(self, code: int, message: str | None = None) -> None:
        self._response_started = True
        super().send_response(code, message)

    def _cors(self) -> None:
        origin = self.headers.get("Origin")
        if origin and is_local_origin(origin):
            self.send_header("Access-Control-Allow-Origin", origin)
            self.send_header("Vary", "Origin")

    def _send_bytes(self, code: int, body: bytes, content_type: str, cache: str = "no-store") -> None:
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Cache-Control", cache)
        self.send_header("X-Content-Type-Options", "nosniff")
        self._cors()
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _send_json(self, code: int, payload: Any) -> None:
        self._send_bytes(code, json.dumps(payload).encode("utf-8"), "application/json; charset=utf-8")

    def _drain_body(self) -> None:
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            return
        if 0 < length <= 65536:
            try:
                self.rfile.read(length)
            except OSError:
                pass

    def _check_local(self, *, state_changing: bool = False) -> bool:
        """Loopback Host always; a present Origin must be local; POSTs also get
        the Fetch Metadata and Referer checks."""
        problem = None
        if not is_local_host_header(self.headers.get("Host")):
            problem = "non-local Host header rejected"
        elif not is_local_origin(self.headers.get("Origin")):
            problem = "non-local Origin rejected"
        elif state_changing and not is_allowed_fetch_site(self.headers.get("Sec-Fetch-Site")):
            problem = "cross-site request rejected"
        elif state_changing and not is_local_origin(self.headers.get("Referer")):
            problem = "non-local Referer rejected"
        if problem is None:
            return True
        if state_changing:
            self._drain_body()
        self._send_json(HTTPStatus.FORBIDDEN, {"error": problem})
        return False

    def _fail(self, exc: Exception) -> None:
        sys.stderr.write(f"[flow] unhandled error on {self.command} {self.path}: {exc!r}\n")
        if getattr(self, "_response_started", False):
            self.close_connection = True
            return
        try:
            self._send_json(HTTPStatus.INTERNAL_SERVER_ERROR, {"error": f"Internal server error: {exc}"})
        except OSError:
            pass

    @staticmethod
    def _int_param(query: dict[str, list[str]], key: str) -> int | None:
        try:
            return int(query[key][0])
        except (KeyError, IndexError, ValueError):
            return None

    # ── routes ─────────────────────────────────────────────────────────────

    def do_GET(self) -> None:  # noqa: N802
        self._response_started = False
        try:
            if not self._check_local():
                return
            parsed = urlparse(self.path)
            path = parsed.path
            query = parse_qs(parsed.query or "")
            bridge = self.server.bridge

            if path == "/api/flow/health":
                self._send_json(HTTPStatus.OK, {"ok": True, "service": "flow-bridge", "pid": os.getpid()})
            elif path == "/api/flow/state":
                self._send_json(HTTPStatus.OK, bridge.state())
            elif path == "/api/flow/events":
                after = self._int_param(query, "after") or 0
                events = bridge.tail.events_after(after, self._int_param(query, "gen"))
                self._send_json(
                    HTTPStatus.OK,
                    {"events": events, "generation": bridge.tail.generation, "lastSeq": bridge.tail.last_seq},
                )
            elif path == "/api/flow/stream":
                after = self._int_param(query, "after")
                if after is None:
                    try:
                        after = int(self.headers.get("Last-Event-ID", ""))
                    except ValueError:
                        after = None
                self._stream(after)
            elif path == "/api/flow/replays":
                self._send_json(HTTPStatus.OK, {"replays": bridge.store.list()})
            elif path.startswith("/api/flow/replays/"):
                body = bridge.store.load_bytes(unquote(path[len("/api/flow/replays/") :]).strip("/"))
                if body is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "replay not found"})
                else:
                    self._send_bytes(HTTPStatus.OK, body, "application/json; charset=utf-8")
            elif path == "/api/flow/record":
                self._send_json(HTTPStatus.OK, bridge.record_status())
            elif path == "/api" or path.startswith("/api/"):
                self._send_json(HTTPStatus.NOT_FOUND, {"error": "not found"})
            else:
                self._static(path)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:  # noqa: BLE001
            self._fail(exc)

    def do_OPTIONS(self) -> None:  # noqa: N802
        self._response_started = False
        try:
            if not self._check_local():
                return
            self.send_response(HTTPStatus.NO_CONTENT)
            self._cors()
            self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            self.send_header("Access-Control-Allow-Headers", "Content-Type, Last-Event-ID")
            self.send_header("Access-Control-Max-Age", "600")
            self.send_header("Content-Length", "0")
            self.end_headers()
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:  # noqa: BLE001
            self._fail(exc)

    def do_POST(self) -> None:  # noqa: N802
        self._response_started = False
        try:
            if not self._check_local(state_changing=True):
                return
            path = urlparse(self.path).path
            bridge = self.server.bridge

            if path == "/api/flow/record/start":
                try:
                    body = self._read_json()
                    status = bridge.record_start(
                        title=body.get("title") if isinstance(body.get("title"), str) else None,
                        replay_id=body.get("id") if isinstance(body.get("id"), str) else None,
                        auto_stop=body.get("auto", True) is not False,
                    )
                    self._send_json(HTTPStatus.ACCEPTED, status)
                except ValueError as exc:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
                except RecordingError as exc:
                    code = HTTPStatus.CONFLICT if "already" in str(exc) else HTTPStatus.BAD_REQUEST
                    self._send_json(code, {"error": str(exc)})
            elif path == "/api/flow/record/stop":
                self._drain_body()
                try:
                    self._send_json(HTTPStatus.OK, bridge.record_stop())
                except RecordingError as exc:
                    self._send_json(HTTPStatus.CONFLICT, {"error": str(exc)})
            else:
                self._drain_body()
                self._send_json(HTTPStatus.NOT_FOUND, {"error": "not found"})
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:  # noqa: BLE001
            self._fail(exc)

    def _read_json(self) -> dict[str, Any]:
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError as exc:
            raise ValueError("Invalid Content-Length") from exc
        if length < 0 or length > 65536:
            raise ValueError("Request body too large")
        raw = self.rfile.read(length) if length else b"{}"
        try:
            parsed = json.loads(raw.decode("utf-8") or "{}")
        except ValueError as exc:
            raise ValueError("Invalid JSON body") from exc
        if not isinstance(parsed, dict):
            raise ValueError("JSON body must be an object")
        return parsed

    # ── Server-Sent Events ─────────────────────────────────────────────────

    def _sse(self, event: str, data: dict[str, Any], event_id: int | None = None) -> None:
        head = f"event: {event}\n" + (f"id: {event_id}\n" if event_id is not None else "")
        self.wfile.write(f"{head}data: {json.dumps(data)}\n\n".encode("utf-8"))
        self.wfile.flush()

    def _stream(self, after: int | None) -> None:
        bridge = self.server.bridge
        sub = bridge.subscribe()
        # A stuck client is dropped once a write has been blocked this long.
        self.connection.settimeout(30.0)
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Accel-Buffering", "no")
        self._cors()
        self.send_header("Connection", "close")
        self.end_headers()
        try:
            self._sse("state", bridge.state())
            sent_seq, sent_gen = 0, bridge.tail.generation
            if after is not None:
                for event in bridge.tail.events_after(after):
                    self._sse("flow", event, event.get("seq"))
                    sent_seq = max(sent_seq, int(event.get("seq") or 0))
            last_state = last_ping = time.monotonic()
            while True:
                now = time.monotonic()
                wait = min(last_state + STATE_RESEND_SECONDS, last_ping + PING_SECONDS) - now
                try:
                    kind, payload = sub.get(timeout=max(0.05, wait))
                except queue.Empty:
                    kind, payload = "", {}
                if kind == "state":
                    self._sse("state", payload)
                    last_state = time.monotonic()
                elif kind == "flow":
                    seq = int(payload.get("seq") or 0)
                    # Skip what the backlog already delivered (same file, same lines).
                    if not (seq <= sent_seq and bridge.tail.generation == sent_gen):
                        self._sse("flow", payload, payload.get("seq"))
                now = time.monotonic()
                if now - last_state >= STATE_RESEND_SECONDS:
                    self._sse("state", bridge.state(wait=0))
                    last_state = now
                if now - last_ping >= PING_SECONDS:
                    self._sse("ping", {"ts": now_iso()})
                    last_ping = now
        except (BrokenPipeError, ConnectionResetError, TimeoutError, OSError):
            pass
        finally:
            self.close_connection = True
            bridge.unsubscribe(sub)

    # ── static UI ──────────────────────────────────────────────────────────

    def _static(self, path: str) -> None:
        dist = self.server.bridge.config.ui_dist
        index = dist / "index.html"
        if not index.is_file():
            self._send_bytes(HTTPStatus.OK, NO_UI_PAGE.encode("utf-8"), "text/html; charset=utf-8")
            return
        root = dist.resolve()
        rel = unquote(path).lstrip("/")
        target = (root / rel).resolve() if rel else index.resolve()
        inside = target == root or root in target.parents
        if inside and target.is_dir():
            target = target / "index.html"
        if inside and target.is_file():
            ctype = mimetypes.guess_type(target.name)[0] or "application/octet-stream"
            if ctype.startswith("text/") or ctype in ("application/javascript", "application/json"):
                ctype += "; charset=utf-8"
            # Hashed build assets never change; everything else is revalidated.
            cache = "public, max-age=31536000, immutable" if "/assets/" in f"/{rel}" else "no-cache"
            self._send_bytes(HTTPStatus.OK, target.read_bytes(), ctype, cache)
            return
        if Path(rel).suffix and not rel.endswith(".html"):
            # A missing asset is a 404; only page routes fall back to the app.
            self._send_bytes(HTTPStatus.NOT_FOUND, b"not found\n", "text/plain; charset=utf-8")
            return
        self._send_bytes(HTTPStatus.OK, index.read_bytes(), "text/html; charset=utf-8", "no-cache")


def create_server(
    repo_root: Path,
    port: int = DEFAULT_PORT,
    *,
    config: Config | None = None,
    enable_ipv6: bool = True,
    poll_seconds: float = 1.0,
    event_poll_seconds: float = 0.25,
) -> DualStackServer:
    config = config or Config.from_env(repo_root)
    bridge = Bridge(config, poll_seconds=poll_seconds, event_poll_seconds=event_poll_seconds)
    ipv4 = FlowHTTPServer(("127.0.0.1", port), FlowHandler, bridge)
    bound = int(ipv4.server_address[1])
    ipv6: FlowHTTPServerV6 | None = None
    if enable_ipv6 and socket.has_ipv6:
        try:
            ipv6 = FlowHTTPServerV6(("::1", bound), FlowHandler, bridge)
        except OSError as exc:
            # An explicit port that is taken on ::1 is an error; no IPv6 loopback is not.
            if port != 0 and exc.errno == errno.EADDRINUSE:
                ipv4.server_close()
                raise
            ipv6 = None
    return DualStackServer(ipv4, ipv6)


# ── CLI ─────────────────────────────────────────────────────────────────────


def cmd_validate(path: Path, strict: bool, kind: str | None) -> int:
    found, report = flow_contract.validate_file(path, kind)
    for line in report.errors:
        print(f"error   {line}")
    for line in report.warnings:
        print(f"warning {line}")
    failed = bool(report.errors) or (strict and bool(report.warnings))
    label = {"replay": "Replay", "state": "FlowState", "events": "FlowEvent list", "event": "FlowEvent"}.get(
        found, found
    )
    verdict = "INVALID" if failed else "valid"
    print(
        f"{path}: {verdict} {label} "
        f"({len(report.errors)} error(s), {len(report.warnings)} warning(s))"
    )
    return 1 if failed else 0


def cmd_record(action: str, port: int, title: str | None, replay_id: str | None, auto: bool) -> int:
    host = f"127.0.0.1:{port}"
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    try:
        if action == "status":
            conn.request("GET", "/api/flow/record", headers={"Host": host})
        else:
            payload: dict[str, Any] = {}
            if action == "start":
                payload = {"auto": auto}
                if title:
                    payload["title"] = title
                if replay_id:
                    payload["id"] = replay_id
            conn.request(
                "POST",
                f"/api/flow/record/{action}",
                body=json.dumps(payload),
                headers={"Host": host, "Content-Type": "application/json"},
            )
        resp = conn.getresponse()
        data = json.loads(resp.read().decode("utf-8") or "{}")
    except (OSError, ValueError) as exc:
        print(f"Flow bridge is not answering on http://{host} ({exc}). Start it with: make flow", file=sys.stderr)
        return 1
    finally:
        conn.close()

    if resp.status >= 400:
        print(f"record {action}: {data.get('error', resp.status)}", file=sys.stderr)
        return 1
    if action == "start":
        how = "stops by itself after the run ends" if data.get("autoStop") else "runs until stopped"
        print(f"Recording started at {data.get('startedAt')} ({how}). Stop with: make flow-record-stop")
    elif action == "stop":
        if data.get("saved"):
            meta = data["replay"]
            print(
                f"Saved {data['path']} ({data['frames']} frames, {data['events']} events, "
                f"{data['bytes'] / 1024:.0f} KiB, {meta['durationMs'] / 1000:.0f}s, outcome {meta['outcome']})"
            )
        else:
            print(f"Nothing saved: {data.get('reason')}")
            return 1
    else:
        print(json.dumps(data, indent=2))
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Flow bridge for the upgrade visualisation (loopback only, read-only towards clusters)"
    )
    parser.add_argument("command", nargs="?", default="serve", choices=("serve", "record"))
    parser.add_argument("action", nargs="?", choices=("start", "stop", "status"))
    parser.add_argument("--port", type=int, default=int(os.environ.get("FLOW_PORT") or DEFAULT_PORT))
    parser.add_argument("--repo-root", type=Path, default=FLOW_DIR.parents[1])
    parser.add_argument(
        "--flow",
        choices=("auto", *flow_contract.FLOW_NAMES),
        default=None,
        help="restrict live detection to one flow path (default: FLOW_PATH or auto)",
    )
    parser.add_argument("--validate", metavar="FILE", type=Path, help="check a FlowState, Replay or events file")
    parser.add_argument("--kind", choices=("state", "replay", "events", "event", "jsonl"), help="with --validate: skip detection")
    parser.add_argument("--strict", action="store_true", help="with --validate: fields outside the contract fail too")
    parser.add_argument("--once", action="store_true", help="collect once, print the FlowState and exit")
    parser.add_argument("--title", help="record start: title for the replay")
    parser.add_argument("--id", help="record start: replay id (file name without .json)")
    parser.add_argument("--no-auto", action="store_true", help="record start: keep recording after the run ends")
    args = parser.parse_args(argv)

    if args.validate is not None:
        return cmd_validate(args.validate, args.strict, args.kind)

    if args.command == "record":
        if not args.action:
            parser.error("record needs an action: start, stop or status")
        return cmd_record(args.action, args.port, args.title, args.id, not args.no_auto)

    repo_root = args.repo_root.resolve()
    env_overrides = dict(os.environ)
    if args.flow is not None:
        if args.flow == "auto":
            env_overrides.pop("FLOW_PATH", None)
        else:
            env_overrides["FLOW_PATH"] = args.flow
    cfg = Config.from_env(repo_root, env_overrides)

    if args.once:
        bridge = Bridge(cfg)
        print(json.dumps(bridge.refresh(), indent=2))
        return 0

    try:
        server = create_server(repo_root, port=args.port, config=cfg)
    except OSError as exc:
        print(f"Cannot listen on 127.0.0.1:{args.port}: {exc}", file=sys.stderr)
        return 1
    server.bridge.start()

    def handle_signal(_signum: int, _frame: Any) -> None:
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)
    addresses = ", ".join(f"http://{'[' + h + ']' if ':' in h else h}:{p}" for h, p in server.addresses)
    print(f"[flow] bridge listening on {addresses}", flush=True)
    try:
        server.serve_forever()
    finally:
        server.bridge.stop()
        server.server_close()
        if server.bridge.last_recording and server.bridge.last_recording.get("saved"):
            print(f"[flow] recording saved to {server.bridge.last_recording['path']}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
