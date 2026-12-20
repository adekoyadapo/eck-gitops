"""Step events: follow generated/flow/events.jsonl and reduce it to RunState.

`EventTail` reads the file incrementally and copes with it being deleted,
truncated or replaced (`make teardown` removes generated/). `RunReducer` turns
the events into the `RunState` of docs/flow/CONTRACT.md and keeps what it has
learned across those resets, so a run that was open when the file vanished can
still be closed by the `run.end` that arrives in the recreated file.
"""

from __future__ import annotations

from collections import OrderedDict
import copy
import json
import os
from pathlib import Path
import threading
from typing import Any, Callable

RUN_END_STATUSES = ("ok", "failed", "rolled-back")
STEP_END_STATUSES = ("ok", "failed", "skipped", "rolled-back")
MAX_RUNS = 20
MAX_NOTES_PER_STEP = 200


def _text(value: Any) -> str:
    return value if isinstance(value, str) else ""


class RunReducer:
    """Folds FlowEvents into RunState objects, one per run_id."""

    def __init__(self) -> None:
        self._runs: OrderedDict[str, dict[str, Any]] = OrderedDict()
        # Runs created from step events alone (no run.start was seen).
        self._implicit: set[str] = set()
        self._order = 0
        self._started_order: dict[str, int] = {}
        self._ended_order: dict[str, int] = {}

    # ── helpers ────────────────────────────────────────────────────────────

    def _new_run(self, event: dict[str, Any], *, implicit: bool) -> dict[str, Any]:
        run_id = _text(event.get("run_id")) or "unknown"
        data = event.get("data") if isinstance(event.get("data"), dict) else {}
        run: dict[str, Any] = {
            "id": run_id,
            "flow": _text(event.get("flow")) or "unknown",
            "kind": _text(data.get("kind")) or ("adhoc" if implicit else "run"),
            "title": _text(event.get("title")) if not implicit else "Steps outside a declared run",
            "status": "running",
            "startedAt": _text(event.get("ts")),
            "endedAt": None,
            "currentStep": None,
            "steps": [],
        }
        for key in ("scenario", "from", "to"):
            if _text(data.get(key)):
                run[key] = data[key]
        if not implicit and _text(event.get("command")):
            run["command"] = event["command"]
        if not run["title"]:
            run["title"] = run["kind"]

        plan = data.get("plan") if isinstance(data.get("plan"), list) else []
        for entry in plan:
            if not isinstance(entry, dict) or not _text(entry.get("id")):
                continue
            if any(s["id"] == entry["id"] for s in run["steps"]):
                continue
            step = self._new_step(entry["id"])
            step["title"] = _text(entry.get("title")) or entry["id"]
            step["actor"] = _text(entry.get("actor")) or None
            for key in ("target", "explain"):
                if _text(entry.get(key)):
                    step[key] = entry[key]
            run["steps"].append(step)

        self._order += 1
        self._started_order[run_id] = self._order
        self._ended_order.pop(run_id, None)
        self._runs.pop(run_id, None)
        self._runs[run_id] = run
        if implicit:
            self._implicit.add(run_id)
        else:
            self._implicit.discard(run_id)
        while len(self._runs) > MAX_RUNS:
            old_id, _ = self._runs.popitem(last=False)
            self._implicit.discard(old_id)
            self._started_order.pop(old_id, None)
            self._ended_order.pop(old_id, None)
        return run

    def _merge_start(self, run: dict[str, Any], event: dict[str, Any]) -> None:
        """A second run.start for a run that is still open (a nested script
        declaring its own plan, or steps that arrived before their run.start).
        Progress is kept; plan steps not seen yet go in after the current step."""
        data = event.get("data") if isinstance(event.get("data"), dict) else {}
        if run["id"] in self._implicit:
            self._implicit.discard(run["id"])
            run["flow"] = _text(event.get("flow")) or run["flow"]
            run["kind"] = _text(data.get("kind")) or "run"
            run["title"] = _text(event.get("title")) or run["kind"]
            for key in ("scenario", "from", "to"):
                if _text(data.get(key)):
                    run[key] = data[key]
            if _text(event.get("command")):
                run["command"] = event["command"]

        plan = data.get("plan") if isinstance(data.get("plan"), list) else []
        insert_at = len(run["steps"])
        for idx, step in enumerate(run["steps"]):
            if step["id"] == run["currentStep"]:
                insert_at = idx + 1
        for entry in plan:
            if not isinstance(entry, dict) or not _text(entry.get("id")):
                continue
            known = next((s for s in run["steps"] if s["id"] == entry["id"]), None)
            if known is None:
                known = self._new_step(entry["id"])
                run["steps"].insert(insert_at, known)
                insert_at += 1
            if known["title"] == known["id"] and _text(entry.get("title")):
                known["title"] = entry["title"]
            if known["actor"] is None and _text(entry.get("actor")):
                known["actor"] = entry["actor"]
            for key in ("target", "explain"):
                if key not in known and _text(entry.get(key)):
                    known[key] = entry[key]

    @staticmethod
    def _new_step(step_id: str) -> dict[str, Any]:
        return {
            "id": step_id,
            "title": step_id,
            "actor": None,
            "status": "pending",
            "startedAt": None,
            "endedAt": None,
            "notes": [],
        }

    def _run_for(self, event: dict[str, Any]) -> dict[str, Any]:
        run_id = _text(event.get("run_id")) or "unknown"
        run = self._runs.get(run_id)
        if run is None:
            run = self._new_run(event, implicit=True)
        return run

    def _step_for(self, run: dict[str, Any], step_id: str) -> dict[str, Any]:
        for step in run["steps"]:
            if step["id"] == step_id:
                return step
        # Not in the plan: it goes where it happened, after the last step that
        # has started, so the steps still to come stay below it.
        step = self._new_step(step_id)
        position = 0
        for index, known in enumerate(run["steps"]):
            if known["status"] != "pending":
                position = index + 1
        run["steps"].insert(position, step)
        return step

    @staticmethod
    def _apply_fields(step: dict[str, Any], event: dict[str, Any], *, title: bool) -> None:
        if title and _text(event.get("title")):
            step["title"] = event["title"]
        if _text(event.get("actor")):
            step["actor"] = event["actor"]
        for key in ("target", "command"):
            if _text(event.get(key)):
                step[key] = event[key]

    @staticmethod
    def _latest_running(run: dict[str, Any]) -> str | None:
        running = [s for s in run["steps"] if s["status"] == "running"]
        if not running:
            return None
        return max(running, key=lambda s: s["startedAt"] or "")["id"]

    def _settle_implicit(self, run: dict[str, Any], ts: str) -> None:
        """A run with no run.start is over as soon as none of its steps is running."""
        if any(s["status"] == "running" for s in run["steps"]):
            run["status"], run["endedAt"] = "running", None
            self._ended_order.pop(run["id"], None)
            return
        statuses = [s["status"] for s in run["steps"]]
        if not statuses or all(s == "pending" for s in statuses):
            return
        if "failed" in statuses:
            run["status"] = "failed"
        elif "rolled-back" in statuses:
            run["status"] = "rolled-back"
        else:
            run["status"] = "ok"
        run["endedAt"] = ts
        run["currentStep"] = None
        self._order += 1
        self._ended_order[run["id"]] = self._order

    # ── reducer ────────────────────────────────────────────────────────────

    def apply(self, event: Any) -> None:
        """Apply one event. Malformed events are ignored, never raised."""
        if not isinstance(event, dict):
            return
        etype = event.get("type")
        ts = _text(event.get("ts"))
        step_id = _text(event.get("step"))

        if etype == "run.start":
            existing = self._runs.get(_text(event.get("run_id")) or "unknown")
            if existing is not None and existing["status"] == "running":
                self._merge_start(existing, event)
            else:
                self._new_run(event, implicit=False)
            return

        if etype == "run.end":
            run = self._run_for(event)
            status = event.get("status") if event.get("status") in RUN_END_STATUSES else "ok"
            run["status"] = status
            run["endedAt"] = ts
            run["currentStep"] = None
            # Nothing can still be running or waiting once the run is over.
            for step in run["steps"]:
                if step["status"] == "running":
                    step["status"] = status
                    step["endedAt"] = ts
                elif step["status"] == "pending":
                    step["status"] = "skipped"
                    step["endedAt"] = ts
            if _text(event.get("detail")):
                run.setdefault("notes", []).append({"ts": ts, "detail": event["detail"]})
            self._implicit.discard(run["id"])
            self._order += 1
            self._ended_order[run["id"]] = self._order
            return

        if etype == "step.start" and step_id:
            run = self._run_for(event)
            step = self._step_for(run, step_id)
            self._apply_fields(step, event, title=True)
            step["status"] = "running"
            step["startedAt"] = ts
            step["endedAt"] = None
            step.pop("detail", None)
            if _text(event.get("detail")):
                step["detail"] = event["detail"]
            run["currentStep"] = step_id
            if run["id"] in self._implicit:
                self._settle_implicit(run, ts)
            elif run["status"] != "running":
                # A step after run.end: the run was resumed (for example a rollback).
                run["status"], run["endedAt"] = "running", None
                self._ended_order.pop(run["id"], None)
            return

        if etype == "step.end" and step_id:
            run = self._run_for(event)
            step = self._step_for(run, step_id)
            self._apply_fields(step, event, title=step["title"] == step["id"])
            status = event.get("status")
            step["status"] = status if status in STEP_END_STATUSES else "ok"
            step["endedAt"] = ts
            if _text(event.get("detail")):
                step["detail"] = event["detail"]
            if run["currentStep"] == step_id or run["currentStep"] is None:
                run["currentStep"] = self._latest_running(run)
            if run["id"] in self._implicit:
                self._settle_implicit(run, ts)
            return

        if etype == "note":
            run = self._run_for(event)
            note: dict[str, Any] = {"ts": ts, "detail": _text(event.get("detail"))}
            for key in ("actor", "target"):
                if _text(event.get(key)):
                    note[key] = event[key]
            target_step = step_id or run["currentStep"]
            if target_step:
                notes = self._step_for(run, target_step)["notes"]
            else:
                notes = run.setdefault("notes", [])
            notes.append(note)
            del notes[:-MAX_NOTES_PER_STEP]
            return

    # ── views ──────────────────────────────────────────────────────────────

    def current(self) -> dict[str, Any] | None:
        """The open run (latest started), else the run that finished last."""
        open_runs = [r for r in self._runs.values() if r["status"] == "running"]
        if open_runs:
            run = max(open_runs, key=lambda r: self._started_order.get(r["id"], 0))
            return copy.deepcopy(run)
        finished = [r for r in self._runs.values() if r["id"] in self._ended_order]
        if finished:
            run = max(finished, key=lambda r: self._ended_order[r["id"]])
            return copy.deepcopy(run)
        return None

    def get(self, run_id: str) -> dict[str, Any] | None:
        run = self._runs.get(run_id)
        return copy.deepcopy(run) if run is not None else None

    def runs(self) -> list[dict[str, Any]]:
        return [copy.deepcopy(r) for r in self._runs.values()]


