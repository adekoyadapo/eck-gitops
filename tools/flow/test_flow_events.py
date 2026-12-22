#!/usr/bin/env python3
"""Stubbed runs of the GitOps scripts that emit flow step events.

Each test copies scripts/ into a sandbox, replaces every script the one under
test calls with a stub, and puts stub kubectl, k3d, helm, docker, curl, argocd
and git first on a PATH that holds nothing else but /usr/bin and /bin. Nothing
here can reach a real cluster, registry or Git remote.

Two things are checked for every case:

  * the events a run emits: valid, the run always closed, every plan step
    explained and none left pending or running;
  * that FLOW_EVENTS=0 changes nothing else: same exit code, same output, same
    commands run, same files written.

Set FLOW_TEST_DUMP=<dir> to write each case's event stream as a text file.

    python3 -m unittest discover -s tools/flow -p 'test_*.py'
"""

from __future__ import annotations

import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any

FLOW_DIR = Path(__file__).resolve().parent
REPO_ROOT = FLOW_DIR.parents[1]
if str(FLOW_DIR) not in sys.path:
    sys.path.insert(0, str(FLOW_DIR))

import flow_contract  # noqa: E402
from flow_runs import RunReducer  # noqa: E402

BASH = "/bin/bash"
RUN_ID = "20261220-180000"
FROM, TO = "8.19.5", "8.19.26"

# Run for real. Everything else under scripts/ becomes a stub.
REAL_SCRIPTS = {
    "common.sh",
    "evidence.sh",
    "upgrade.sh",
    "gate0.sh",
    "rollback_config.sh",
    "teardown.sh",
    "scenario_happy.sh",
    "scenario_bad_tag.sh",
    "scenario_mid_upgrade_fail.sh",
    "scenario_restore_rollback.sh",
    "scenario_kibana_fail.sh",
}

# The scripts behind `make up`, and the plan step each reports as. Their own
# first lines run for real (up to flow_stage); the work below is stubbed.
BOOTSTRAP_STAGES = {
    "preflight.sh": "preflight",
    "validate_version.sh": "validate-images",
    "create_cluster.sh": "cluster",
    "install_ingress.sh": "ingress",
    "install_eck.sh": "eck-operator",
    "install_argocd.sh": "argocd",
    "tools_argocd.sh": "argocd-cli",
    "install_gitea.sh": "gitea",
    "gitea_repo.sh": "gitea-repo",
    "install_minio.sh": "minio",
    "bootstrap_argocd.sh": "argocd-app",
    "bootstrap_data.sh": "seed-data",
    "app_build.sh": "app-build",
    "app_deploy.sh": "app-deploy",
    "traffic.sh": "traffic",
    "access.sh": "access",
}

TOUCHED_SCRIPTS = sorted(
    {"lib/flow_events.sh"} | (REAL_SCRIPTS - {"common.sh", "evidence.sh"}) | set(BOOTSTRAP_STAGES)
)

STUB_BODY = r"""
# ── stub body (tools/flow/test_flow_events.py) ──
_stub_name="$(basename "$0")"
printf '%s %s\n' "${_stub_name}" "$*" >>"${STUB_LOG}"
echo "stub: ${_stub_name} $*"
if [[ -f "${STUB_DIR}/on_${_stub_name}" ]]; then
  # shellcheck disable=SC1090
  source "${STUB_DIR}/on_${_stub_name}"
fi
case " ${STUB_FAIL:-} " in
  *" ${_stub_name} "*) echo "stub: ${_stub_name} failing" >&2; exit 1 ;;
esac
exit 0
"""

STUB_SCRIPT = "#!/usr/bin/env bash\nset -euo pipefail\n" + STUB_BODY

# The scripts behind `make up` end the way the real ones do: with flow_done.
assert STUB_BODY.endswith("exit 0\n")
STAGE_STUB_BODY = STUB_BODY[: -len("exit 0\n")] + "flow_done\n"

STUB_TOOL = r"""#!/bin/bash
# Stub for kubectl, k3d, helm, docker, curl, argocd, git, brew and mc.
tool="$(basename "$0")"
printf '%s %s\n' "${tool}" "$*" >>"${STUB_LOG}"
args=" $* "
case "${tool}" in
  kubectl)
    case "${args}" in
      *" get secret "*) printf '%s' "c3R1Yi1wYXNzd29yZA==" ;;
      *" get application "*) printf '%s' "${STUB_ARGO_REVISION:-main}" ;;
      *" get elasticsearch "*" -o json "*) cat "${STUB_DIR}/es.json" 2>/dev/null ;;
      *" get kibana "*" -o json "*) cat "${STUB_DIR}/kb.json" 2>/dev/null ;;
      *" get pods "*" -o json "*)
        # Pods are named after the cluster the label selector asks for.
        name="$(printf '%s' "$*" | sed -n 's/.*cluster-name=\([a-z0-9]*\).*/\1/p')"
        sed "s/es01-es-/${name:-es01}-es-/g" "${STUB_DIR}/pods.json" 2>/dev/null ;;
      *" get elasticsearch es02 "*) [[ "${STUB_ES02:-1}" == "1" ]] || exit 1 ;;
      *" get elasticsearch "*) cat "${STUB_DIR}/es_version" ;;
      *" run "*) printf '{"mode":"pause"}\n' ;;
      *) ;;
    esac
    ;;
  curl)
    for url in "$@"; do :; done
    case "${url}" in
      */_cluster/health*) echo '{"status":"green"}' ;;
      */_count*) echo '{"count":42}' ;;
      */_cat/indices*) echo '[]' ;;
      */_refresh*|*/_flush*) echo '{"_shards":{"failed":0}}' ;;
      */stats) echo '{"totals":{}}' ;;
      *) printf '{"version":{"number":"%s"},"cluster_uuid":"stub-uuid"}\n' "$(cat "${STUB_DIR}/es_version")" ;;
    esac
    ;;
  argocd)
    case "${args}" in
      *" app sync "*|*" app wait "*)
        if [[ "${STUB_ARGOCD_FAIL:-0}" == "1" ]]; then
          echo "stub argocd: the application did not become healthy" >&2
          exit 1
        fi
        ;;
      *) ;;
    esac
    ;;
  git)
    case "${args}" in
      *" rev-parse --abbrev-ref HEAD "*) echo "${STUB_BRANCH:-scratch/20261220-180000}" ;;
      *" show "*) cat "${STUB_REPO}/charts/eck-stack/values.yaml" ;;
      *" diff --cached --quiet "*) exit 1 ;;
      *) ;;
    esac
    ;;
  k3d)
    case "${args}" in
      *" cluster get "*) [[ "${STUB_K3D_EXISTS:-1}" == "1" ]] || exit 1 ;;
      *) ;;
    esac
    ;;
  *) ;;
esac
exit 0
"""

STUB_TOOLS = ("kubectl", "k3d", "helm", "docker", "curl", "argocd", "git", "brew", "mc", "open")

TIME_RE = re.compile(r"\[\d{2}:\d{2}:\d{2}\]")
ISO_RE = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z")
EPOCH_RE = re.compile(r"\b1[0-9]{9}\b")


def have_tools() -> bool:
    return bool(shutil.which("jq")) and Path(BASH).exists() and bool(shutil.which("make"))


def es_doc(spec: str, status: str, phase: str = "Ready") -> dict[str, Any]:
    return {
        "kind": "Elasticsearch",
        "metadata": {"name": "es01"},
        "spec": {"version": spec},
        "status": {"version": status, "phase": phase, "health": "green"},
    }


def pods_doc(version: str, names: tuple[str, ...]) -> dict[str, Any]:
    return {
        "items": [
            {
                "metadata": {"name": name, "labels": {"elasticsearch.k8s.elastic.co/version": version}},
                "status": {"conditions": [{"type": "Ready", "status": "True"}]},
            }
            for name in names
        ]
    }


