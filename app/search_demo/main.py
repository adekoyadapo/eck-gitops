"""Entrypoint for in-cluster and local ECE search demo."""

from __future__ import annotations

import logging
import os
from pathlib import Path
import re
import signal
import sys
import threading
import time

from search_demo.bootstrap import bootstrap_indices
from search_demo.es_client import build_client, is_truthy, resolve_target_url, resolve_verify_certs
from search_demo.http_server import start_http_server
from search_demo.stats import StatsCollector, write_ece_stats_atomic
from search_demo.traffic import TrafficConfig
from search_demo.workloads import logs_worker, orders_worker

_SECRET_RE = re.compile(
    r"(?i)(\bAuthorization:\s*(?:Basic|Bearer|ApiKey)\s+\S+|\bhttps?://[^/\s@]+@|(?<=password=)\S+)"
)


def _scrub(text: str) -> str:
    return _SECRET_RE.sub("[redacted]", text)


def _log(msg: str) -> None:
    ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    sys.stderr.write(f"[{ts}] {_scrub(msg)}\n")
    sys.stderr.flush()


def main() -> None:
    logging.getLogger("elastic_transport").setLevel(logging.ERROR)
    logging.getLogger("urllib3").setLevel(logging.ERROR)

    stats = StatsCollector()
    traffic = TrafficConfig(
        os.environ.get("TRAFFIC_CONFIG_PATH", "/config/traffic/mode"),
        reload_interval=float(os.environ.get("TRAFFIC_RELOAD_SECONDS", "5")),
    )
    traffic.start()
    rates = traffic.get()
    stats.set_mode(rates.mode)

    client = build_client()
    bootstrap_ready = threading.Event()
    if not is_truthy(os.environ.get("APP_BOOTSTRAP_INDICES")):
        bootstrap_ready.set()

    def es_ping() -> None:
        if not bootstrap_ready.is_set():
            raise RuntimeError("BootstrapPending")
        # search_demo lacks cluster:monitor/main; count against orders is allowed.
        client.count(index="orders")

    bind_host = os.environ.get("HTTP_BIND", "0.0.0.0")
    port = int(os.environ.get("HTTP_PORT", "8080"))
    server, _http_thread = start_http_server(stats, traffic, es_ping, port, host=bind_host)

    _scheme, target_url = resolve_target_url()
    _log(
        f"search-demo listening on http://{bind_host}:{port} "
        f"(mode={rates.mode}, es={target_url}, verify_certs={resolve_verify_certs()})"
    )

    stop = threading.Event()

    def handle_signal(_signum: int, _frame: object) -> None:
        stop.set()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    ece_stats_raw = (os.environ.get("ECE_TRAFFIC_STATS_PATH") or "").strip()
    ece_stats_path = Path(ece_stats_raw) if ece_stats_raw else None
    ece_flush_interval = max(0.2, float(os.environ.get("ECE_STATS_FLUSH_SECONDS", "1.0")))

    def flush_ece_stats() -> None:
        if ece_stats_path is None:
            return
        try:
            stats.set_mode(traffic.get().mode)
            write_ece_stats_atomic(ece_stats_path, stats.ece_snapshot())
        except OSError:
            pass

    flush_ece_stats()
    if ece_stats_path is not None:

        def stats_flusher() -> None:
            while not stop.wait(ece_flush_interval):
                flush_ece_stats()

        threading.Thread(target=stats_flusher, daemon=True, name="ece-stats").start()

    if is_truthy(os.environ.get("APP_BOOTSTRAP_INDICES")):
        attempt = 0
        while not stop.is_set():
            attempt += 1
            try:
                bootstrap_indices(client)
                bootstrap_ready.set()
                _log("Elasticsearch indices, templates, and ILM policies ready.")
                break
            except Exception as exc:  # noqa: BLE001
                _log(f"Bootstrap attempt {attempt} failed ({type(exc).__name__}); retrying...")
                if stop.wait(min(2.0 * attempt, 5.0)):
                    break

    if not stop.is_set():
        order_seq = [0]
        order_lock = threading.Lock()
        threads = [
            threading.Thread(
                target=orders_worker,
                args=(client, stats, traffic, order_lock, order_seq, stop),
                daemon=True,
                name="orders",
            ),
            threading.Thread(
                target=logs_worker,
                args=(client, stats, traffic, stop),
                daemon=True,
                name="logs",
            ),
        ]
        for t in threads:
            t.start()

        while not stop.wait(0.5):
            pass

    traffic.stop()
    flush_ece_stats()
    server.shutdown()
    server.server_close()
    _log("search-demo stopped.")


if __name__ == "__main__":
    main()
