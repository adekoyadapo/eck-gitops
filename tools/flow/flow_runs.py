"""Step events: follow generated/flow/events.jsonl and reduce it to RunState.

`EventTail` reads the file incrementally and copes with it being deleted,
truncated or replaced (`make teardown` removes generated/). `RunReducer` turns
the events into the `RunState` of docs/flow/CONTRACT.md.

What happens to a run whose events vanish:

- The tail keeps the file open, so when it is deleted or replaced the lines
  written just before (a `run.end` followed at once by `rm -rf generated`) are
  still read and the run ends the way it said it did.
- A run that is still open after that is "detached": nothing on disk says it
  is running any more. It stays running for a short grace period, in case the
  same run carries on in the recreated file. It is closed as `failed`, with a
  note saying the outcome is unknown, as soon as another run starts or the
  grace period ends. Later events for it bring it back.
- An open run never hides a run that started after it and has finished since.
"""

from __future__ import annotations

from collections import OrderedDict
import copy
import json
import os
from pathlib import Path
import threading
import time
from typing import Any, BinaryIO, Callable

RUN_END_STATUSES = ("ok", "failed", "rolled-back")
STEP_END_STATUSES = ("ok", "failed", "skipped", "rolled-back")
MAX_RUNS = 20
MAX_NOTES_PER_STEP = 200
MAX_STEPS_PER_RUN = 500
# How long a run whose events vanished may stay open waiting for more of them.
DETACH_GRACE_SECONDS = 30.0
LOST_RUN_NOTE = "The event log was removed before this run reported its end, so its outcome is unknown."
LOST_STEP_DETAIL = "outcome unknown: the event log was removed while this step was running"


def _text(value: Any) -> str:
    return value if isinstance(value, str) else ""