class Sandbox:
    """A throwaway copy of the repo's scripts with everything external stubbed."""

    def __init__(self, base: Path) -> None:
        self.root = base / "repo"
        self.bin = base / "bin"
        self.stub_dir = base / "stub"
        self.log = base / "stub.log"
        self.home = base / "home"
        for folder in (self.root, self.bin, self.stub_dir, self.home):
            folder.mkdir(parents=True)

        shutil.copytree(REPO_ROOT / "scripts", self.root / "scripts")
        for path in sorted((self.root / "scripts").glob("*.sh")):
            if path.name in REAL_SCRIPTS:
                continue
            if path.name in BOOTSTRAP_STAGES:
                self._stub_below_stage(path)
            else:
                path.write_text(STUB_SCRIPT, encoding="utf-8")
            path.chmod(path.stat().st_mode | stat.S_IXUSR)
        (self.root / "config").mkdir()
        shutil.copy(REPO_ROOT / "config" / "versions.yaml", self.root / "config" / "versions.yaml")
        (self.root / "charts" / "eck-stack").mkdir(parents=True)
        shutil.copy(REPO_ROOT / "charts" / "eck-stack" / "values.yaml", self.root / "charts" / "eck-stack" / "values.yaml")
        shutil.copy(REPO_ROOT / "Makefile", self.root / "Makefile")
        (self.root / "mk").mkdir()
        shutil.copy(REPO_ROOT / "mk" / "flow.mk", self.root / "mk" / "flow.mk")

        for tool in STUB_TOOLS:
            path = self.bin / tool
            path.write_text(STUB_TOOL, encoding="utf-8")
            path.chmod(0o755)
        os.symlink(shutil.which("jq") or "jq", self.bin / "jq")
        os.symlink(sys.executable, self.bin / "python3")

        self.set_version(FROM)
        (self.stub_dir / "kb.json").write_text(
            json.dumps({"spec": {"version": FROM}, "status": {"version": FROM, "health": "green"}}), encoding="utf-8"
        )
        (self.stub_dir / "pods.json").write_text(json.dumps(pods_doc(FROM, ())), encoding="utf-8")

    @staticmethod
    def _stub_below_stage(path: Path) -> None:
        lines = path.read_text(encoding="utf-8").splitlines()
        stage = next(i for i, line in enumerate(lines) if line.startswith("flow_stage "))
        assert lines[-1] == "flow_done", path.name
        kept = lines[: stage + 1]
        # app_deploy.sh sets its own EXIT trap further down and re-arms the guard.
        for i, line in enumerate(lines):
            if line.startswith("trap ") and i > stage:
                kept += ['tmp_ca="$(mktemp)"', line, lines[i + 1]]
                assert lines[i + 1] == "flow_run_guard", path.name
        path.write_text("\n".join(kept) + "\n" + STAGE_STUB_BODY, encoding="utf-8")

    def set_version(self, version: str) -> None:
        (self.stub_dir / "es_version").write_text(version, encoding="utf-8")
        (self.stub_dir / "es.json").write_text(json.dumps(es_doc(version, version)), encoding="utf-8")

    def upgrade_on_sync(self, target: str = TO) -> None:
        """When the (stubbed) Argo CD sync runs, the cluster ends up on `target`."""
        after = self.stub_dir / "after"
        after.mkdir(exist_ok=True)
        (after / "es.json").write_text(json.dumps(es_doc(target, target)), encoding="utf-8")
        (after / "kb.json").write_text(
            json.dumps({"spec": {"version": target}, "status": {"version": target, "health": "green"}}), encoding="utf-8"
        )
        (after / "pods.json").write_text(
            json.dumps(pods_doc(target, ("es01-es-default-0", "es01-es-default-1", "es01-es-default-2"))), encoding="utf-8"
        )
        (after / "es_version").write_text(target, encoding="utf-8")
        (self.stub_dir / "on_upgrade_sync.sh").write_text(f'cp "{after}"/* "{self.stub_dir}/"\n', encoding="utf-8")

    def block(self, stub: str, first: str = "") -> Path:
        """Make the stub `stub` stop and wait (for a signal). Returns the file
        that appears once it is waiting."""
        marker = self.stub_dir / "blocked"
        (self.stub_dir / f"on_{stub}").write_text(f'{first}\n: >"{marker}"\nsleep 60\n', encoding="utf-8")
        return marker

    def env(self, **extra: str) -> dict[str, str]:
        env = {
            "PATH": f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": str(self.home),
            "LANG": "C",
            "STUB_LOG": str(self.log),
            "STUB_DIR": str(self.stub_dir),
            "STUB_REPO": str(self.root),
            "RUN_ID": RUN_ID,
            "GATE0_INFLIGHT_DRAIN_SECONDS": "0",
            "GATE0_POST_FLUSH_SECONDS": "0",
            "FLOW_WATCH_INTERVAL": "1",
        }
        env.update(extra)
        return env

    def run(self, argv: list[str], *, stdin: str = "", **env: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            argv,
            cwd=self.root,
            env=self.env(**env),
            input=stdin,
            capture_output=True,
            text=True,
            timeout=120,
        )

    # ── what a run left behind ─────────────────────────────────────────────

    @property
    def events_file(self) -> Path:
        return self.root / "generated" / "flow" / "events.jsonl"

    def events(self) -> list[dict[str, Any]]:
        if not self.events_file.exists():
            return []
        return [json.loads(line) for line in self.events_file.read_text(encoding="utf-8").splitlines() if line.strip()]

    def commands(self) -> list[str]:
        if not self.log.exists():
            return []
        lines = self.log.read_text(encoding="utf-8").splitlines()
        # The roll watcher only exists when events are on; its reads are the one
        # expected difference, and they are `kubectl get` with a request timeout.
        return [self.normalise(line) for line in lines if " --request-timeout=5s " not in line]

    def watcher_commands(self) -> list[str]:
        if not self.log.exists():
            return []
        return [line for line in self.log.read_text(encoding="utf-8").splitlines() if " --request-timeout=5s " in line]

    def normalise(self, text: str) -> str:
        text = text.replace(str(self.root), "<REPO>").replace(str(self.root.parent), "<SANDBOX>")
        text = re.sub(r"/[^\s'\"]*/tmp\.[A-Za-z0-9]+", "<TMPFILE>", text)
        text = TIME_RE.sub("[TIME]", text)
        # gate0.sh names its one-shot pod after its own pid.
        text = re.sub(r"\bgate0-mode-\d+-", "gate0-mode-<PID>-", text)
        text = ISO_RE.sub("<TS>", text)
        return EPOCH_RE.sub("<EPOCH>", text)

    def files(self) -> dict[str, str]:
        """Every file the run wrote, except the event log itself."""
        out: dict[str, str] = {}
        for path in sorted(self.root.rglob("*")):
            rel = path.relative_to(self.root).as_posix()
            if not path.is_file() or rel.startswith(("scripts/", "generated/flow/")) or "__pycache__" in rel:
                continue
            out[rel] = self.normalise(path.read_text(encoding="utf-8", errors="replace"))
        return out


class Outcome:
    def __init__(self, sandbox: Sandbox, done: subprocess.CompletedProcess[str]) -> None:
        self.sandbox = sandbox
        self.rc = done.returncode
        self.stdout = sandbox.normalise(done.stdout)
        self.stderr = sandbox.normalise(done.stderr)
        self.commands = sandbox.commands()
        self.files = sandbox.files()
        self.events = sandbox.events()
        reducer = RunReducer()
        for seq, ev in enumerate(self.events, start=1):
            reducer.apply({**ev, "seq": seq})
        self.reducer = reducer
        self.runs = reducer.runs()

    @property
    def run(self) -> dict[str, Any]:
        assert len(self.runs) == 1, [r["id"] for r in self.runs]
        return self.runs[0]

    def steps(self) -> dict[str, str]:
        return {s["id"]: s["status"] for s in self.run["steps"]}

    def step(self, step_id: str) -> dict[str, Any]:
        return next(s for s in self.run["steps"] if s["id"] == step_id)