class EventTail:
    """Incremental reader for events.jsonl.

    `seq` is the 1-based line number in the file as it is now. When the file is
    deleted, truncated or replaced, reading restarts at line 1 and `generation`
    goes up by one; the reducer's memory of earlier runs is kept.
    """

    MAX_EVENTS = 5000
    HEAD_BYTES = 256

    def __init__(
        self,
        path: Path,
        reducer: RunReducer | None = None,
        sanitize: Callable[[Any], Any] | None = None,
    ) -> None:
        self.path = path
        self.reducer = reducer or RunReducer()
        # Applied to every event before it is kept or reduced (secret scrubbing).
        self.sanitize = sanitize
        self.generation = 0
        self._lock = threading.Lock()
        self._offset = 0
        self._line = 0
        self._inode: int | None = None
        self._head = b""
        self._events: list[dict[str, Any]] = []
        self._exists = False

    def _reset(self) -> None:
        self._offset = 0
        self._line = 0
        self._inode = None
        self._head = b""
        self._events = []
        self.generation += 1

    def poll(self) -> list[dict[str, Any]]:
        """Read whatever is new. Returns the new events, each with `seq`."""
        with self._lock:
            try:
                stat = os.stat(self.path)
            except OSError:
                if self._exists:
                    self._exists = False
                    self._reset()
                return []

            if self._exists and (
                stat.st_ino != self._inode or stat.st_size < self._offset or self._head_changed()
            ):
                self._reset()
            self._exists = True
            self._inode = stat.st_ino
            if stat.st_size == self._offset:
                return []

            try:
                with open(self.path, "rb") as handle:
                    if not self._head:
                        self._head = handle.read(self.HEAD_BYTES)
                    handle.seek(self._offset)
                    chunk = handle.read()
            except OSError:
                return []

            # Only whole lines: a writer may be halfway through the last one.
            end = chunk.rfind(b"\n")
            if end < 0:
                return []
            complete = chunk[: end + 1]
            self._offset += len(complete)

            fresh: list[dict[str, Any]] = []
            for raw in complete.split(b"\n")[:-1]:
                self._line += 1
                if not raw.strip():
                    continue
                try:
                    event = json.loads(raw.decode("utf-8", errors="replace"))
                except ValueError:
                    continue
                if self.sanitize is not None:
                    event = self.sanitize(event)
                if not isinstance(event, dict):
                    continue
                event["seq"] = self._line
                self.reducer.apply(event)
                fresh.append(event)
            self._events.extend(fresh)
            del self._events[: -self.MAX_EVENTS]
            return [dict(e) for e in fresh]

    def _head_changed(self) -> bool:
        """True when the start of the file differs from what was read before."""
        if not self._head:
            return False
        try:
            with open(self.path, "rb") as handle:
                return handle.read(len(self._head)) != self._head
        except OSError:
            return True

    @property
    def last_seq(self) -> int:
        with self._lock:
            return self._line

    def events_after(self, after: int = 0, generation: int | None = None) -> list[dict[str, Any]]:
        """Events with seq > after. A caller that is ahead of the file, or on an
        older generation, gets everything: the file was reset under it."""
        with self._lock:
            if after > self._line or (generation is not None and generation != self.generation):
                after = 0
            return [dict(e) for e in self._events if e.get("seq", 0) > after]

    def current_run(self) -> dict[str, Any] | None:
        with self._lock:
            return self.reducer.current()

    def run_events(self, run_id: str) -> list[dict[str, Any]]:
        with self._lock:
            return [dict(e) for e in self._events if e.get("run_id") == run_id]
