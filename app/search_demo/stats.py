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
        self._error_classes: dict[str, int] = defaultdict(int)
        self._minute_buckets: dict[int, dict[str, Any]] = defaultdict(dict)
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
        attempts: int = 1,
    ) -> None:
        with self._lock:
            self._totals[outcome] += 1
            self._by_op[op][outcome] += 1
            if attempts > 1:
                self._totals["retry_attempts"] += attempts - 1
                self._by_op[op]["retry_attempts"] += attempts - 1
            if outcome in ("ok", "retried-ok"):
                self._latencies_ms.append(latency_ms)
            minute = int(time.time()) // 60
            bucket = self._minute_buckets[minute]
            bucket[outcome] = int(bucket.get(outcome, 0)) + 1
            if outcome in ("ok", "retried-ok"):
                lats = bucket.setdefault("latencies_ms", [])
                if isinstance(lats, list) and len(lats) < 500:
                    lats.append(latency_ms)
            if error_class:
                key = f"err:{error_class}"
                bucket[key] = int(bucket.get(key, 0)) + 1
                self._error_classes[error_class] += 1
                self._by_op[op][key] += 1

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
            captured_at = int(time.time())
            buckets = []
            for m in range(now_min - 59, now_min + 1):
                if m in self._minute_buckets:
                    raw = dict(self._minute_buckets[m])
                    entry: dict[str, Any] = {"minute_epoch": m}
                    for k, v in raw.items():
                        if k == "latencies_ms":
                            entry["latency_samples"] = len(v) if isinstance(v, list) else 0
                            entry["latencies_ms"] = list(v) if isinstance(v, list) else []
                        else:
                            entry[k] = v
                    buckets.append(entry)
            return {
                "captured_at_epoch": captured_at,
                "mode": self._mode,
                "totals": dict(self._totals),
                "error_classes": dict(self._error_classes),
                "by_operation": {k: dict(v) for k, v in self._by_op.items()},
                "latency_ms": {
                    "p50": self._percentile(lat, 50),
                    "p95": self._percentile(lat, 95),
                    "p99": self._percentile(lat, 99),
                    "samples": len(lat),
                },
                "per_minute": buckets,
            }