@unittest.skipUnless(have_tools(), "needs /bin/bash, jq and make")
class ScriptCase(unittest.TestCase):
    maxDiff = None

    def sandbox(self) -> Sandbox:
        base = Path(tempfile.mkdtemp(prefix="flow-scripts-")).resolve()
        self.addCleanup(shutil.rmtree, base, True)
        return Sandbox(base)

    def both(
        self,
        argv: list[str],
        *,
        prepare: Any = None,
        stdin: str = "",
        name: str | None = None,
        **env: str,
    ) -> Outcome:
        """Run once with events and once with FLOW_EVENTS=0, in separate
        sandboxes; require that nothing but the event log differs; return the
        run with events."""
        outcomes = []
        for flag in ("1", "0"):
            box = self.sandbox()
            if prepare:
                prepare(box)
            done = box.run(argv, stdin=stdin, FLOW_EVENTS=flag, **env)
            outcomes.append(Outcome(box, done))
        on, off = outcomes

        self.assertEqual(off.events, [], "FLOW_EVENTS=0 still wrote events")
        self.assertFalse((off.sandbox.root / "generated" / "flow").exists(), "FLOW_EVENTS=0 created generated/flow")
        self.assertEqual(off.sandbox.watcher_commands(), [], "FLOW_EVENTS=0 still started the roll watcher")
        self.assertEqual(on.rc, off.rc, f"exit code changed\n{on.stderr}\n--- vs ---\n{off.stderr}")
        self.assertEqual(on.stdout, off.stdout)
        self.assertEqual(on.stderr, off.stderr)
        self.assertEqual(on.commands, off.commands)
        self.assertEqual(on.files, off.files)
        for line in on.sandbox.watcher_commands():
            self.assertRegex(line, r"^kubectl --context \S+ --request-timeout=5s -n \S+ get ", "the watcher must only read")

        self.check_events(on)
        self.dump(name or self.id().split(".")[-1], argv, env, on)
        return on

    def check_events(self, outcome: Outcome) -> None:
        for index, ev in enumerate(outcome.events, start=1):
            report = flow_contract.validate_flow_event(ev)
            self.assertEqual([str(e) for e in report.errors], [], f"event {index}: {ev}")
            self.assertEqual([str(w) for w in report.warnings], [], f"event {index}: {ev}")
        for run in outcome.runs:
            report = flow_contract.Report()
            flow_contract.run_state(run, "run", report)
            self.assertEqual([str(e) for e in report.errors], [])
            self.assertEqual(run["flow"], "gitops")
            self.assertIn(run["status"], ("ok", "failed", "rolled-back"), "the run was left open")
            self.assertIsNotNone(run["endedAt"])
            for step in run["steps"]:
                self.assertIn(step["status"], ("ok", "failed", "skipped", "rolled-back"), f"step {step['id']} was left {step['status']}")
        for ev in outcome.events:
            if ev["type"] == "run.start":
                self.assertTrue(ev["data"]["plan"], "a run must declare its plan")
                for step in ev["data"]["plan"]:
                    self.assertTrue(step.get("explain"), f"plan step {step['id']} has no explain sentence")
                    self.assertTrue(step.get("title"))
                ids = [s["id"] for s in ev["data"]["plan"]]
                self.assertEqual(len(ids), len(set(ids)), "plan step ids must be unique")
        if outcome.events:
            self.assertFalse((outcome.sandbox.root / "generated" / "flow" / "current_run").exists(), "run marker left behind")
        leftovers = list((outcome.sandbox.root / "generated" / "flow").glob("roll-watch.*")) if outcome.events else []
        self.assertEqual(leftovers, [])

    def dump(self, name: str, argv: list[str], env: dict[str, str], outcome: Outcome) -> None:
        folder = os.environ.get("FLOW_TEST_DUMP")
        if not folder:
            return
        Path(folder).mkdir(parents=True, exist_ok=True)
        shown = " ".join(f"{k}={v}" for k, v in env.items())
        lines = [f"$ {shown + ' ' if shown else ''}{' '.join(argv)}   -> exit {outcome.rc}", ""]
        for ev in outcome.events:
            kind = ev["type"]
            if kind == "run.start":
                data = ev["data"]
                extra = " ".join(f"{k}={data[k]}" for k in ("scenario", "from", "to") if data.get(k))
                lines.append(f"run.start  kind={data['kind']} {extra} title={ev.get('title')!r}")
                lines.append(f"           plan: {' > '.join(s['id'] for s in data['plan'])}")
            elif kind == "run.end":
                detail = f"  ({ev['detail']})" if ev.get("detail") else ""
                lines.append(f"run.end    {ev.get('status')}{detail}")
            elif kind == "note":
                lines.append(f"note       {ev.get('step') or '-':<20} {ev.get('detail', '')}")
            else:
                detail = f"  ({ev['detail']})" if ev.get("detail") else ""
                status = "" if kind == "step.start" else f" {ev.get('status')}"
                lines.append(f"{kind:<10} {ev.get('step'):<20}{status}{detail}")
        (Path(folder) / f"{name}.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")


# ── make upgrade / patch / gated ────────────────────────────────────────────


class UpgradeTests(ScriptCase):
    def upgrade(self, kind: str = "upgrade", *, fail: str = "", stdin: str = "", **env: str) -> Outcome:
        env.setdefault("TARGET_VERSION", TO)
        return self.both(
            [BASH, "scripts/upgrade.sh", kind],
            prepare=lambda box: box.upgrade_on_sync(),
            stdin=stdin,
            STUB_FAIL=fail,
            **env,
        )

    def test_upgrade(self) -> None:
        out = self.upgrade()
        self.assertEqual(out.rc, 0, out.stderr)
        run = out.run
        self.assertEqual((run["id"], run["kind"], run["status"], run["from"], run["to"]), (RUN_ID, "upgrade", "ok", FROM, TO))
        self.assertEqual(
            [s["id"] for s in run["steps"]],
            [
                "validate-images",
                "preflight",
                "snapshot",
                "scratch-branch",
                "git-push",
                "traffic",
                "argocd-sync",
                "roll-elasticsearch",
                "roll-kibana",
                "verify",
                "app-start",
            ],
        )
        self.assertEqual(set(out.steps().values()), {"ok"})
        self.assertEqual(out.step("argocd-sync")["actor"], "argocd")
        self.assertEqual(out.step("roll-elasticsearch")["actor"], "eck-operator")
        notes = [n["detail"] for n in out.step("roll-elasticsearch")["notes"]]
        self.assertEqual(notes, [f"es01-es-default-{i} is running {TO}" for i in range(3)])
        types = [(e["type"], e.get("step")) for e in out.events]
        self.assertLess(types.index(("step.start", "argocd-sync")), types.index(("step.start", "roll-elasticsearch")))
        self.assertLess(types.index(("step.end", "roll-kibana")), types.index(("step.end", "argocd-sync")))
        self.assertEqual(out.events[0]["command"], "make upgrade")

    def test_patch(self) -> None:
        out = self.upgrade("patch")
        self.assertEqual((out.rc, out.run["kind"], out.run["status"]), (0, "patch", "ok"))

    def test_upgrade_gated_waits_at_each_gate(self) -> None:
        out = self.upgrade("upgrade-gated", stdin="\n" * 12)
        self.assertEqual((out.rc, out.run["status"]), (0, "ok"), out.stderr)
        waits = [e["detail"] for e in out.events if e["type"] == "note" and e.get("actor") == "engineer"]
        self.assertEqual(len(waits), 6)
        self.assertTrue(all(w.startswith("Waiting for confirmation:") for w in waits))

    def test_upgrade_gated_declined(self) -> None:
        out = self.upgrade("patch-gated", stdin="\n\nn\n")
        self.assertEqual(out.rc, 1)
        self.assertEqual(out.run["status"], "failed")
        steps = out.steps()
        self.assertEqual((steps["preflight"], steps["snapshot"], steps["scratch-branch"], steps["verify"]), ("ok", "ok", "skipped", "skipped"))

    def test_second_cluster_has_no_kibana_or_app_steps(self) -> None:
        out = self.upgrade(CLUSTER="es02")
        self.assertEqual((out.rc, out.run["status"]), (0, "ok"), out.stderr)
        self.assertEqual(
            [s["id"] for s in out.run["steps"]],
            ["validate-images", "preflight", "snapshot", "scratch-branch", "git-push", "argocd-sync", "roll-elasticsearch", "verify"],
        )
        # The roll watcher follows the pods of the cluster being upgraded.
        notes = [n["detail"] for n in out.step("roll-elasticsearch")["notes"]]
        self.assertEqual(notes, [f"es02-es-default-{i} is running {TO}" for i in range(3)])

    def test_each_failure_closes_the_run(self) -> None:
        order = ["validate-images", "preflight", "snapshot", "scratch-branch", "git-push", "traffic", "argocd-sync", "roll-elasticsearch", "roll-kibana", "verify", "app-start"]
        cases = {
            "validate_version.sh": "validate-images",
            "upgrade_preflight.sh": "preflight",
            "upgrade_snapshot.sh": "snapshot",
            "scratch_branch.sh": "scratch-branch",
            "upgrade_push.sh": "git-push",
            "upgrade_sync.sh": "argocd-sync",
            "verify_gates.sh": "verify",
        }
        for script, failed_step in cases.items():
            with self.subTest(script=script):
                out = self.both(
                    [BASH, "scripts/upgrade.sh", "upgrade"],
                    prepare=lambda box: box.upgrade_on_sync(),
                    name=f"test_upgrade_fails_at_{failed_step}",
                    STUB_FAIL=script,
                    TARGET_VERSION=TO,
                )
                self.assertEqual(out.rc, 1)
                self.assertEqual(out.run["status"], "failed")
                steps = out.steps()
                self.assertEqual(steps[failed_step], "failed")
                for step_id in order[: order.index(failed_step)]:
                    if step_id.startswith("roll-"):
                        continue
                    self.assertEqual(steps[step_id], "ok", step_id)
                for step_id in order[order.index(failed_step) + 1 :]:
                    expected = ("skipped",) if not step_id.startswith("roll-") else ("skipped", "failed", "ok")
                    self.assertIn(steps[step_id], expected, step_id)
                self.assertEqual(out.events[-1]["type"], "run.end")

    def test_invalid_target_emits_nothing(self) -> None:
        out = self.both([BASH, "scripts/upgrade.sh", "upgrade"], TARGET_VERSION="7.0.0")
        self.assertEqual(out.rc, 1)
        self.assertEqual(out.events, [])


