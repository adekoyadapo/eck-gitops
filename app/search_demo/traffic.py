"""Hot-reload traffic profile from mounted ConfigMap or local mode file."""

from __future__ import annotations

import os
import threading
from dataclasses import dataclass
from pathlib import Path


DEFAULT_MODES = {
    "peak": {"orders_write_ps": 15.0, "orders_search_ps": 30.0, "logs_write_ps": 15.0, "logs_search_ps": 30.0},
    "offpeak": {"orders_write_ps": 1.5, "orders_search_ps": 3.0, "logs_write_ps": 1.5, "logs_search_ps": 3.0},
    "pause": {"orders_write_ps": 0.0, "orders_search_ps": 0.0, "logs_write_ps": 0.0, "logs_search_ps": 0.0},
}


@dataclass
class TrafficRates:
    mode: str
    orders_write_ps: float
    orders_search_ps: float
    logs_write_ps: float
    logs_search_ps: float


def _env_override(name: str, default: float) -> float:
    raw = os.environ.get(name)
    if raw is None or raw == "":
        return default
    return float(raw)


def _persist_mode_enabled() -> bool:
    raw = os.environ.get("TRAFFIC_PERSIST_MODE", "")
    return raw.strip().lower() in ("1", "true", "yes", "on")


class TrafficConfig:
    def __init__(self, config_path: str, reload_interval: float = 5.0) -> None:
        self._path = Path(config_path)
        self._reload_interval = reload_interval
        self._lock = threading.Lock()
        self._rates = self._parse_file()
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._reload_loop, daemon=True, name="traffic-reload")

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()

    def get(self) -> TrafficRates:
        with self._lock:
            return TrafficRates(**self._rates)

    def set_mode(self, mode: str) -> None:
        if mode not in DEFAULT_MODES:
            raise ValueError(f"unknown mode: {mode}")
        base = DEFAULT_MODES[mode]
        with self._lock:
            self._rates = {
                "mode": mode,
                "orders_write_ps": _env_override("APP_ORDERS_WRITE_PS", base["orders_write_ps"]),
                "orders_search_ps": _env_override("APP_ORDERS_SEARCH_PS", base["orders_search_ps"]),
                "logs_write_ps": _env_override("APP_LOGS_WRITE_PS", base["logs_write_ps"]),
                "logs_search_ps": _env_override("APP_LOGS_SEARCH_PS", base["logs_search_ps"]),
            }
            if _persist_mode_enabled():
                try:
                    self._path.parent.mkdir(parents=True, exist_ok=True)
                    tmp = self._path.with_suffix(self._path.suffix + ".tmp")
                    tmp.write_text(f"{mode}\n", encoding="utf-8")
                    os.replace(tmp, self._path)
                except OSError:
                    pass

    def _parse_file(self) -> dict:
        mode = "peak"
        if self._path.is_file():
            text = self._path.read_text(encoding="utf-8")
            for line in text.splitlines():
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                if line.startswith("mode:"):
                    candidate = line.split(":", 1)[1].strip().lower()
                else:
                    candidate = line.lower()
                if candidate == "stop":
                    candidate = "pause"
                if candidate in DEFAULT_MODES:
                    mode = candidate
                    break
        if mode not in DEFAULT_MODES:
            mode = "peak"
        base = DEFAULT_MODES[mode]
        return {
            "mode": mode,
            "orders_write_ps": _env_override("APP_ORDERS_WRITE_PS", base["orders_write_ps"]),
            "orders_search_ps": _env_override("APP_ORDERS_SEARCH_PS", base["orders_search_ps"]),
            "logs_write_ps": _env_override("APP_LOGS_WRITE_PS", base["logs_write_ps"]),
            "logs_search_ps": _env_override("APP_LOGS_SEARCH_PS", base["logs_search_ps"]),
        }

    def _reload_loop(self) -> None:
        while not self._stop.wait(self._reload_interval):
            try:
                parsed = self._parse_file()
                with self._lock:
                    # Preserve env overrides on reload
                    mode = parsed["mode"]
                    base = DEFAULT_MODES.get(mode, DEFAULT_MODES["peak"])
                    self._rates = {
                        "mode": mode,
                        "orders_write_ps": _env_override("APP_ORDERS_WRITE_PS", base["orders_write_ps"]),
                        "orders_search_ps": _env_override("APP_ORDERS_SEARCH_PS", base["orders_search_ps"]),
                        "logs_write_ps": _env_override("APP_LOGS_WRITE_PS", base["logs_write_ps"]),
                        "logs_search_ps": _env_override("APP_LOGS_SEARCH_PS", base["logs_search_ps"]),
                    }
            except OSError:
                pass