class RunReducer:
    """Folds FlowEvents into RunState objects, one per run_id."""

    def __init__(self) -> None:
        self._runs: OrderedDict[str, dict[str, Any]] = OrderedDict()
        # Runs created from step events alone (no run.start was seen).
        self._implicit: set[str] = set()
        # One counter for everything that happens, so runs can be compared.
        self._order = 0
        self._started_order: dict[str, int] = {}
        self._ended_order: dict[str, int] = {}
        self._activity: dict[str, int] = {}
        self._last_ts: dict[str, str] = {}
        # Open runs whose events vanished: run id -> when to give up on them.
        self._detached: dict[str, float] = {}
        # Runs closed as lost, with what is needed to reopen them.
        self._lost: dict[str, dict[str, Any]] = {}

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

        self._forget(run_id)
        self._order += 1
        self._started_order[run_id] = self._order
        self._activity[run_id] = self._order
        self._runs[run_id] = run
        if implicit:
            self._implicit.add(run_id)
        self._evict(keep=run_id)
        return run

    def _forget(self, run_id: str) -> None:
        self._runs.pop(run_id, None)
        self._implicit.discard(run_id)
        for table in (self._started_order, self._ended_order, self._activity, self._last_ts, self._detached, self._lost):
            table.pop(run_id, None)

    def _evict(self, keep: str) -> None:
        """Keep at most MAX_RUNS: finished runs go first, oldest end first, then
        the open run that has been quiet the longest."""
        while len(self._runs) > MAX_RUNS:
            finished = [rid for rid in self._runs if rid in self._ended_order and rid != keep]
            if finished:
                victim = min(finished, key=lambda rid: self._ended_order[rid])
            else:
                others = [rid for rid in self._runs if rid != keep]
                victim = min(others, key=lambda rid: self._activity.get(rid, 0))
            self._forget(victim)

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
        if len(run["steps"]) >= MAX_STEPS_PER_RUN:
            # A writer inventing step ids without end must not grow the bridge.
            return step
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

    # ── runs whose events vanished ─────────────────────────────────────────

    def detach_open(self, now: float, grace: float = DETACH_GRACE_SECONDS) -> bool:
        """The events file was deleted, replaced or truncated. Every run that
        is still open loses its footing: it may carry on in the new file, or
        never be heard of again. True when there was such a run."""
        changed = False
        for run_id, run in self._runs.items():
            if run["status"] == "running" and run_id not in self._detached:
                self._detached[run_id] = now + grace
                changed = True
        return changed

    def expire(self, now: float) -> bool:
        """Close detached runs whose grace period is over. True when one was."""
        due = [run_id for run_id, deadline in self._detached.items() if deadline <= now]
        for run_id in due:
            self._close_lost(run_id)
        return bool(due)

    def _close_lost(self, run_id: str) -> None:
        self._detached.pop(run_id, None)
        run = self._runs.get(run_id)
        if run is None or run["status"] != "running":
            return
        ts = self._last_ts.get(run_id) or run["startedAt"]
        saved: dict[str, Any] = {"currentStep": run["currentStep"], "steps": {}}
        for step in run["steps"]:
            if step["status"] not in ("running", "pending"):
                continue
            saved["steps"][step["id"]] = (step["status"], step["endedAt"], step.get("detail"))
            if step["status"] == "running":
                step["status"] = "failed"
                step["detail"] = LOST_STEP_DETAIL
            else:
                step["status"] = "skipped"
            step["endedAt"] = ts
        # The contract has no "unknown": a run that never reported success is
        # not shown as one.
        run["status"] = "failed"
        run["endedAt"] = ts
        run["currentStep"] = None
        run.setdefault("notes", []).append({"ts": ts, "detail": LOST_RUN_NOTE})
        self._order += 1
        self._ended_order[run_id] = self._order
        self._lost[run_id] = saved

    def _revive(self, run_id: str) -> None:
        """More events arrived for a run that was closed as lost: it was alive."""
        saved = self._lost.pop(run_id, None)
        run = self._runs.get(run_id)
        if saved is None or run is None:
            return
        for step in run["steps"]:
            before = saved["steps"].get(step["id"])
            if before is None:
                continue
            step["status"], step["endedAt"] = before[0], before[1]
            step.pop("detail", None)
            if before[2] is not None:
                step["detail"] = before[2]
        run["status"], run["endedAt"] = "running", None
        run["currentStep"] = saved["currentStep"]
        notes = [n for n in run.get("notes", []) if n.get("detail") != LOST_RUN_NOTE]
        if notes:
            run["notes"] = notes
        else:
            run.pop("notes", None)
        self._ended_order.pop(run_id, None)

    # ── reducer ────────────────────────────────────────────────────────────

    def apply(self, event: Any) -> None:
        """Apply one event. Malformed events are ignored, never raised."""
        if not isinstance(event, dict):
            return
        etype = event.get("type")
        if etype not in ("run.start", "run.end", "step.start", "step.end", "note"):
            return
        run_id = _text(event.get("run_id")) or "unknown"
        if etype == "run.start":
            # A new run starting settles what became of the ones before it.
            for other in [rid for rid in self._detached if rid != run_id]:
                self._close_lost(other)
        # The run is heard from again: it is attached to the file once more.
        self._detached.pop(run_id, None)
        if run_id in self._lost and etype != "run.start":
            self._revive(run_id)
        self._reduce(event)
        if run_id in self._runs:
            self._order += 1
            self._activity[run_id] = self._order
            if _text(event.get("ts")):
                self._last_ts[run_id] = event["ts"]

    def _reduce(self, event: dict[str, Any]) -> None:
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
                notes = run.setdefault("notes", [])
                notes.append({"ts": ts, "detail": event["detail"]})
                del notes[:-MAX_NOTES_PER_STEP]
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
        """The open run (latest started), else the run that finished last.

        An open run that has said nothing since a run started after it and
        finished is not current: its writer was most likely killed, and it must
        not stand in front of newer runs for ever. It is current again as soon
        as it reports anything."""
        finished = [r for r in self._runs.values() if r["id"] in self._ended_order]
        latest = max(finished, key=lambda r: self._ended_order[r["id"]]) if finished else None
        open_runs = [r for r in self._runs.values() if r["status"] == "running"]
        if open_runs:
            run = max(open_runs, key=lambda r: self._started_order.get(r["id"], 0))
            superseded = (
                latest is not None
                and self._started_order.get(latest["id"], 0) > self._started_order.get(run["id"], 0)
                and self._ended_order[latest["id"]] > self._activity.get(run["id"], 0)
            )
            return copy.deepcopy(latest if superseded else run)
        return copy.deepcopy(latest) if latest is not None else None

    def get(self, run_id: str) -> dict[str, Any] | None:
        run = self._runs.get(run_id)
        return copy.deepcopy(run) if run is not None else None

    def runs(self) -> list[dict[str, Any]]:
        return [copy.deepcopy(r) for r in self._runs.values()]