# ── make gate0 ──────────────────────────────────────────────────────────────


class Gate0Tests(ScriptCase):
    def test_gate0(self) -> None:
        out = self.both([BASH, "scripts/gate0.sh"])
        self.assertEqual(out.rc, 0, out.stderr)
        self.assertEqual((out.run["kind"], out.run["status"]), ("snapshot", "ok"))
        self.assertEqual(
            [(s["id"], s["status"]) for s in out.run["steps"]],
            [
                ("snapshot-repo", "ok"),
                ("app-stop", "ok"),
                ("baseline", "ok"),
                ("snapshot", "ok"),
                ("restore", "ok"),
                ("es02-snapshot-repo", "ok"),
                ("es02-snapshot", "ok"),
                ("app-start", "ok"),
            ],
        )
        self.assertEqual(len([e for e in out.events if e["type"] == "run.start"]), 1, "the es02 pass must join the run")

    def test_gate0_without_a_second_cluster(self) -> None:
        out = self.both([BASH, "scripts/gate0.sh"], STUB_ES02="0")
        self.assertEqual((out.rc, out.run["status"]), (0, "ok"))
        steps = out.steps()
        self.assertEqual((steps["es02-snapshot-repo"], steps["es02-snapshot"]), ("skipped", "skipped"))

    def test_gate0_for_the_second_cluster_only(self) -> None:
        out = self.both([BASH, "scripts/gate0.sh"], CLUSTER="es02")
        self.assertEqual((out.rc, out.run["status"]), (0, "ok"))
        self.assertEqual(out.steps(), {"es02-snapshot-repo": "ok", "es02-snapshot": "ok"})

    def test_gate0_failures(self) -> None:
        for script, failed in (("snapshot_take.sh", "snapshot"), ("restore_drill.sh", "restore"), ("slm_setup.sh", "snapshot-repo")):
            with self.subTest(script=script):
                out = self.both([BASH, "scripts/gate0.sh"], name=f"test_gate0_fails_at_{failed}", STUB_FAIL=script)
                self.assertEqual(out.rc, 1)
                self.assertEqual(out.run["status"], "failed")
                steps = out.steps()
                self.assertEqual(steps[failed], "failed")
                # Gate 0 carries on after a failed check, but never reaches es02.
                self.assertEqual(steps["app-start"], "ok")
                self.assertEqual(steps["es02-snapshot"], "skipped")


# ── scenarios ───────────────────────────────────────────────────────────────


