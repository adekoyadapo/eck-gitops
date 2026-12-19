"""Thread-safe operation metrics for /stats."""

from __future__ import annotations

import math
import threading
import time
from collections import defaultdict, deque
from typing import Any


class StatsCollector:
    def __init__(self, latency_window: int = 10_000) -> None:
        self._lock = threading.Lock()
        self._latencies_ms: deque[float] = deque(maxlen=latency_window)
        self._totals: dict[str, int] = defaultdict(int)
        self._by_op: dict[str, dict[str, int]] = defaultdict(lambda: defaultdict(int))
        self._minute_buckets: dict[int, dict[str, int]] = defaultdict(lambda: defaultdict(int))
        self._mode = "peak"

    def set_mode(self, mode: str) -> None:
        with self._lock:
            self._mode = mode

    def get_mode(self) -> str:
        with self._lock:
            return self._mode

    def record(
        self,
        op: str,
        outcome: str,
        latency_ms: float,
        error_class: str | None = None,
    ) -> None:
        with self._lock:
            self._totals[outcome] += 1
            self._by_op[op][outcome] += 1
            if outcome in ("ok", "retried-ok"):
                self._latencies_ms.append(latency_ms)
            minute = int(time.time()) // 60
            self._minute_buckets[minute][outcome] += 1
            if error_class:
                self._minute_buckets[minute][f"err:{error_class}"] += 1

    @staticmethod
    def _percentile(sorted_vals: list[float], p: float) -> float | None:
        if not sorted_vals:
            return None
        k = (len(sorted_vals) - 1) * (p / 100.0)
        f = math.floor(k)
        c = math.ceil(k)
        if f == c:
            return sorted_vals[int(k)]
        return sorted_vals[f] + (sorted_vals[c] - sorted_vals[f]) * (k - f)

    def snapshot(self) -> dict[str, Any]:
        with self._lock:
            lat = sorted(self._latencies_ms)
            now_min = int(time.time()) // 60
            buckets = []
            for m in range(now_min - 59, now_min + 1):
                if m in self._minute_buckets:
                    buckets.append({"minute_epoch": m, **dict(self._minute_buckets[m])})
            return {
                "mode": self._mode,
                "totals": dict(self._totals),
                "by_operation": {k: dict(v) for k, v in self._by_op.items()},
                "latency_ms": {
                    "p50": self._percentile(lat, 50),
                    "p95": self._percentile(lat, 95),
                    "p99": self._percentile(lat, 99),
                    "samples": len(lat),
                },
                "per_minute": buckets,
            }