class EventTail:
    """Incremental reader for events.jsonl.

    `seq` is the 1-based line number in the file as it is now. When the file is
    deleted, truncated or replaced, reading restarts at line 1 and `generation`
    goes up by one. The file is kept open between polls, so lines written to it
    just before it was deleted or replaced are still read first. `revision`
    goes up whenever the run state changed without a new event (a reset, or a
    run given up as lost).
    """

    MAX_EVENTS = 5000
    HEAD_BYTES = 256

    def __init__(
        self,
        path: Path,
        reducer: RunReducer | None = None,
        sanitize: Callable[[Any], Any] | None = None,
        clock: Callable[[], float] = time.monotonic,
        detach_grace: float = DETACH_GRACE_SECONDS,
    ) -> None:
        self.path = path
        self.reducer = reducer or RunReducer()
        # Applied to every event before it is kept or reduced (secret scrubbing).
        self.sanitize = sanitize
        self.generation = 0
        self.revision = 0
        self._clock = clock
        self._detach_grace = detach_grace
        self._lock = threading.Lock()
        self._fh: BinaryIO | None = None
        self._ident: tuple[int, int] | None = None
        self._offset = 0
        self._line = 0
        self._head = b""
        self._events: list[dict[str, Any]] = []

    def close(self) -> None:
        with self._lock:
            self._close()

    def __del__(self) -> None:
        self._close()

    def _close(self) -> None:
        if self._fh is not None:
            try:
                self._fh.close()
            except OSError:
                pass
        self._fh = None
        self._ident = None

    def _reset(self, now: float) -> None:
        self._close()
        self._offset = 0
        self._line = 0
        self._head = b""
        self._events = []
        self.generation += 1
        self.revision += 1
        # Nothing on disk says these runs are running any more.
        self.reducer.detach_open(now, self._detach_grace)

    def poll(self) -> list[dict[str, Any]]:
        """Read whatever is new. Returns the new events, each with `seq`."""
        with self._lock:
            now = self._clock()
            fresh: list[dict[str, Any]] = []
            try:
                stat = os.stat(self.path)
            except OSError:
                stat = None

            if self._fh is not None:
                replaced = stat is None or (stat.st_ino, stat.st_dev) != self._ident
                if replaced:
                    # Deleted or replaced. The old file is still readable through
                    # the open handle: take what was written to it before it went
                    # (teardown writes run.end and removes generated/ at once).
                    fresh.extend(self._read(final=True))
                    self._reset(now)
                elif stat is not None and (stat.st_size < self._offset or self._head_changed()):
                    # Truncated or rewritten in place: what was not read is gone.
                    self._reset(now)

            if stat is not None:
                if self._fh is None:
                    try:
                        self._fh = open(self.path, "rb")  # kept open across polls
                        opened = os.fstat(self._fh.fileno())
                        self._ident = (opened.st_ino, opened.st_dev)
                    except OSError:
                        self._close()
                if self._fh is not None:
                    fresh.extend(self._read())

            if self.reducer.expire(now):
                self.revision += 1
            return [dict(e) for e in fresh]

    def _read(self, final: bool = False) -> list[dict[str, Any]]:
        """Read from the open file. Only whole lines, because a writer may be
        halfway through the last one; `final` takes the rest too, because
        nobody can finish a line in a file that has been removed."""
        if self._fh is None:
            return []
        try:
            if not self._head:
                self._head = os.pread(self._fh.fileno(), self.HEAD_BYTES, 0)
            self._fh.seek(self._offset)
            chunk = self._fh.read()
        except OSError:
            return []
        if final:
            complete = chunk if chunk.endswith(b"\n") or not chunk else chunk + b"\n"
        else:
            complete = chunk[: chunk.rfind(b"\n") + 1]
        if not complete:
            return []
        self._offset += len(chunk) if final else len(complete)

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
        return fresh

    def _head_changed(self) -> bool:
        """True when the start of the file differs from what was read before."""
        if not self._head or self._fh is None:
            return False
        try:
            return os.pread(self._fh.fileno(), len(self._head), 0) != self._head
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