class ScenarioTests(ScriptCase):
    def test_happy(self) -> None:
        out = self.both([BASH, "scripts/scenario_happy.sh"], prepare=lambda box: box.upgrade_on_sync(), TARGET_VERSION=TO)
        self.assertEqual(out.rc, 0, out.stderr)
        run = out.run
        self.assertEqual((run["kind"], run["scenario"], run["status"]), ("scenario", "happy", "ok"))
        ids = [s["id"] for s in run["steps"]]
        self.assertEqual((ids[0], ids[-1]), ("evidence-start", "evidence"))
        self.assertIn("roll-elasticsearch", ids)
        self.assertEqual(set(out.steps().values()), {"ok"})
        self.assertEqual(len([e for e in out.events if e["type"] == "run.start"]), 1, "upgrade.sh must join the scenario's run")
        self.assertTrue(any(e["type"] == "note" and f"from {FROM} to {TO}" in e.get("detail", "") for e in out.events))

    def test_happy_when_the_upgrade_fails(self) -> None:
        out = self.both(
            [BASH, "scripts/scenario_happy.sh"],
            prepare=lambda box: box.upgrade_on_sync(),
            TARGET_VERSION=TO,
            STUB_FAIL="verify_gates.sh",
        )
        self.assertEqual(out.rc, 1)
        self.assertEqual(out.run["status"], "failed")
        steps = out.steps()
        self.assertEqual((steps["verify"], steps["app-start"], steps["evidence"]), ("failed", "skipped", "ok"))

    def test_bad_tag(self) -> None:
        out = self.both([BASH, "scripts/scenario_bad_tag.sh"], STUB_ARGOCD_FAIL="1")
        self.assertEqual(out.rc, 0, out.stderr)
        run = out.run
        self.assertEqual((run["scenario"], run["status"], run["from"]), ("bad-tag", "rolled-back", FROM))
        self.assertEqual(
            [(s["id"], s["status"]) for s in run["steps"]],
            [
                ("evidence-start", "ok"),
                ("scratch-branch", "ok"),
                ("git-push", "ok"),
                ("argocd-sync", "failed"),
                ("assert-version", "ok"),
                ("git-revert", "ok"),
                ("rollback-sync", "ok"),
                ("evidence", "ok"),
            ],
        )
        self.assertEqual(len([e for e in out.events if e["type"] == "run.start"]), 1, "rollback_config.sh must join the run")

    def test_bad_tag_when_the_rollback_fails(self) -> None:
        out = self.both([BASH, "scripts/scenario_bad_tag.sh"], STUB_ARGOCD_FAIL="1", STUB_FAIL="upgrade_sync.sh")
        self.assertEqual(out.rc, 1)
        self.assertEqual(out.run["status"], "failed")
        steps = out.steps()
        self.assertEqual((steps["git-revert"], steps["rollback-sync"], steps["evidence"]), ("ok", "failed", "skipped"))

    def test_mid_upgrade_fail(self) -> None:
        out = self.both([BASH, "scripts/scenario_mid_upgrade_fail.sh"], STUB_ARGOCD_FAIL="1", TARGET_VERSION=TO)
        self.assertEqual(out.rc, 0, out.stderr)
        run = out.run
        self.assertEqual((run["scenario"], run["status"], run["from"], run["to"]), ("mid-upgrade-fail", "ok", FROM, TO))
        self.assertEqual(
            [(s["id"], s["status"]) for s in run["steps"]],
            [
                ("evidence-start", "ok"),
                ("preflight", "ok"),
                ("snapshot", "ok"),
                ("scratch-branch", "ok"),
                ("git-push", "ok"),
                ("argocd-sync", "failed"),
                ("terminate-sync", "ok"),
                ("git-recover", "ok"),
                ("rollback-sync", "ok"),
                ("evidence", "ok"),
            ],
        )

    def test_mid_upgrade_fail_falls_back_to_restore(self) -> None:
        out = self.both(
            [BASH, "scripts/scenario_mid_upgrade_fail.sh"], STUB_ARGOCD_FAIL="1", TARGET_VERSION=TO, STUB_FAIL="upgrade_sync.sh"
        )
        self.assertEqual(out.rc, 0, out.stderr)
        self.assertEqual(out.run["status"], "rolled-back")
        steps = out.steps()
        self.assertEqual((steps["rollback-sync"], steps["restore-rollback"], steps["evidence"]), ("failed", "ok", "ok"))
        ids = [s["id"] for s in out.run["steps"]]
        self.assertEqual(ids.index("restore-rollback"), ids.index("rollback-sync") + 1)
        self.assertTrue(out.step("restore-rollback")["title"])

    def test_mid_upgrade_fail_bounds_stalled_wait_and_logs_progress(self) -> None:
        box = self.sandbox()
        argo = box.bin / "argocd"
        argo.write_text(
            '#!/bin/bash\n'
            'printf "argocd %s\\n" "$*" >>"${STUB_LOG}"\n'
            'case " $* " in\n'
            '  *" app wait "*) sleep 30 ;;\n'
            'esac\n'
            'exit 0\n',
            encoding="utf-8",
        )
        argo.chmod(0o755)
        t0 = time.monotonic()
        done = box.run(
            [BASH, "scripts/scenario_mid_upgrade_fail.sh"],
            FLOW_EVENTS="1",
            TARGET_VERSION=TO,
            SCENARIO3_STALL_TIMEOUT="2",
            SCENARIO3_PROGRESS_INTERVAL="1",
            SCENARIO3_TIMEOUT="30",
        )
        elapsed = time.monotonic() - t0
        out = Outcome(box, done)
        self.assertEqual(out.rc, 0, out.stderr)
        self.assertLess(elapsed, 12.0, "stalled argocd app wait was not bounded")
        self.assertIn("Progress [argocd-wait-throttle]:", out.stdout)
        self.assertIn("argocd app sync eck-gitops --prune --async", out.commands)
        self.assertIn("argocd app terminate-op eck-gitops", out.commands)
        values_after = (box.root / "charts" / "eck-stack" / "values.yaml").read_text(encoding="utf-8")
        self.assertNotIn("cpu: 10m", values_after)
        self.assertIn('targetCluster: "es01"', values_after)
        self.check_events(out)
        self.assertEqual((out.run["status"], out.steps()["argocd-sync"], out.steps()["rollback-sync"]), ("ok", "failed", "ok"))

    def test_mid_upgrade_fail_hard_deadline_runs_cleanup_trap(self) -> None:
        box = self.sandbox()
        (box.stub_dir / "on_upgrade_sync.sh").write_text("sleep 30\n", encoding="utf-8")
        t0 = time.monotonic()
        done = box.run(
            [BASH, "scripts/scenario_mid_upgrade_fail.sh"],
            FLOW_EVENTS="1",
            STUB_ARGOCD_FAIL="1",
            TARGET_VERSION=TO,
            SCENARIO3_TIMEOUT="4",
            SCENARIO3_STALL_TIMEOUT="1",
        )
        elapsed = time.monotonic() - t0
        out = Outcome(box, done)
        self.assertNotEqual(out.rc, 0)
        self.assertLess(elapsed, 15.0, "hard scenario deadline did not stop hung recovery")
        self.assertIn("exceeded hard overall deadline", out.stderr)
        self.assertIn("argocd app terminate-op eck-gitops", out.commands)
        self.assertEqual(out.commands[-1], "traffic.sh peak")
        values_after = (box.root / "charts" / "eck-stack" / "values.yaml").read_text(encoding="utf-8")
        self.assertNotIn("cpu: 10m", values_after)
        self.check_events(out)
        self.assertEqual(out.run["status"], "failed")

    def test_restore_rollback(self) -> None:
        out = self.both([BASH, "scripts/scenario_restore_rollback.sh"])
        self.assertEqual(out.rc, 0, out.stderr)
        self.assertEqual((out.run["scenario"], out.run["status"]), ("restore-rollback", "rolled-back"))
        self.assertEqual(
            out.steps(), {"evidence-start": "ok", "restore-rollback": "ok", "remove-restore": "ok", "evidence": "ok"}
        )

    def test_restore_rollback_failure(self) -> None:
        out = self.both([BASH, "scripts/scenario_restore_rollback.sh"], STUB_FAIL="restore_rollback.sh")
        self.assertEqual(out.rc, 1)
        self.assertEqual(out.run["status"], "failed")
        steps = out.steps()
        self.assertEqual((steps["restore-rollback"], steps["remove-restore"]), ("failed", "skipped"))

    def test_kibana_fail(self) -> None:
        out = self.both([BASH, "scripts/scenario_kibana_fail.sh"], STUB_ARGOCD_FAIL="1")
        self.assertEqual(out.rc, 0, out.stderr)
        self.assertEqual((out.run["scenario"], out.run["status"]), ("kibana-fail", "rolled-back"))
        self.assertEqual(
            [(s["id"], s["status"]) for s in out.run["steps"]],
            [
                ("evidence-start", "ok"),
                ("kb-scratch-branch", "ok"),
                ("kb-git-push", "ok"),
                ("kb-argocd-sync", "failed"),
                ("assert-elasticsearch", "ok"),
                ("git-revert", "ok"),
                ("rollback-sync", "ok"),
                ("verify-kibana", "ok"),
                ("evidence", "ok"),
            ],
        )

    def test_kibana_fail_upgrades_first_when_asked_for_a_newer_version(self) -> None:
        out = self.both(
            [BASH, "scripts/scenario_kibana_fail.sh"],
            prepare=lambda box: box.upgrade_on_sync(),
            STUB_ARGOCD_FAIL="1",
            TARGET_VERSION=TO,
        )
        self.assertEqual(out.rc, 0, out.stderr)
        self.assertEqual(out.run["status"], "rolled-back")
        ids = [s["id"] for s in out.run["steps"]]
        self.assertLess(ids.index("argocd-sync"), ids.index("kb-argocd-sync"))
        steps = out.steps()
        self.assertEqual((steps["argocd-sync"], steps["verify"], steps["kb-argocd-sync"]), ("ok", "ok", "failed"))
        self.assertEqual(len([e for e in out.events if e["type"] == "run.start"]), 1)


# ── make rollback-config, make teardown ─────────────────────────────────────


