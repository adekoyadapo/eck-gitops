"""Replays: record the frames and events of a real run, list and load them.

A recording is the `Replay` of docs/flow/CONTRACT.md: the `FlowState` frames
the bridge saw plus the step events, each stamped with `t` milliseconds from
the start. Frames that did not change are dropped to keep files small.
"""

from __future__ import annotations

import copy
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import threading
import time
from typing import Any, Callable

REPLAY_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,120}$")
FINISHED = ("ok", "failed", "rolled-back")


def _iso(epoch: float) -> str:
    return datetime.fromtimestamp(epoch, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def slug(text: str) -> str:
    out = re.sub(r"[^A-Za-z0-9]+", "-", text).strip("-").lower()
    return out or "replay"


def significant(state: dict[str, Any]) -> str:
    """The parts of a FlowState whose change is worth a frame of its own.

    Counters that tick constantly under traffic (the app's stats, document
    counts) are left out; they ride along with the next frame that is kept.
    """
    trimmed = {k: v for k, v in state.items() if k != "generatedAt"}
    app = trimmed.get("app")
    if isinstance(app, dict) and "stats" in app:
        trimmed["app"] = {k: v for k, v in app.items() if k != "stats"}
    clusters = trimmed.get("elasticsearch")
    if isinstance(clusters, list):
        trimmed["elasticsearch"] = [
            {k: v for k, v in es.items() if k != "docs"} if isinstance(es, dict) else es for es in clusters
        ]
    ece = trimmed.get("ece")
    if isinstance(ece, dict):
        ece_sig = {k: v for k, v in ece.items() if k != "elapsedSeconds"}
        traffic = ece_sig.get("traffic")
        if isinstance(traffic, dict):
            ece_sig["traffic"] = {
                "mode": traffic.get("mode"),
                "failedWindows": traffic.get("failedWindows"),
            }
        trimmed["ece"] = ece_sig
    return json.dumps(trimmed, sort_keys=True, separators=(",", ":"))


def dump_replay(replay: dict[str, Any]) -> str:
    """Compact JSON with one frame and one event per line, so diffs stay readable."""

    def line(value: Any) -> str:
        return json.dumps(value, separators=(",", ":"), ensure_ascii=False)

    parts = ['{"v":1,', f'"meta":{line(replay["meta"])},', '"frames":[']
    parts.append(",\n".join(line(frame) for frame in replay["frames"]))
    parts.append('],\n"events":[')
    parts.append(",\n".join(line(event) for event in replay["events"]))
    parts.append("]}")
    return "\n".join(parts) + "\n"


class ReplayStore:
    """Replay files under tools/flow/replays/."""

    def __init__(self, directory: Path) -> None:
        self.directory = directory
        self._lock = threading.Lock()
        self._cache: dict[str, tuple[tuple[int, int], dict[str, Any] | None]] = {}

    def _path(self, replay_id: str) -> Path | None:
        if not REPLAY_ID_RE.fullmatch(replay_id) or ".." in replay_id:
            return None
        return self.directory / f"{replay_id}.json"

    def list(self) -> list[dict[str, Any]]:
        """ReplayMeta of every readable replay, newest first. The id is the file name."""
        metas: list[dict[str, Any]] = []
        try:
            files = sorted(self.directory.glob("*.json"))
        except OSError:
            return metas
        with self._lock:
            for path in files:
                if not REPLAY_ID_RE.fullmatch(path.stem):
                    continue
                try:
                    stat = path.stat()
                except OSError:
                    continue
                stamp = (stat.st_mtime_ns, stat.st_size)
                cached = self._cache.get(path.name)
                if cached is None or cached[0] != stamp:
                    meta: dict[str, Any] | None = None
                    try:
                        doc = json.loads(path.read_text(encoding="utf-8"))
                        if isinstance(doc, dict) and isinstance(doc.get("meta"), dict):
                            meta = dict(doc["meta"])
                            meta["id"] = path.stem
                    except (OSError, ValueError):
                        meta = None
                    cached = (stamp, meta)
                    self._cache[path.name] = cached
                if cached[1] is not None:
                    metas.append(dict(cached[1]))
        metas.sort(key=lambda m: str(m.get("recordedAt") or ""), reverse=True)
        return metas

    def load_bytes(self, replay_id: str) -> bytes | None:
        path = self._path(replay_id)
        if path is None:
            return None
        try:
            raw = path.read_bytes()
            doc = json.loads(raw)
        except (OSError, ValueError):
            return None
        # A file that is not a replay is not served as one.
        if not isinstance(doc, dict) or not isinstance(doc.get("meta"), dict) or not isinstance(doc.get("frames"), list):
            return None
        return raw

    def unique_id(self, wanted: str) -> str:
        base = slug(wanted)[:100]
        candidate, n = base, 1
        while (self.directory / f"{candidate}.json").exists():
            n += 1
            candidate = f"{base}-{n}"
        return candidate

    def save(self, replay: dict[str, Any]) -> Path:
        self.directory.mkdir(parents=True, exist_ok=True)
        path = self.directory / f"{replay['meta']['id']}.json"
        tmp = path.with_suffix(".json.tmp")
        tmp.write_text(dump_replay(replay), encoding="utf-8")
        os.replace(tmp, path)
        return path


class RecordingError(RuntimeError):
    pass


class Recorder:
    """Captures frames and events between start() and stop()."""

    def __init__(
        self,
        store: ReplayStore,
        sanitize: Callable[[Any], Any] = lambda value: value,
        *,
        frame_events: int = 20,
        slow_interval: float = 10.0,
        settle_seconds: float = 15.0,
        max_seconds: float = 3600.0,
    ) -> None:
        self.store = store
        self.sanitize = sanitize
        self.frame_events = frame_events
        self.slow_interval = slow_interval
        self.settle_seconds = settle_seconds
        self.max_seconds = max_seconds
        self._lock = threading.Lock()
        self._active = False
        self._reset()

    def _reset(self) -> None:
        self._started_mono = 0.0
        self._started_wall = 0.0
        self._title: str | None = None
        self._wanted_id: str | None = None
        self._auto = True
        self._frames: list[dict[str, Any]] = []
        self._events: list[dict[str, Any]] = []
        self._last_key = ""
        self._last_full = ""
        self._last_frame_at = 0.0
        self._run_id: str | None = None
        self._run: dict[str, Any] | None = None
        self._run_ended_at: float | None = None
        self._flow: str | None = None

    def _t(self) -> int:
        return int((time.monotonic() - self._started_mono) * 1000)

    # ── control ────────────────────────────────────────────────────────────

    def start(
        self,
        state: dict[str, Any],
        run_events: list[dict[str, Any]] | None = None,
        *,
        title: str | None = None,
        replay_id: str | None = None,
        auto_stop: bool = True,
    ) -> dict[str, Any]:
        if replay_id is not None and not REPLAY_ID_RE.fullmatch(replay_id):
            raise RecordingError(f"invalid replay id: {replay_id!r}")
        with self._lock:
            if self._active:
                raise RecordingError("a recording is already running")
            self._reset()
            self._active = True
            self._started_mono = time.monotonic()
            self._started_wall = time.time()
            self._title = title or None
            self._wanted_id = replay_id
            self._auto = auto_stop
            # Events of a run that was already open belong to the replay, at t=0.
            run = state.get("run") if isinstance(state.get("run"), dict) else None
            if run and run.get("status") == "running":
                for event in run_events or []:
                    self._events.append({**copy.deepcopy(event), "t": 0})
            self._add_frame(state, force=True)
            return self._status()

    def on_state(self, state: dict[str, Any]) -> dict[str, Any] | None:
        """Offer a new state. Returns the stop result when the recording ended itself."""
        with self._lock:
            if not self._active:
                return None
            self._add_frame(state, force=False)
            elapsed = time.monotonic() - self._started_mono
            run_done = (
                self._auto
                and self._run_ended_at is not None
                and time.monotonic() - self._run_ended_at >= self.settle_seconds
            )
            if run_done or elapsed >= self.max_seconds:
                return self._finish(state)
        return None

    def on_event(self, event: dict[str, Any]) -> None:
        with self._lock:
            if self._active:
                self._events.append({**copy.deepcopy(event), "t": self._t()})

    def stop(self, state: dict[str, Any] | None = None) -> dict[str, Any]:
        with self._lock:
            if not self._active:
                raise RecordingError("no recording is running")
            return self._finish(state)

    def status(self) -> dict[str, Any]:
        with self._lock:
            return self._status()

    # ── internals (lock held) ──────────────────────────────────────────────

    def _status(self) -> dict[str, Any]:
        if not self._active:
            return {"recording": False}
        return {
            "recording": True,
            "startedAt": _iso(self._started_wall),
            "elapsedMs": self._t(),
            "frames": len(self._frames),
            "events": len(self._events),
            "runId": self._run_id,
            "autoStop": self._auto,
        }

    def _add_frame(self, state: dict[str, Any], *, force: bool) -> None:
        now = time.monotonic()
        if state.get("flow"):
            self._flow = state["flow"]
        run = state.get("run") if isinstance(state.get("run"), dict) else None
        if run is not None:
            # Follow the first run that is open during the recording.
            if self._run_id is None and run.get("status") == "running":
                self._run_id = run.get("id")
            if run.get("id") == self._run_id:
                self._run = run
                if run.get("status") in FINISHED:
                    self._run_ended_at = self._run_ended_at or now
                else:
                    self._run_ended_at = None

        key = significant(state)
        full = json.dumps({k: v for k, v in state.items() if k != "generatedAt"}, sort_keys=True)
        changed = key != self._last_key
        drifted = full != self._last_full and now - self._last_frame_at >= self.slow_interval
        if not (force or changed or drifted):
            return
        frame_state = copy.deepcopy(state)
        if isinstance(frame_state.get("events"), list):
            frame_state["events"] = frame_state["events"][-self.frame_events :]
        self._frames.append({"t": self._t(), "state": frame_state})
        self._last_key, self._last_full, self._last_frame_at = key, full, now

    def _finish(self, state: dict[str, Any] | None) -> dict[str, Any]:
        if state is not None:
            self._add_frame(state, force=False)
        self._active = False
        duration = max(
            self._t(),
            self._frames[-1]["t"] if self._frames else 0,
            self._events[-1]["t"] if self._events else 0,
        )
        run = self._run or {}
        flow = run.get("flow") if run.get("flow") not in (None, "", "unknown") else self._flow
        if not flow:
            return {
                "saved": False,
                "reason": "nothing to save: no flow cluster and no run were seen while recording",
                "frames": len(self._frames),
                "events": len(self._events),
            }

        ece_frames = [
            f["state"]["ece"]
            for f in self._frames
            if isinstance(f.get("state"), dict) and isinstance(f["state"].get("ece"), dict)
        ]
        ece_synthetic = any(e.get("source") == "synthetic (fake ECE)" for e in ece_frames)

        ece_from: str | None = None
        ece_to: str | None = None
        ece_outcome: str | None = None
        ece_kind: str | None = None
        if flow == "ece" and ece_frames:
            for ef in ece_frames:
                cand = ef.get("currentVersion") or ef.get("previousVersion")
                if isinstance(cand, str) and cand:
                    ece_from = cand
                    break
            for ef in reversed(ece_frames):
                cand = ef.get("targetVersion") or ef.get("currentVersion")
                if isinstance(cand, str) and cand:
                    ece_to = cand
                    break
            last_ece = ece_frames[-1]
            p_status = last_ece.get("planStatus")
            if p_status == "rolled-back" or last_ece.get("stayedOnPreviousVersion"):
                ece_outcome = "rolled-back"
            elif p_status == "failed" or last_ece.get("phase") == "failed":
                ece_outcome = "failed"
            else:
                ece_outcome = "ok"
            if ece_from and ece_to and ece_from != ece_to:
                from ece_collect import classify_hop

                hop = classify_hop(ece_from, ece_to)
                ece_kind = "patch" if hop == "patch" else "upgrade"
            elif ece_outcome in ("failed", "rolled-back"):
                ece_kind = "scenario"

        kind = str(run.get("kind") or ece_kind or "observation")
        title = self._title or str(run.get("title") or f"{flow} {kind}")
        outcome = (
            run.get("status")
            if run.get("status") in FINISHED
            else (ece_outcome if ece_outcome in FINISHED else "ok")
        )
        if run and run.get("status") == "running":
            title += " (recording stopped before the run ended)"
        stamp = datetime.fromtimestamp(self._started_wall, timezone.utc).strftime("%Y%m%d-%H%M%S")
        date_only = datetime.fromtimestamp(self._started_wall, timezone.utc).strftime("%Y-%m-%d")
        prefix = f"synthetic-{flow}" if ece_synthetic else flow
        wanted = self._wanted_id or "-".join(
            p for p in (prefix, kind, str(run.get("scenario") or ""), stamp) if p
        )
        replay_id = wanted if self._wanted_id and not (self.store.directory / f"{wanted}.json").exists() else self.store.unique_id(wanted)

        source_type = "synthetic" if ece_synthetic else "recorded"
        meta: dict[str, Any] = {
            "id": replay_id,
            "title": title,
            "flow": flow,
            "kind": kind,
            "source": source_type,
            "recordedAt": _iso(self._started_wall),
            "durationMs": duration,
            "outcome": outcome,
        }
        if flow == "ece":
            meta["origin"] = "synthetic (fake ECE)" if ece_synthetic else f"live ECE ({date_only})"
        for key in ("scenario", "from", "to"):
            if run.get(key):
                meta[key] = run[key]
        if "from" not in meta and ece_from:
            meta["from"] = ece_from
        if "to" not in meta and ece_to:
            meta["to"] = ece_to
        replay = self.sanitize({"v": 1, "meta": meta, "frames": self._frames, "events": self._events})
        try:
            path = self.store.save(replay)
        except OSError as exc:
            return {"saved": False, "reason": f"could not write the replay: {exc}"}
        return {
            "saved": True,
            "replay": meta,
            "path": str(path),
            "frames": len(self._frames),
            "events": len(self._events),
            "bytes": path.stat().st_size,
        }
