"""ORDERS and LOGS worker loops."""

from __future__ import annotations

import random
import threading
import time
from datetime import datetime, timedelta, timezone
from typing import TYPE_CHECKING, Callable

if TYPE_CHECKING:
    from elasticsearch import Elasticsearch
    from search_demo.stats import StatsCollector
    from search_demo.traffic import TrafficConfig


STATUSES = ("pending", "shipped", "cancelled", "processing")
CUSTOMERS = tuple(f"cust-{i}" for i in range(1, 51))

_RETRYABLE_STATUSES = frozenset({429, 502, 503, 504})
_RETRY_BUDGET_S = 30.0


def _http_status(exc: BaseException) -> int | None:
    meta = getattr(exc, "meta", None)
    if meta is not None:
        status = getattr(meta, "status", None)
        if isinstance(status, int):
            return status
    body = getattr(exc, "body", None)
    if isinstance(body, dict):
        err = body.get("error")
        if isinstance(err, dict):
            status = err.get("status")
            if isinstance(status, int):
                return status
    return None


def _error_class(exc: BaseException) -> str:
    status = _http_status(exc)
    if status is not None:
        if status == 503:
            return "503"
        if status == 429:
            return "429"
        return f"api:{status}"
    name = type(exc).__name__
    lower = name.lower()
    if "connection" in lower or "connect" in lower:
        return "connection"
    if "timeout" in lower:
        return "timeout"
    if "notfound" in lower:
        return "not_found"
    if "conflict" in lower:
        return "conflict"
    return "api"


def _is_retryable(exc: BaseException) -> bool:
    ec = _error_class(exc)
    if ec in ("connection", "timeout", "503", "429"):
        return True
    status = _http_status(exc)
    return status in _RETRYABLE_STATUSES


def _backoff_seconds(attempt: int) -> float:
    base = min(2.0**attempt, 8.0)
    return base + random.uniform(0.0, 0.25 * base)


def orders_get_by_id(client: Elasticsearch, oid: str, *, index: str = "orders") -> None:
    """Resolve a document by id across alias-backed indices (safe after ILM rollover)."""
    client.search(
        index=index,
        query={"ids": {"values": [oid]}},
        size=1,
        track_total_hits=False,
    )


def run_with_metrics(
    stats: StatsCollector,
    op: str,
    fn: Callable[[], object],
    *,
    max_attempts: int = 8,
    retry_budget_s: float = _RETRY_BUDGET_S,
) -> bool:
    last_exc: BaseException | None = None
    deadline = time.monotonic() + retry_budget_s
    attempt = 0
    while True:
        attempt += 1
        start = time.perf_counter()
        try:
            fn()
            latency = (time.perf_counter() - start) * 1000.0
            outcome = "retried-ok" if attempt > 1 else "ok"
            stats.record(op, outcome, latency, attempts=attempt)
            return True
        except Exception as exc:  # noqa: BLE001 — classify demo load errors
            last_exc = exc
            retry = _is_retryable(exc) and attempt < max_attempts and time.monotonic() < deadline
            if retry:
                delay = _backoff_seconds(attempt - 1)
                if time.monotonic() + delay > deadline:
                    delay = max(0.0, deadline - time.monotonic())
                if delay > 0:
                    time.sleep(delay)
                continue
            latency = (time.perf_counter() - start) * 1000.0
            stats.record(
                op,
                "failed",
                latency,
                error_class=_error_class(exc),
                attempts=attempt,
            )
            break
    _ = last_exc
    return False


def orders_worker(
    client: Elasticsearch,
    stats: StatsCollector,
    traffic: TrafficConfig,
    counter: threading.Lock,
    seq: list[int],
    stop: threading.Event,
) -> None:
    alias = "orders"
    while not stop.is_set():
        rates = traffic.get()
        write_ps = rates.orders_write_ps
        search_ps = rates.orders_search_ps
        if write_ps <= 0 and search_ps <= 0:
            stop.wait(0.5)
            continue

        if write_ps > 0 and (search_ps <= 0 or random.random() < write_ps / (write_ps + search_ps)):
            with counter:
                seq[0] += 1
                order_num = seq[0]
            oid = f"ord-{order_num:08d}"
            doc = {
                "order_id": oid,
                "customer_id": random.choice(CUSTOMERS),
                "status": random.choice(STATUSES),
                "amount": round(random.uniform(5.0, 500.0), 2),
                "created_at": datetime.now(timezone.utc).isoformat(),
                "notes": f"demo order {order_num} packaging notes shipment",
            }

            def index_one() -> None:
                client.index(index=alias, id=oid, document=doc)

            run_with_metrics(stats, "orders_index", index_one)
            if random.random() < 0.1:
                run_with_metrics(stats, "orders_get", lambda: orders_get_by_id(client, oid, index=alias))
            stop.wait(1.0 / write_ps if write_ps > 0 else 0.1)
        else:

            def search_orders() -> None:
                status = random.choice(STATUSES)
                customer = random.choice(CUSTOMERS)
                start = (datetime.now(timezone.utc) - timedelta(days=7)).isoformat()
                client.search(
                    index=alias,
                    query={
                        "bool": {
                            "filter": [
                                {"term": {"status": status}},
                                {"term": {"customer_id": customer}},
                                {"range": {"created_at": {"gte": start}}},
                            ],
                            "must": [{"match": {"notes": "shipment"}}],
                        }
                    },
                    aggs={"by_status": {"terms": {"field": "status"}}},
                    size=5,
                )

            run_with_metrics(stats, "orders_search", search_orders)
            stop.wait(1.0 / search_ps if search_ps > 0 else 0.1)


def logs_worker(
    client: Elasticsearch,
    stats: StatsCollector,
    traffic: TrafficConfig,
    stop: threading.Event,
) -> None:
    stream = "logs-search-demo"
    seq = 0
    while not stop.is_set():
        rates = traffic.get()
        write_ps = rates.logs_write_ps
        search_ps = rates.logs_search_ps
        if write_ps <= 0 and search_ps <= 0:
            stop.wait(0.5)
            continue

        if write_ps > 0 and (search_ps <= 0 or random.random() < write_ps / (write_ps + search_ps)):
            seq += 1
            now = datetime.now(timezone.utc).isoformat()
            actions = [
                {
                    "_op_type": "create",
                    "_index": stream,
                    "_source": {
                        "@timestamp": now,
                        "event.action": random.choice(("index", "search", "bulk_index")),
                        "event.category": random.choice(("orders", "logs", "app")),
                        "event.outcome": "success",
                        "message": f"search-demo event {seq}",
                        "service.name": "search-demo",
                    },
                }
            ]

            def bulk_logs() -> None:
                from elasticsearch.helpers import bulk

                bulk(client, actions, refresh=False)

            run_with_metrics(stats, "logs_bulk_index", bulk_logs)
            stop.wait(1.0 / write_ps if write_ps > 0 else 0.1)
        else:

            def search_logs() -> None:
                start = (datetime.now(timezone.utc) - timedelta(minutes=15)).isoformat()
                client.search(
                    index=stream,
                    query={"range": {"@timestamp": {"gte": start}}},
                    aggs={"actions": {"terms": {"field": "event.action"}}},
                    size=0,
                )

            run_with_metrics(stats, "logs_search", search_logs)
            stop.wait(1.0 / search_ps if search_ps > 0 else 0.1)