class RollbackAndTeardownTests(ScriptCase):
    def test_rollback_config(self) -> None:
        out = self.both([BASH, "scripts/rollback_config.sh"])
        self.assertEqual(out.rc, 0, out.stderr)
        self.assertEqual((out.run["kind"], out.run["status"]), ("rollback", "ok"))
        self.assertEqual(out.steps(), {"git-revert": "ok", "rollback-sync": "ok"})

    def test_rollback_config_failure(self) -> None:
        out = self.both([BASH, "scripts/rollback_config.sh"], STUB_FAIL="upgrade_sync.sh")
        self.assertEqual(out.rc, 1)
        self.assertEqual((out.run["status"], out.steps()["rollback-sync"]), ("failed", "failed"))

    def test_rollback_config_refuses_main_without_events(self) -> None:
        out = self.both([BASH, "scripts/rollback_config.sh"], STUB_BRANCH="main")
        self.assertEqual(out.rc, 1)
        self.assertEqual(out.events, [])

    def teardown_events(self, box: Sandbox) -> list[dict[str, Any]]:
        """teardown.sh removes generated/ and the event log with it, so the
        test keeps a copy through FLOW_EVENTS_FILE."""
        kept = box.root.parent / "kept-events.jsonl"
        return [json.loads(line) for line in kept.read_text(encoding="utf-8").splitlines()] if kept.exists() else []

    def test_teardown_leaves_no_generated_directory(self) -> None:
        for flag in ("1", "0"):
            box = self.sandbox()
            (box.root / "generated").mkdir()
            (box.root / "generated" / "runtime.env").write_text("HOST_IP=127.0.0.1\n", encoding="utf-8")
            done = box.run([BASH, "scripts/teardown.sh", "--force"], FLOW_EVENTS=flag)
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertFalse((box.root / "generated").exists(), f"FLOW_EVENTS={flag}: generated/ must be gone")
            self.assertIn("k3d cluster delete eck-gitops", box.commands())

    def test_teardown(self) -> None:
        outcomes = []
        for flag in ("1", "0"):
            box = self.sandbox()
            kept = box.root.parent / "kept-events.jsonl"
            done = box.run([BASH, "scripts/teardown.sh", "--force"], FLOW_EVENTS=flag, FLOW_EVENTS_FILE=str(kept))
            outcomes.append((box, done, Outcome(box, done)))
        (box, done, on), (_box0, _done0, off) = outcomes
        self.assertEqual((on.rc, on.stdout, on.stderr, on.commands), (off.rc, off.stdout, off.stderr, off.commands))
        on.events = self.teardown_events(box)
        reducer = RunReducer()
        for ev in on.events:
            reducer.apply(ev)
        on.runs = reducer.runs()
        self.assertEqual((on.run["kind"], on.run["status"]), ("teardown", "ok"))
        self.assertEqual(on.steps(), {"clean-scratch": "ok", "delete-cluster": "ok", "clean-generated": "ok"})
        self.assertEqual(on.events[-1]["type"], "run.end")
        for ev in on.events:
            self.assertEqual([str(e) for e in flow_contract.validate_flow_event(ev).errors], [])
        self.dump("test_teardown", [BASH, "scripts/teardown.sh", "--force"], {}, on)

    def test_teardown_keeping_scratch_with_no_cluster(self) -> None:
        box = self.sandbox()
        kept = box.root.parent / "kept-events.jsonl"
        done = box.run(
            [BASH, "scripts/teardown.sh", "--force"], FLOW_EVENTS="1", FLOW_EVENTS_FILE=str(kept), KEEP_SCRATCH="1", STUB_K3D_EXISTS="0"
        )
        self.assertEqual(done.returncode, 0, done.stderr)
        reducer = RunReducer()
        for ev in self.teardown_events(box):
            reducer.apply(ev)
        (run,) = reducer.runs()
        self.assertEqual(run["status"], "ok")
        self.assertEqual({s["id"]: s["status"] for s in run["steps"]}, {"clean-scratch": "skipped", "delete-cluster": "skipped", "clean-generated": "ok"})
        self.assertNotIn("k3d cluster delete eck-gitops", box.commands())


# ── make up ─────────────────────────────────────────────────────────────────


class BootstrapTests(ScriptCase):
    PLAN = [
        "preflight",
        "validate-images",
        "cluster",
        "ingress",
        "eck-operator",
        "argocd",
        "argocd-cli",
        "gitea",
        "gitea-repo",
        "minio",
        "argocd-app",
        "seed-data",
        "app-build",
        "app-deploy",
        "traffic",
        "snapshot-repo",
        "app-stop",
        "baseline",
        "snapshot",
        "restore",
        "es02-snapshot-repo",
        "es02-snapshot",
        "app-start",
        "access",
    ]

    def test_make_up_is_one_run(self) -> None:
        out = self.both(["make", "up"])
        self.assertEqual(out.rc, 0, out.stderr)
        self.assertEqual(len([e for e in out.events if e["type"] == "run.start"]), 1)
        self.assertEqual(len([e for e in out.events if e["type"] == "run.end"]), 1)
        run = out.run
        self.assertEqual((run["kind"], run["status"], run["title"]), ("bootstrap", "ok", "Bootstrap the GitOps stack"))
        self.assertEqual([s["id"] for s in run["steps"]], self.PLAN)
        self.assertEqual(set(out.steps().values()), {"ok"})
        self.assertEqual(out.events[0]["command"], "make up")
        self.assertEqual(out.events[-1]["type"], "run.end")
        # The traffic calls inside gate0 are part of gate0's steps, not stages.
        self.assertEqual(len([e for e in out.events if e["type"] == "step.start" and e["step"] == "traffic"]), 1)

    def test_make_up_failing_early_closes_the_run(self) -> None:
        out = self.both(["make", "up"], STUB_FAIL="install_eck.sh")
        self.assertNotEqual(out.rc, 0)
        self.assertEqual(out.run["status"], "failed")
        steps = out.steps()
        self.assertEqual((steps["ingress"], steps["eck-operator"], steps["argocd"], steps["access"]), ("ok", "failed", "skipped", "skipped"))
        self.assertNotIn("install_argocd.sh ", out.commands)

    def test_make_up_failing_in_gate0_closes_the_run(self) -> None:
        out = self.both(["make", "up"], STUB_FAIL="restore_drill.sh")
        self.assertNotEqual(out.rc, 0)
        self.assertEqual(out.run["status"], "failed")
        steps = out.steps()
        self.assertEqual((steps["snapshot"], steps["restore"], steps["app-start"], steps["access"]), ("ok", "failed", "ok", "skipped"))

    def test_app_deploy_keeps_its_own_exit_trap(self) -> None:
        out = self.both(["make", "up"], STUB_FAIL="app_deploy.sh")
        self.assertEqual(out.steps()["app-deploy"], "failed")
        self.assertEqual(list(Path(tempfile.gettempdir()).glob("flow-never-created")), [])

    def test_the_same_targets_on_their_own_emit_nothing(self) -> None:
        for target in ("preflight", "cluster", "app-deploy", "traffic-pause"):
            with self.subTest(target=target):
                out = self.both(["make", target], name=f"test_make_{target}_alone")
                self.assertEqual(out.rc, 0, out.stderr)
                self.assertEqual(out.events, [])

    def test_a_standalone_gate0_after_make_up_is_its_own_run(self) -> None:
        box = self.sandbox()
        self.assertEqual(box.run(["make", "up"], FLOW_EVENTS="1").returncode, 0)
        self.assertEqual(box.run(["make", "gate0"], FLOW_EVENTS="1", RUN_ID="20261220-190000").returncode, 0)
        outcome = Outcome(box, subprocess.CompletedProcess([], 0, "", ""))
        self.assertEqual([(r["kind"], r["status"]) for r in outcome.runs], [("bootstrap", "ok"), ("snapshot", "ok")])


# ── Ctrl-C and SIGTERM ──────────────────────────────────────────────────────


class Interrupted(Outcome):
    """A run that was stopped by a signal. `survivors` is what was still alive
    in its process group a moment after the script itself had gone."""

    elapsed = 0.0
    survivors: list[str] = []


WATCHER_SLEEP = "sleep 1"  # FLOW_WATCH_INTERVAL in the sandbox


def group_commands(pgid: int) -> list[str]:
    done = subprocess.run(["pgrep", "-g", str(pgid), "-lf"], capture_output=True, text=True)
    return [line.split(" ", 1)[1] if " " in line else line for line in done.stdout.splitlines() if line.strip()]


