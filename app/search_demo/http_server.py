"""Minimal HTTP API for health, stats, and mode control."""

from __future__ import annotations

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import TYPE_CHECKING, Callable

if TYPE_CHECKING:
    from search_demo.stats import StatsCollector
    from search_demo.traffic import TrafficConfig


class AppHandler(BaseHTTPRequestHandler):
    stats: StatsCollector
    traffic: TrafficConfig
    es_ping: Callable[[], None]

    def log_message(self, fmt: str, *args: object) -> None:
        return

    def _json(self, code: int, body: dict) -> None:
        payload = json.dumps(body).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self) -> None:  # noqa: N802
        if self.path == "/healthz":
            try:
                self.es_ping()
                self._json(200, {"status": "ok"})
            except Exception as exc:  # noqa: BLE001
                self._json(503, {"status": "degraded", "error": type(exc).__name__})
            return
        if self.path == "/stats":
            self.stats.set_mode(self.traffic.get().mode)
            snap = self.stats.snapshot()
            self._json(200, snap)
            return
        if self.path == "/mode":
            rates = self.traffic.get()
            self._json(200, {"mode": rates.mode, "rates": rates.__dict__})
            return
        self._json(404, {"error": "not found"})

    def do_PUT(self) -> None:  # noqa: N802
        if self.path != "/mode":
            self._json(404, {"error": "not found"})
            return
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length else b"{}"
        try:
            body = json.loads(raw.decode("utf-8"))
            mode = body.get("mode", "")
            self.traffic.set_mode(str(mode))
            self.stats.set_mode(str(mode))
            rates = self.traffic.get()
            self._json(200, {"mode": rates.mode, "rates": rates.__dict__})
        except (json.JSONDecodeError, ValueError) as exc:
            self._json(400, {"error": str(exc)})


def start_http_server(
    stats: StatsCollector,
    traffic: TrafficConfig,
    es_ping: Callable[[], None],
    port: int,
    host: str = "0.0.0.0",
) -> tuple[ThreadingHTTPServer, threading.Thread]:
    handler = type(
        "BoundHandler",
        (AppHandler,),
        {
            "stats": stats,
            "traffic": traffic,
            "es_ping": staticmethod(es_ping),
        },
    )
    server = ThreadingHTTPServer((host, port), handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True, name="http")
    thread.start()
    return server, thread