"""Thread-safe operation metrics for /stats and optional ECE traffic.stats."""

from __future__ import annotations

import json
import math
import os
import threading
import time
from collections import defaultdict, deque
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

WRITE_OPS = frozenset({"orders_index", "logs_bulk_index"})


def _iso_utc(epoch: float) -> str:
    return datetime.fromtimestamp(epoch, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def write_ece_stats_atomic(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_suffix(path.suffix + ".tmp")
    tmp_path.write_text(json.dumps(payload), encoding="utf-8")
    os.replace(tmp_path, path)


class StatsCollector:
    def __init__(self, latency_window: int = 10_000) -> None:
        self._lock = threading.Lock()
        self._started_epoch = time.time()
        self._latencies_ms: deque[float] = deque(maxlen=latency_window)
        self._lat_sum = 0.0
        self._lat_count = 0
        self._lat_max = 0.0
        self._failed_seconds: set[int] = set()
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
        now_ep = time.time()
        with self._lock:
            self._totals[outcome] += 1
            self._by_op[op][outcome] += 1
            if attempts > 1:
                self._totals["retry_attempts"] += attempts - 1
                self._by_op[op]["retry_attempts"] += attempts - 1
            self._lat_sum += latency_ms
            self._lat_count += 1
            if latency_ms > self._lat_max:
                self._lat_max = latency_ms
            if outcome in ("ok", "retried-ok"):
                self._latencies_ms.append(latency_ms)
            elif outcome == "failed":
                self._failed_seconds.add(int(now_ep))
            minute = int(now_ep) // 60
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

    def ece_snapshot(self) -> dict[str, Any]:
        """Return stats formatted for `generated/ece/traffic.stats`."""
        now_ep = time.time()
        with self._lock:
            writes_ok = 0
            writes_err = 0
            reads_ok = 0
            reads_err = 0
            for op, counts in self._by_op.items():
                ok_cnt = int(counts.get("ok", 0)) + int(counts.get("retried-ok", 0))
                err_cnt = int(counts.get("failed", 0))
                if op in WRITE_OPS:
                    writes_ok += ok_cnt
                    writes_err += err_cnt
                else:
                    reads_ok += ok_cnt
                    reads_err += err_cnt

            lat = sorted(self._latencies_ms)
            c_cnt = self._lat_count
            c_avg = round(self._lat_sum / c_cnt, 2) if c_cnt > 0 else 0.0
            c_max = round(self._lat_max, 2)
            p50 = round(self._percentile(lat, 50) or 0.0, 2)
            p95 = round(self._percentile(lat, 95) or 0.0, 2)
            p99 = round(self._percentile(lat, 99) or 0.0, 2)
            fw = [float(s) for s in sorted(self._failed_seconds)]
            mode_val = "offpeak" if self._mode == "pause" else self._mode

            return {
                "mode": mode_val,
                "started_at": _iso_utc(self._started_epoch),
                "started_epoch": round(self._started_epoch, 3),
                "updated_at": _iso_utc(now_ep),
                "updated_epoch": round(now_ep, 3),
                "reads_ok": reads_ok,
                "reads_err": reads_err,
                "writes_ok": writes_ok,
                "writes_err": writes_err,
                "retried_ok": int(self._totals.get("retried-ok", 0)),
                "retry_attempts": int(self._totals.get("retry_attempts", 0)),
                "failed_windows": fw,
                "failed_window_first_at": _iso_utc(fw[0]) if fw else None,
                "failed_window_last_at": _iso_utc(fw[-1]) if fw else None,
                "latency_ms": {
                    "count": c_cnt,
                    "avg": c_avg,
                    "p50": p50,
                    "p95": p95,
                    "p99": p99,
                    "max": c_max,
                },
            }