class SignalCase(ScriptCase):
    def interrupt(
        self,
        argv: list[str],
        sig: int,
        *,
        flag: str,
        to_group: bool = True,
        block: str | None = None,
        first: str = "",
        wait_for_output: str | None = None,
        prepare: Any = None,
        **env: str,
    ) -> Interrupted:
        """Start the script, wait until it is at a known point (a stub that
        waits, or a prompt), send the signal, and collect what happened."""
        box = self.sandbox()
        if prepare:
            prepare(box)
        marker = box.block(block, first) if block else None
        out_path, err_path = box.root.parent / "stdout.txt", box.root.parent / "stderr.txt"
        with out_path.open("w") as out, err_path.open("w") as err:
            proc = subprocess.Popen(
                argv,
                cwd=box.root,
                env=box.env(FLOW_EVENTS=flag, **env),
                stdin=subprocess.PIPE if wait_for_output else subprocess.DEVNULL,
                stdout=out,
                stderr=err,
                start_new_session=True,
            )
            try:
                deadline = time.monotonic() + 60
                while True:
                    if marker is not None and marker.exists():
                        break
                    if wait_for_output and wait_for_output in out_path.read_text(encoding="utf-8", errors="replace"):
                        break
                    if proc.poll() is not None:
                        self.fail(f"the script ended (exit {proc.returncode}) before it could be interrupted:\n{err_path.read_text()}")
                    if time.monotonic() > deadline:
                        self.fail("the script never got to the point where it was to be interrupted")
                    time.sleep(0.05)
                time.sleep(0.2)
                started = time.monotonic()
                if to_group:
                    os.killpg(proc.pid, sig)
                else:
                    os.kill(proc.pid, sig)
                rc = proc.wait(timeout=30)
                elapsed = time.monotonic() - started
                # The roll watcher is killed while it sleeps between polls, and
                # that `sleep` runs out by itself; give what is dying a moment.
                deadline = time.monotonic() + 8
                survivors = group_commands(proc.pid)
                while time.monotonic() < deadline and (survivors if to_group else WATCHER_SLEEP in survivors):
                    time.sleep(0.2)
                    survivors = group_commands(proc.pid)
                survivors = [line.replace(str(box.root.resolve()), "<repo>").replace(str(box.root), "<repo>") for line in survivors]
            finally:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
                if proc.stdin:
                    proc.stdin.close()
                proc.wait(timeout=10)
        done = subprocess.CompletedProcess(argv, rc, out_path.read_text(encoding="utf-8"), err_path.read_text(encoding="utf-8"))
        outcome = Interrupted(box, done)
        outcome.elapsed = elapsed
        outcome.survivors = survivors
        return outcome

    def both_interrupted(self, argv: list[str], sig: int, *, name: str | None = None, **kwargs: Any) -> Interrupted:
        """The same interruption with events on and off: the script must die
        the same death either way. Returns the run with events."""
        on = self.interrupt(argv, sig, flag="1", **kwargs)
        off = self.interrupt(argv, sig, flag="0", **kwargs)
        self.assertEqual(off.events, [], "FLOW_EVENTS=0 still wrote events")
        self.assertEqual(on.rc, off.rc, f"the exit status changed\n{on.stderr}\n--- vs ---\n{off.stderr}")
        self.assertEqual(on.stdout, off.stdout)
        self.assertEqual(on.stderr, off.stderr)
        self.assertEqual(on.commands, off.commands, "the script ran different commands (its own EXIT trap included)")
        self.assertEqual(on.files, off.files)
        self.assertEqual(on.survivors, off.survivors)
        for line in on.sandbox.watcher_commands():
            self.assertRegex(line, r"^kubectl --context \S+ --request-timeout=5s -n \S+ get ")
        self.check_events(on)
        shown = {k: v for k, v in kwargs.items() if isinstance(v, str)}
        shown["signal"] = signal.Signals(sig).name + (" to the process group" if kwargs.get("to_group", True) else " to the script only")
        self.dump(name or self.id().split(".")[-1], argv, shown, on)
        return on

    def assert_interrupted(self, out: Interrupted, sig: int) -> None:
        self.assertEqual(out.rc, -sig, f"the script must still die of the signal\n{out.stderr}")
        self.assertEqual(out.run["status"], "failed", "an interrupted run was reported as a success")
        end = out.events[-1]
        self.assertEqual((end["type"], end["status"]), ("run.end", "failed"))
        self.assertIn("interrupted", end.get("detail", ""))
        self.assertIn("interrupted", out.run["notes"][-1]["detail"])


class SignalTests(SignalCase):
    UPGRADE = [BASH, "scripts/upgrade.sh", "upgrade"]

    def test_signal_during_the_sync(self) -> None:
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            with self.subTest(signal=signal.Signals(sig).name):
                out = self.both_interrupted(
                    self.UPGRADE, sig, block="upgrade_sync.sh", name=f"test_{signal.Signals(sig).name.lower()}_during_the_sync", TARGET_VERSION=TO
                )
                self.assert_interrupted(out, sig)
                steps = out.steps()
                self.assertEqual(steps["traffic"], "ok")
                self.assertEqual(steps["argocd-sync"], "failed", "the step that was in progress must not end as ok")
                self.assertIn("interrupted", out.step("argocd-sync")["detail"])
                self.assertEqual(
                    (steps["roll-elasticsearch"], steps["roll-kibana"], steps["verify"], steps["app-start"]),
                    ("skipped", "skipped", "skipped", "skipped"),
                )
                self.assertEqual(out.survivors, [], "the watcher or a child was left running")
                self.assertNotIn("upgrade_verify.sh ", out.commands)

    def test_signal_after_the_watcher_saw_the_roll_finish(self) -> None:
        # The poller has already ended roll-elasticsearch as ok; the sync itself
        # is still running when the signal arrives.
        wait_for_watcher = (
            'cp "${STUB_DIR}/after"/* "${STUB_DIR}/"\n'
            "for _ in $(seq 1 40); do\n"
            '  [[ "${FLOW_EVENTS:-1}" == "1" ]] || break\n'
            '  grep -q "roll-kibana done" "${STUB_REPO}"/generated/flow/roll-watch.* 2>/dev/null && break\n'
            "  sleep 0.5\n"
            "done"
        )
        for sig in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(signal=signal.Signals(sig).name):
                out = self.both_interrupted(
                    self.UPGRADE,
                    sig,
                    block="upgrade_sync.sh",
                    first=wait_for_watcher,
                    prepare=lambda box: box.upgrade_on_sync(),
                    name=f"test_{signal.Signals(sig).name.lower()}_after_the_roll_finished",
                    TARGET_VERSION=TO,
                )
                self.assert_interrupted(out, sig)
                steps = out.steps()
                self.assertEqual((steps["roll-elasticsearch"], steps["roll-kibana"]), ("ok", "ok"))
                self.assertEqual(steps["argocd-sync"], "failed")
                self.assertEqual((steps["verify"], steps["app-start"]), ("skipped", "skipped"))
                self.assertEqual(out.survivors, [])

    def test_sigterm_to_the_script_alone_stops_it_at_once(self) -> None:
        # No signal trap is installed, so bash does what it always did: it dies
        # at once and leaves the command it was waiting for behind.
        out = self.both_interrupted(self.UPGRADE, signal.SIGTERM, to_group=False, block="upgrade_sync.sh", TARGET_VERSION=TO)
        self.assert_interrupted(out, signal.SIGTERM)
        self.assertLess(out.elapsed, 5.0, "the script waited for its child before it stopped")
        self.assertEqual(out.steps()["argocd-sync"], "failed")
        self.assertEqual(out.survivors, [f"bash <repo>/scripts/upgrade_sync.sh {RUN_ID}", "sleep 60"], "only the sync may be left; the roll watcher must be gone")

    def test_ctrl_c_at_a_gate(self) -> None:
        out = self.both_interrupted(
            [BASH, "scripts/upgrade.sh", "upgrade-gated"], signal.SIGINT, wait_for_output="GATE:", TARGET_VERSION=TO
        )
        self.assert_interrupted(out, signal.SIGINT)
        steps = out.steps()
        self.assertEqual(steps["validate-images"], "ok")
        self.assertEqual({steps[s] for s in steps if s != "validate-images"}, {"skipped"})
        self.assertNotIn("upgrade_preflight.sh ", out.commands)

    def test_a_declined_gate_is_not_an_interruption(self) -> None:
        out = self.both([BASH, "scripts/upgrade.sh", "upgrade-gated"], stdin="n\n", TARGET_VERSION=TO)
        self.assertEqual(out.rc, 1)
        self.assertEqual(out.run["status"], "failed")
        self.assertNotIn("interrupted", json.dumps(out.events))

    def test_gate0_interrupted_still_runs_its_own_exit_trap(self) -> None:
        for sig in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(signal=signal.Signals(sig).name):
                out = self.both_interrupted(
                    [BASH, "scripts/gate0.sh"], sig, block="snapshot_take.sh", name=f"test_gate0_{signal.Signals(sig).name.lower()}"
                )
                self.assert_interrupted(out, sig)
                self.assertEqual(out.steps()["snapshot"], "failed")
                self.assertIn("interrupted", out.step("snapshot")["detail"])
                # gate0.sh's own trap puts the traffic back.
                self.assertEqual(out.commands[-1], "traffic.sh peak")
                self.assertNotIn("restore_drill.sh ", out.commands)

    def test_make_up_interrupted(self) -> None:
        for sig in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(signal=signal.Signals(sig).name):
                on = self.interrupt(["make", "up"], sig, flag="1", block="install_eck.sh")
                off = self.interrupt(["make", "up"], sig, flag="0", block="install_eck.sh")
                self.assertNotEqual(on.rc, 0)
                self.assertEqual(on.rc, off.rc)
                self.assertEqual(on.commands, off.commands)
                self.check_events(on)
                self.dump(f"test_make_up_{signal.Signals(sig).name.lower()}", ["make", "up"], {"signal": signal.Signals(sig).name}, on)
                self.assertEqual(on.run["status"], "failed")
                steps = on.steps()
                self.assertEqual((steps["ingress"], steps["eck-operator"], steps["argocd"], steps["access"]), ("ok", "failed", "skipped", "skipped"))
                self.assertIn("interrupted", on.step("eck-operator")["detail"])
                self.assertIn("interrupted", on.events[-1].get("detail", ""))
                self.assertNotIn("install_argocd.sh ", on.commands)


