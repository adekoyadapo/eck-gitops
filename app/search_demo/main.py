"""Entrypoint for in-cluster search demo."""

from __future__ import annotations

import os
import signal
import threading

from search_demo.es_client import build_client
from search_demo.http_server import start_http_server
from search_demo.stats import StatsCollector
from search_demo.traffic import TrafficConfig
from search_demo.workloads import logs_worker, orders_worker


def main() -> None:
    stats = StatsCollector()
    traffic = TrafficConfig(
        os.environ.get("TRAFFIC_CONFIG_PATH", "/config/traffic/mode"),
        reload_interval=float(os.environ.get("TRAFFIC_RELOAD_SECONDS", "5")),
    )
    traffic.start()
    rates = traffic.get()
    stats.set_mode(rates.mode)

    client = build_client()

    def es_ping() -> None:
        # search_demo lacks cluster:monitor/main; count against orders is allowed.
        client.count(index="orders")

    port = int(os.environ.get("HTTP_PORT", "8080"))
    server, _http_thread = start_http_server(stats, traffic, es_ping, port)

    stop = threading.Event()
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

    def shutdown(_signum: int, _frame: object) -> None:
        stop.set()
        traffic.stop()
        server.shutdown()

    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT, shutdown)

    stop.wait()


if __name__ == "__main__":
    main()