class GuardTests(ScriptCase):
    """flow_run_guard and flow_done on their own, with a script of a few lines."""

    HEAD = """#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib/flow_events.sh"
flow_run_open gitops snapshot "Mini" "plan=$(flow_plan "$(flow_plan_step one "One" make "" "Why.")" "$(flow_plan_step two "Two" make "" "Why.")")"
flow_run_guard
flow_step_start one
"""

    def mini(self, body: str, **env: str) -> Outcome:
        def prepare(box: Sandbox) -> None:
            (box.root / "scripts" / "mini.sh").write_text(self.HEAD + body, encoding="utf-8")

        return self.both([BASH, "scripts/mini.sh"], prepare=prepare, **env)

    def test_reaching_flow_done_is_a_clean_end(self) -> None:
        out = self.mini("flow_step_end one ok\nflow_step_start two\nflow_done\n")
        self.assertEqual((out.rc, out.run["status"], out.steps()), (0, "ok", {"one": "ok", "two": "ok"}))

    def test_exit_zero_is_a_clean_end(self) -> None:
        for body in ("exit 0\n", "leave() { echo bye; exit 0; }\nleave\n", "true\nexit\n", '[[ -n "" ]] || { echo skip; exit 0; }\n'):
            with self.subTest(body=body):
                out = self.mini(body)
                self.assertEqual((out.rc, out.run["status"], out.steps()), (0, "ok", {"one": "ok", "two": "skipped"}))

    def test_a_failure_is_still_a_failure(self) -> None:
        out = self.mini("false\nflow_done\n")
        self.assertEqual((out.rc, out.run["status"], out.steps()["one"]), (1, "failed", "failed"))
        self.assertEqual(out.step("one")["detail"], "exit code 1")
        self.assertNotIn("detail", out.events[-1])

    def test_flow_done_keeps_the_exit_status_of_the_last_command(self) -> None:
        last = '[[ "a" == "b" ]] && echo never\n'
        without = self.mini(last)
        with_done = self.mini(last + "flow_done\n")
        self.assertEqual((without.rc, with_done.rc), (1, 1))
        self.assertEqual((without.stdout, without.stderr), (with_done.stdout, with_done.stderr))

    def test_ending_without_flow_done_or_exit_is_not_a_success(self) -> None:
        # What a signal looks like to the guard under bash 3.2: status 0, and
        # the script neither finished nor called exit.
        out = self.mini("true\n")
        self.assertEqual(out.rc, 0)
        self.assertEqual((out.run["status"], out.steps()["one"]), ("failed", "failed"))
        self.assertIn("interrupted", out.events[-1]["detail"])

    def test_a_run_only_removes_its_own_marker(self) -> None:
        box = self.sandbox()
        (box.root / "scripts" / "marker.sh").write_text(
            """#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib/flow_events.sh"
marker="${STUB_REPO}/generated/flow/current_run"
flow_run_start gitops snapshot "B" run_id=run-b
# Another script starts run A while B is still open: the marker is A's now.
( flow_run_start gitops upgrade "A" run_id=run-a )
flow_run_end ok
echo "after B ended: $(cat "${marker}" 2>/dev/null || echo none)"
( FLOW_RUN_ID=run-a; FLOW_NAME=gitops; flow_run_end ok )
echo "after A ended: $(cat "${marker}" 2>/dev/null || echo none)"
""",
            encoding="utf-8",
        )
        done = box.run([BASH, "scripts/marker.sh"], FLOW_EVENTS="1")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.splitlines(), ["after B ended: run-a gitops", "after A ended: none"])
        self.assertEqual([(e["type"], e["run_id"]) for e in box.events()], [("run.start", "run-b"), ("run.start", "run-a"), ("run.end", "run-b"), ("run.end", "run-a")])


class StaticChecks(unittest.TestCase):
    def test_touched_scripts_are_shellcheck_clean(self) -> None:
        shellcheck = shutil.which("shellcheck")
        if not shellcheck:
            self.skipTest("shellcheck is not installed")
        paths = [str(REPO_ROOT / "scripts" / name) for name in TOUCHED_SCRIPTS] + [str(FLOW_DIR / "flow.sh")]
        done = subprocess.run([shellcheck, "-x", *paths], cwd=REPO_ROOT, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def test_touched_scripts_parse_under_bash_3_2(self) -> None:
        if not Path(BASH).exists():
            self.skipTest("no /bin/bash")
        for name in TOUCHED_SCRIPTS:
            done = subprocess.run([BASH, "-n", str(REPO_ROOT / "scripts" / name)], capture_output=True, text=True)
            self.assertEqual(done.returncode, 0, f"{name}: {done.stderr}")

    def test_every_guarded_script_ends_with_flow_done(self) -> None:
        # Without it the exit guard cannot tell a finished script from one
        # that was stopped by a signal, and reports the run as failed.
        for name in TOUCHED_SCRIPTS:
            if name.startswith("lib/"):
                continue
            lines = [line for line in (REPO_ROOT / "scripts" / name).read_text(encoding="utf-8").splitlines() if line.strip()]
            self.assertEqual(lines[-1], "flow_done", name)

    def test_the_guard_installs_no_signal_traps(self) -> None:
        text = (REPO_ROOT / "scripts" / "lib" / "flow_events.sh").read_text(encoding="utf-8")
        traps = re.findall(r"(?m)^\s*trap\s+(?!-p\b).*$", text)
        self.assertEqual([t.strip() for t in traps], ["trap '_flow_on_exit' EXIT", "trap - EXIT"])

    def test_every_bootstrap_script_reports_its_stage(self) -> None:
        for name, stage in BOOTSTRAP_STAGES.items():
            text = (REPO_ROOT / "scripts" / name).read_text(encoding="utf-8")
            self.assertRegex(text, rf"(?m)^flow_stage {re.escape(stage)}( last)?$", name)
        makefile = (REPO_ROOT / "Makefile").read_text(encoding="utf-8")
        up = re.search(r"(?m)^up: (.*?) ##", makefile)
        self.assertIsNotNone(up, "the `up` target moved; check the bootstrap plan still matches")
        self.assertEqual(
            up.group(1).split(),
            "preflight validate cluster ingress eck argocd tools-argocd gitea gitea-repo minio bootstrap-argocd bootstrap-data app-deploy traffic-pause gate0".split(),
            "`make up` changed; update flow_gitops_plan_bootstrap and the stages",
        )


if __name__ == "__main__":
    unittest.main()
