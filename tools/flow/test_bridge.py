#!/usr/bin/env python3
"""Offline tests for the flow bridge: fake kubectl, k3d and helm on PATH, a
local stand-in for ingress, no cluster and no network.

    python3 -m unittest discover -s tools/flow -p 'test_*.py'
"""

from __future__ import annotations

import http.client
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

FLOW_DIR = Path(__file__).resolve().parent
REPO_ROOT = FLOW_DIR.parents[1]
if str(FLOW_DIR) not in sys.path:
    sys.path.insert(0, str(FLOW_DIR))

import bridge as bridge_mod  # noqa: E402
import flow_contract  # noqa: E402
from bridge import Bridge, create_server, is_local_host_header, is_local_origin  # noqa: E402
from fake_cluster import (  # noqa: E402
    ES_PASSWORD,
    FakeCluster,
    FakeIngress,
    fake_env,
    install_decoy_helm,
    install_fake_tools,
    write_k3d_list,
)
from ece_collect import classify_hop  # noqa: E402
from fake_ece import (  # noqa: E402
    SENTINEL_API_KEY,
    SENTINEL_ECE_PASSWORD,
    SENTINEL_ELASTIC_PASSWORD,
    FakeEce,
    FakeEceServer,
    write_ece_traffic,
)
from flow_collect import Config, Redactor, build_argocd, build_pod, image_version, iso_utc  # noqa: E402
from flow_record import Recorder, ReplayStore, significant  # noqa: E402
import flow_runs  # noqa: E402
from flow_runs import EventTail, RunReducer  # noqa: E402

# Settings from the developer's shell must not leak into the tests.
SCRUBBED_ENV = (
    "HELM",
    "KUBECTL",
    "K3D",
    "CLUSTER_NAME",
    "HOST_IP",
    "HOST_IP_DASHED",
    "STACK_NAMESPACE",
    "FLOW_DIR",
    "FLOW_EVENTS_FILE",
    "FLOW_REPLAYS_DIR",
    "FLOW_UI_DIST",
    "FLOW_INGRESS_URL",
    "FLOW_GITOPS_CLUSTER",
    "FLOW_HELM_CLUSTER",
    "FLOW_KUBECTL_CLUSTER",
    "FLOW_KUBECTL_STATE_DIR",
    "FLOW_PATH",
    "FLOW_ECE_DEPLOYMENT",
    "FLOW_ECE_STATE_DIR",
    "FLOW_ECE_FAKE",
    "ECE_URL",
    "ECE_USER",
    "ECE_PASSWORD",
    "ECE_REGION",
    "ECE_DEPLOYMENT_SUFFIX",
    "ECE_DEPLOYMENT_NAME",
    "FLOW_PORT",
    "FLOW_RUN_ID",
    "FLOW_NAME",
    "FAKE_HELM_VERSION",
)


def event(kind: str, run_id: str = "r1", flow: str = "gitops", ts: str = "2026-12-20T18:00:00Z", **fields: Any) -> dict[str, Any]:
    return {"v": 1, "ts": ts, "flow": flow, "run_id": run_id, "type": kind, **fields}


PLAN = [
    {"id": "snapshot", "title": "Take pre-upgrade snapshot", "actor": "elasticsearch", "target": "es01", "explain": "Why."},
    {"id": "sync", "title": "Sync Argo CD", "actor": "argocd"},
    {"id": "verify", "title": "Verify", "actor": "make"},
]


def run_start(run_id: str = "r1", flow: str = "gitops", plan: list[dict[str, Any]] | None = None, **data: Any) -> dict[str, Any]:
    payload = {"kind": "upgrade", "from": "8.19.5", "to": "8.19.26", "plan": PLAN if plan is None else plan, **data}
    return event("run.start", run_id, flow, title="Upgrade es01", status="running", data=payload)


def errors_of(report: flow_contract.Report) -> list[str]:
    return [str(e) for e in report.errors]


class FlowTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="flow-test-")).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.root = self.tmp / "repo"
        self.root.mkdir()
        self.fake_dir = self.tmp / "fake"
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.log = self.tmp / "tools.log"
        install_fake_tools(self.bin)
        write_k3d_list(self.fake_dir, [])
        self.ingress = FakeIngress()
        self.addCleanup(self.ingress.close)

        patcher = mock.patch.dict(os.environ, fake_env(self.fake_dir, self.bin, self.log))
        patcher.start()
        self.addCleanup(patcher.stop)
        for key in SCRUBBED_ENV:
            os.environ.pop(key, None)
        self._servers: list[Any] = []

    # ── helpers ────────────────────────────────────────────────────────────

    def config(self, **extra: str) -> Config:
        return Config.from_env(self.root, {**os.environ, "FLOW_INGRESS_URL": self.ingress.url, **extra})

    def use(self, cluster: FakeCluster) -> FakeCluster:
        cluster.write(self.fake_dir)
        self.ingress.routes = cluster.routes()
        return cluster

    def git_repo(self, branches: tuple[str, ...] = ("scratch/20261220-180000",)) -> None:
        def git(*args: str) -> None:
            subprocess.run(
                ["git", "-C", str(self.root), "-c", "user.name=flow", "-c", "user.email=flow@example.invalid", *args],
                check=True,
                capture_output=True,
            )

        git("init", "-q", "-b", "main")
        git("commit", "-q", "--allow-empty", "-m", "init")
        for branch in branches:
            git("branch", branch)

    def tool_calls(self) -> list[list[str]]:
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines() if line.strip()]

    def serve(self, **kwargs: Any) -> Any:
        server = create_server(self.root, port=0, config=self.config(), enable_ipv6=False, **kwargs)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()

        def stop() -> None:
            server.bridge.stop()
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)

        self.addCleanup(stop)
        self.port = server.server_address[1]
        return server

    def request(
        self, path: str, method: str = "GET", body: Any = None, headers: dict[str, str] | None = None
    ) -> tuple[int, dict[str, str], bytes]:
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        try:
            raw = None
            send = {"Host": f"127.0.0.1:{self.port}", **(headers or {})}
            if body is not None:
                raw = json.dumps(body).encode("utf-8")
                send.setdefault("Content-Type", "application/json")
            conn.request(method, path, body=raw, headers=send)
            res = conn.getresponse()
            return res.status, {k.lower(): v for k, v in res.getheaders()}, res.read()
        finally:
            conn.close()

    def get_json(self, path: str, **kwargs: Any) -> Any:
        status, _headers, raw = self.request(path, **kwargs)
        self.assertEqual(status, 200, raw[:300])
        return json.loads(raw)

    def append_events(self, *events: dict[str, Any], path: Path | None = None) -> Path:
        path = path or self.root / "generated" / "flow" / "events.jsonl"
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a", encoding="utf-8") as fh:
            for ev in events:
                fh.write(json.dumps(ev) + "\n")
        return path

    def assert_valid_state(self, state: dict[str, Any]) -> None:
        report = flow_contract.validate_flow_state(state)
        self.assertEqual(errors_of(report), [])
        self.assertEqual([str(w) for w in report.warnings], [], "fields outside the contract")

    def wait_for(self, predicate: Any, timeout: float = 8.0, what: str = "condition") -> Any:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            value = predicate()
            if value:
                return value
            time.sleep(0.05)
        self.fail(f"timed out waiting for {what}")


# ── Contract validator ──────────────────────────────────────────────────────


class ValidatorTests(FlowTestCase):
    def state(self, flow: str = "helm") -> dict[str, Any]:
        self.use(FakeCluster(flow))
        if flow == "gitops":
            self.git_repo()
        return Bridge(self.config()).refresh()

    def test_idle_state_is_valid(self) -> None:
        self.assert_valid_state(Bridge(self.config()).refresh())

    def test_missing_and_mistyped_fields_are_errors(self) -> None:
        state = self.state()
        del state["elasticsearch"][0]["phase"]
        state["cluster"]["nodes"][0]["ready"] = "yes"
        state["generatedAt"] = "20 December"
        found = "\n".join(errors_of(flow_contract.validate_flow_state(state)))
        self.assertIn("elasticsearch[0]", found)
        self.assertIn("phase", found)
        self.assertIn("cluster.nodes[0].ready", found)
        self.assertIn("generatedAt", found)

    def test_unknown_fields_warn_and_fail_only_when_strict(self) -> None:
        state = self.state()
        state["elasticsearch"][0]["madeUp"] = 1
        report = flow_contract.validate_flow_state(state)
        self.assertEqual(errors_of(report), [])
        self.assertTrue(any("madeUp" in str(w) for w in report.warnings))

    def test_mode_and_flow_must_agree(self) -> None:
        state = self.state()
        state["mode"] = "idle"
        self.assertTrue(errors_of(flow_contract.validate_flow_state(state)))
        state = self.state()
        state["flow"] = None
        self.assertTrue(errors_of(flow_contract.validate_flow_state(state)))

    def test_event_shapes(self) -> None:
        self.assertEqual(errors_of(flow_contract.validate_flow_event(run_start())), [])
        self.assertEqual(errors_of(flow_contract.validate_flow_event(event("step.start", step="snapshot", status="running"))), [])
        self.assertTrue(errors_of(flow_contract.validate_flow_event(event("step.begin", step="snapshot"))))
        self.assertTrue(errors_of(flow_contract.validate_flow_event({"type": "note"})))
        no_plan = run_start()
        del no_plan["data"]["plan"]
        self.assertTrue(errors_of(flow_contract.validate_flow_event(no_plan)))

    def test_a_third_flow_name_is_data_not_an_error(self) -> None:
        report = flow_contract.validate_flow_event(run_start(flow="kubectl"))
        self.assertEqual(errors_of(report), [])

    def test_replay_checks(self) -> None:
        state = self.state()
        replay = {
            "v": 1,
            "meta": {
                "id": "demo",
                "title": "Demo",
                "flow": "helm",
                "kind": "upgrade",
                "source": "recorded",
                "recordedAt": "2026-12-20T18:00:00Z",
                "durationMs": 2000,
                "outcome": "ok",
            },
            "frames": [{"t": 0, "state": state}, {"t": 1500, "state": state}],
            "events": [{**run_start(flow="helm"), "t": 10}],
        }
        self.assertEqual(errors_of(flow_contract.validate_replay(replay)), [])

        backwards = json.loads(json.dumps(replay))
        backwards["frames"][1]["t"] = -5
        self.assertTrue(errors_of(flow_contract.validate_replay(backwards)))

        short = json.loads(json.dumps(replay))
        short["meta"]["durationMs"] = 100
        self.assertTrue(errors_of(flow_contract.validate_replay(short)))

        empty = json.loads(json.dumps(replay))
        empty["frames"] = []
        self.assertTrue(errors_of(flow_contract.validate_replay(empty)))

    def test_validate_cli(self) -> None:
        good = self.tmp / "state.json"
        good.write_text(json.dumps(self.state()), encoding="utf-8")
        bad = self.tmp / "bad.json"
        broken = self.state()
        del broken["detected"]
        bad.write_text(json.dumps(broken), encoding="utf-8")
        events = self.append_events(run_start(), event("step.start", step="snapshot", status="running"))

        def cli(*args: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                [sys.executable, str(FLOW_DIR / "bridge.py"), "--validate", *args], capture_output=True, text=True
            )

        ok = cli(str(good))
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
        self.assertIn("valid FlowState", ok.stdout)
        failed = cli(str(bad))
        self.assertEqual(failed.returncode, 1)
        self.assertIn("detected", failed.stdout + failed.stderr)
        lines = cli(str(events))
        self.assertEqual(lines.returncode, 0, lines.stdout + lines.stderr)
        self.assertEqual(cli(str(self.tmp / "nope.json")).returncode, 1)

    def test_live_fixture_from_a_real_cluster_is_valid(self) -> None:
        fixture = FLOW_DIR / "fixtures" / "live-helm-state.json"
        if not fixture.exists():
            self.skipTest("no live fixture captured")
        state = json.loads(fixture.read_text(encoding="utf-8"))
        self.assert_valid_state(state)
        self.assertEqual(state["flow"], "helm")
        self.assertEqual([s["name"] for s in state["elasticsearch"][0]["nodeSets"]], ["master", "data"])

    def test_synthetic_ece_fixture_is_valid_and_credential_free(self) -> None:
        fixture = FLOW_DIR / "fixtures" / "synthetic-ece-state.json"
        self.assertTrue(fixture.exists())
        text = fixture.read_text(encoding="utf-8")
        state = json.loads(text)
        self.assert_valid_state(state)
        self.assertEqual((state["mode"], state["flow"]), ("live", "ece"))
        self.assertIsNone(state["cluster"])
        self.assertTrue(state["ece"]["deploymentName"].startswith("eck-flow-"))
        self.assertEqual(state["ece"]["source"], "synthetic (fake ECE)")
        self.assertFalse(any("snapshot" in s["id"] for s in state["ece"]["steps"]))
        self.assertIsNone(re.search(r"(?i)password|bearer |authorization|api[_-]?key", text))

    def test_committed_replays_are_valid_and_carry_no_credentials(self) -> None:
        paths = sorted((FLOW_DIR / "replays").glob("*.json"))
        self.assertTrue(paths, "expected synthetic replays in tools/flow/replays")
        for path in paths:
            with self.subTest(replay=path.name):
                kind, report = flow_contract.validate_file(path)
                self.assertEqual(kind, "replay")
                self.assertEqual(report.errors, [])
                self.assertEqual(report.warnings, [])
                text = path.read_text(encoding="utf-8")
                meta = json.loads(text)["meta"]
                if path.name.startswith("synthetic-"):
                    self.assertEqual(meta["source"], "synthetic")
                    self.assertIn("synthetic (fake ECE)", meta.get("origin", ""))
                    self.assertIn("synthetic (fake ECE)", meta.get("title", ""))
                else:
                    self.assertEqual(meta["source"], "recorded")
                # Fixed plan/step identifiers that contain the word "password" carry no value.
                scan = text.replace("A reinstalled stack has a new elastic password and a new CA.", "")
                # The real ECE plan step id appears in ids, labels and log lines of recorded replays.
                scan = re.sub(r"(?i)ensure[-_ ]keystore[-_ ]password", "", scan)
                self.assertIsNone(re.search(r"(?i)password|bearer |authorization|api[_-]?key", scan))


# ── Detection ───────────────────────────────────────────────────────────────


class DetectionTests(FlowTestCase):
    def test_idle_when_no_cluster_exists(self) -> None:
        state = Bridge(self.config()).refresh()
        self.assertEqual(state["mode"], "idle")
        self.assertIsNone(state["flow"])
        self.assertIsNone(state["cluster"])
        self.assertEqual(state["detected"]["gitops"], False)
        self.assertEqual(state["detected"]["helm"], False)
        self.assertEqual(state["elasticsearch"], [])
        self.assertEqual(state["errors"], [])

    def test_gitops_cluster(self) -> None:
        self.use(FakeCluster("gitops"))
        self.git_repo()
        state = Bridge(self.config()).refresh()
        self.assertEqual((state["mode"], state["flow"]), ("live", "gitops"))
        self.assertEqual(state["cluster"]["name"], "eck-gitops")
        self.assertEqual(state["cluster"]["context"], "k3d-eck-gitops")
        self.assertTrue(state["detected"]["gitops"])
        self.assertFalse(state["detected"]["helm"])

    def test_helm_cluster(self) -> None:
        self.use(FakeCluster("helm"))
        state = Bridge(self.config()).refresh()
        self.assertEqual((state["mode"], state["flow"]), ("live", "helm"))
        self.assertEqual(state["cluster"]["name"], "eck-helm")
        self.assertTrue(state["detected"]["helm"])
        self.assertFalse(state["detected"]["gitops"])

    def test_cluster_that_exists_but_does_not_answer_is_idle(self) -> None:
        self.use(FakeCluster("helm"))
        (self.fake_dir / "k3d-eck-helm" / "down").write_text("", encoding="utf-8")
        state = Bridge(self.config()).refresh()
        self.assertEqual(state["mode"], "idle")
        self.assertFalse(state["detected"]["helm"])
        self.assertTrue(any("not answering" in e for e in state["errors"]), state["errors"])
        self.assert_valid_state(state)

    def test_switches_flow_when_one_cluster_replaces_the_other(self) -> None:
        self.use(FakeCluster("helm"))
        bridge = Bridge(self.config())
        self.assertEqual(bridge.refresh()["flow"], "helm")

        shutil.rmtree(self.fake_dir / "k3d-eck-helm")
        self.use(FakeCluster("gitops"))
        self.git_repo()
        state = bridge.refresh()
        self.assertEqual(state["flow"], "gitops")
        # Nothing of the Helm-path cluster is left in the state.
        self.assertEqual([r["name"] for r in state["helm"]["releases"]], ["gitea"])
        self.assertEqual([e["name"] for e in state["elasticsearch"]], ["es01", "es02"])
        self.assertIsNotNone(state["argocd"])
        self.assert_valid_state(state)

    def test_goes_idle_when_the_cluster_is_deleted(self) -> None:
        self.use(FakeCluster("helm"))
        bridge = Bridge(self.config())
        self.assertEqual(bridge.refresh()["mode"], "live")
        shutil.rmtree(self.fake_dir / "k3d-eck-helm")
        write_k3d_list(self.fake_dir, [])
        state = bridge.refresh()
        self.assertEqual(state["mode"], "idle")
        self.assertEqual(state["elasticsearch"], [])
        self.assertIsNone(state["operator"])

    def test_one_missed_probe_is_not_a_teardown(self) -> None:
        self.use(FakeCluster("helm"))
        bridge = Bridge(self.config())
        bridge.refresh()
        down = self.fake_dir / "k3d-eck-helm" / "down"
        down.write_text("", encoding="utf-8")
        self.assertEqual(bridge.refresh()["mode"], "live")
        self.assertEqual(bridge.refresh()["mode"], "idle")
        down.unlink()
        self.assertEqual(bridge.refresh()["mode"], "live")

    def test_without_k3d_the_kube_contexts_are_probed(self) -> None:
        self.use(FakeCluster("helm"))
        (self.fake_dir / "k3d.json").unlink()
        state = Bridge(self.config()).refresh()
        self.assertEqual(state["flow"], "helm")

    def test_cluster_names_follow_the_environment(self) -> None:
        cluster = FakeCluster("gitops")
        cluster.cluster, cluster.context = "demo", "k3d-demo"
        self.use(cluster)
        self.git_repo()
        state = Bridge(self.config(CLUSTER_NAME="demo")).refresh()
        self.assertEqual(state["flow"], "gitops")
        self.assertEqual(state["cluster"]["context"], "k3d-demo")


# ── FlowState ───────────────────────────────────────────────────────────────


class StateTests(FlowTestCase):
    def test_helm_state_shape(self) -> None:
        self.use(FakeCluster("helm"))
        state = Bridge(self.config()).refresh()
        self.assert_valid_state(state)
        self.assertEqual(state["errors"], [])

        self.assertEqual([n["role"] for n in state["cluster"]["nodes"]], ["server", "agent", "agent"])
        self.assertTrue(state["operator"]["ready"])
        self.assertEqual(state["operator"]["installedBy"], "helm")

        (es,) = state["elasticsearch"]
        self.assertEqual((es["name"], es["phase"], es["health"]), ("es01", "Ready", "green"))
        self.assertEqual((es["specVersion"], es["statusVersion"]), ("8.19.5", "8.19.5"))
        self.assertEqual([(s["name"], s["desiredCount"], s["roles"]) for s in es["nodeSets"]], [("master", 3, ["master"]), ("data", 3, ["data", "ingest"])])
        self.assertEqual(es["nodeSets"][0]["statefulSet"], "es01-es-master")
        self.assertEqual([n["name"] for n in es["nodeSets"][1]["nodes"]], ["es01-es-data-0", "es01-es-data-1", "es01-es-data-2"])
        self.assertEqual(es["upgradeInProgress"], [])
        self.assertTrue(any(c["type"] == "ReconciliationComplete" and c["status"] == "True" for c in es["conditions"]))
        nodes = [n for s in es["nodeSets"] for n in s["nodes"]]
        self.assertTrue(all(n["joined"] and n["esVersion"] == "8.19.5" and n["lifecycle"] == "running" for n in nodes))
        self.assertEqual([n["name"] for n in nodes if n["isElectedMaster"]], ["es01-es-master-0"])
        self.assertEqual(es["cluster"]["numberOfNodes"], 6)
        self.assertEqual(es["docs"], 184201)

        self.assertEqual((state["kibana"]["name"], state["kibana"]["health"]), ("kb01", "green"))
        self.assertTrue(state["ingress"]["controllerReady"])
        hosts = {h["host"] for h in state["ingress"]["hosts"]}
        self.assertIn("es01.127-0-0-1.sslip.io", hosts)
        self.assertEqual(state["app"]["trafficMode"], "peak")
        self.assertEqual(state["snapshots"]["repository"], "minio-s3")
        self.assertEqual(state["snapshots"]["latest"]["state"], "SUCCESS")
        self.assertIn("eck-stack", {r["name"] for r in state["helm"]["releases"]})
        self.assertTrue(any(h["release"] == "eck-stack" for h in state["helm"]["history"]))
        self.assertIsNone(state["argocd"])
        self.assertIsNone(state["git"])
        self.assertIsNone(state["run"])
        self.assertNotIn("kubectl", state)

    def write_kubectl_history(self, applied: list[str], healthy: list[str]) -> None:
        state_dir = self.root / "generated" / "kubectl"
        state_dir.mkdir(parents=True, exist_ok=True)
        (state_dir / "applied.tsv").write_text("".join(line + "\n" for line in applied), encoding="utf-8")
        (state_dir / "good_revisions.tsv").write_text("".join(line + "\n" for line in healthy), encoding="utf-8")

    def test_kubectl_state_shape(self) -> None:
        self.use(FakeCluster("kubectl"))
        self.write_kubectl_history(
            [
                "1\t2026-12-21T10:00:00Z\tapplied\t8.19.5\t8.19.5\tapply Elasticsearch 8.19.5, Kibana 8.19.5",
                "2\t2026-12-21T10:20:00Z\tapplied\t8.19.26 (image :8.19.26-does-not-exist)\t8.19.26\tupgrade 8.19.5 → 8.19.26",
                "3\t2026-12-21T10:24:00Z\trejected\t8.19.5\t8.19.5\ta refused apply",
                "4\t2026-12-21T10:25:00Z\tapplied\t8.19.5\t8.19.5\trollback to revision 1 (Elasticsearch 8.19.5)",
                "5\t2026-12-21T10:26:00Z\tinvalid\t8.19.5\t8.19.5\tmalformed result column",
                "not a revision line",
            ],
            ["1\t8.19.5\t8.19.5\t2026-12-21T10:05:00Z"],
        )
        state = Bridge(self.config()).refresh()
        self.assert_valid_state(state)
        self.assertEqual(state["errors"], [])
        self.assertEqual((state["mode"], state["flow"]), ("live", "kubectl"))
        self.assertEqual(state["cluster"]["name"], "eck-kubectl")
        self.assertTrue(state["detected"]["kubectl"])
        self.assertEqual(state["operator"]["installedBy"], "manifest")
        # Nothing on this path is a Helm release, and helm is not even asked.
        self.assertIsNone(state["helm"])
        self.assertEqual([call for call in self.tool_calls() if call and call[0] == "helm"], [])

        history = state["kubectl"]
        self.assertEqual(history["dir"], "generated/kubectl/applied")
        self.assertEqual(history["current"], 4)
        self.assertEqual([r["revision"] for r in history["applied"]], [1, 2, 3, 4])
        self.assertEqual([r["result"] for r in history["applied"]], ["applied", "applied", "rejected", "applied"])
        self.assertEqual([r["healthy"] for r in history["applied"]], [True, False, False, False])
        self.assertEqual(history["applied"][1]["elasticsearch"], "8.19.26 (image :8.19.26-does-not-exist)")
        self.assertEqual(history["applied"][3]["description"], "rollback to revision 1 (Elasticsearch 8.19.5)")

    def test_kubectl_history_missing_or_removed(self) -> None:
        self.use(FakeCluster("kubectl"))
        bridge = Bridge(self.config())
        state = bridge.refresh()
        self.assert_valid_state(state)
        self.assertEqual(state["kubectl"], {"dir": "generated/kubectl/applied", "current": None, "applied": []})

        self.write_kubectl_history(
            [
                "1\t2026-12-21T10:00:00Z\tapplied\t8.19.5\t8.19.5\tinstall",
                "2\t2026-12-21T10:30:00Z\tremoved\t-\t-\tdeleted for the restore",
            ],
            [],
        )
        state = Bridge(self.config()).refresh()
        self.assert_valid_state(state)
        self.assertIsNone(state["kubectl"]["current"])
        self.assertEqual(state["kubectl"]["applied"][1]["result"], "removed")
        self.assertLessEqual(len(state["events"]), 50)
        self.assertEqual(state["events"], sorted(state["events"], key=lambda e: e["ts"]))

    def test_gitops_state_shape(self) -> None:
        self.use(FakeCluster("gitops"))
        self.git_repo(("scratch/20261220-180000", "scratch/20261220-190000", "feature/x"))
        state = Bridge(self.config()).refresh()
        self.assert_valid_state(state)
        self.assertEqual(state["errors"], [])

        self.assertEqual([e["name"] for e in state["elasticsearch"]], ["es01", "es02"])
        es01, es02 = state["elasticsearch"]
        self.assertEqual([(s["name"], s["desiredCount"]) for s in es01["nodeSets"]], [("default", 3)])
        self.assertEqual([(s["name"], s["desiredCount"]) for s in es02["nodeSets"]], [("default", 2)])
        self.assertEqual(len(es02["nodeSets"][0]["nodes"]), 2)
        self.assertEqual(state["operator"]["installedBy"], "manifest")

        argo = state["argocd"]
        self.assertEqual((argo["app"], argo["syncStatus"], argo["healthStatus"]), ("eck-gitops", "Synced", "Healthy"))
        self.assertEqual(argo["targetRevision"], "main")
        self.assertTrue(any(r["kind"] == "Elasticsearch" and r["name"] == "es01" for r in argo["resources"]))
        self.assertTrue(all(r["syncWave"] is None or isinstance(r["syncWave"], str) for r in argo["resources"]))
        self.assertEqual(state["git"]["targetRevision"], "main")
        self.assertEqual(state["git"]["scratchBranches"], ["scratch/20261220-180000", "scratch/20261220-190000"])
        # The GitOps path installs Gitea with Helm; the stack itself is not a release.
        self.assertEqual([r["name"] for r in state["helm"]["releases"]], ["gitea"])

    def test_argocd_distinguishes_sync_results_from_hooks(self) -> None:
        es = {"kind": "Elasticsearch", "name": "es01", "status": "Synced", "syncWave": 10}
        post = {"kind": "Job", "name": "postsync", "hookType": "PostSync", "hookPhase": "Succeeded"}
        app = {"status": {"resources": [es], "operationState": {
            "syncResult": {"resources": [{**es, "hookPhase": "Succeeded"}, post]},
        }}}
        hook = {"kind": "Job", "metadata": {"name": "postsync", "annotations": {
            "argocd.argoproj.io/hook": "PostSync", "argocd.argoproj.io/sync-wave": "30",
        }}}
        normal, postsync = build_argocd(app, [hook])["resources"]
        self.assertEqual((normal["syncWave"], normal["hookPhase"]), ("10", None))
        self.assertEqual((postsync["status"], postsync["syncWave"], postsync["hookPhase"]), ("Hook", "30", "Succeeded"))
        self.assertIsNone(build_argocd(app)["resources"][1]["syncWave"])

    def test_rolling_upgrade_is_visible(self) -> None:
        cluster = FakeCluster("helm")
        cluster.begin_upgrade("8.19.26", restarted=["es01-es-data-2"], terminating="es01-es-data-1")
        self.use(cluster)
        state = Bridge(self.config()).refresh()
        self.assert_valid_state(state)

        (es,) = state["elasticsearch"]
        self.assertEqual((es["specVersion"], es["statusVersion"], es["phase"], es["health"]), ("8.19.26", "8.19.5", "ApplyingChanges", "yellow"))
        self.assertEqual((es["generation"], es["observedGeneration"]), (2, 2))
        waiting = {n["name"]: n for n in es["upgradeInProgress"]}
        self.assertEqual(waiting["es01-es-data-1"]["status"], "DELETED")
        self.assertEqual(waiting["es01-es-data-0"]["predicate"], "only_restart_healthy_node_if_green_or_yellow")
        self.assertIn("failed predicate", waiting["es01-es-data-0"]["message"])

        nodes = {n["name"]: n for s in es["nodeSets"] for n in s["nodes"]}
        self.assertEqual(nodes["es01-es-data-2"]["esVersion"], "8.19.26")
        self.assertEqual(nodes["es01-es-data-2"]["version"], "8.19.26")
        self.assertEqual(nodes["es01-es-data-1"]["lifecycle"], "terminating")
        self.assertFalse(nodes["es01-es-data-1"]["joined"])
        self.assertIsNone(nodes["es01-es-data-1"]["esVersion"])
        self.assertEqual(nodes["es01-es-data-0"]["esVersion"], "8.19.5")
        self.assertEqual(es["cluster"]["shardAllocation"], "primaries")
        self.assertEqual(es["cluster"]["numberOfNodes"], 5)
        self.assertGreater(es["cluster"]["unassignedShards"], 0)
        self.assertTrue(any(e["reason"] == "Killing" and e["object"].endswith("es01-es-data-1") for e in state["events"]))

        cluster.finish_upgrade()
        self.use(cluster)
        after = Bridge(self.config()).refresh()
        self.assertEqual(after["elasticsearch"][0]["statusVersion"], "8.19.26")
        self.assertEqual(after["elasticsearch"][0]["upgradeInProgress"], [])

    def test_pod_lifecycles(self) -> None:
        def make(**status: Any) -> dict[str, Any]:
            return {
                "metadata": {"name": "p", "namespace": "ns", **status.pop("metadata", {})},
                "spec": {"nodeName": "n1", "containers": [{"name": "main", "image": "docker.elastic.co/elasticsearch/elasticsearch:8.19.5"}]},
                "status": status,
            }

        ready = {"type": "Ready", "status": "True"}
        running = build_pod(make(phase="Running", conditions=[ready], containerStatuses=[{"name": "main", "ready": True, "restartCount": 2, "state": {"running": {"startedAt": "2026-12-20T17:00:00Z"}}}]))
        self.assertEqual((running["lifecycle"], running["ready"], running["restarts"], running["version"]), ("running", True, 2, "8.19.5"))

        starting = build_pod(make(phase="Running", conditions=[{"type": "Ready", "status": "False"}], containerStatuses=[{"name": "main", "ready": False, "restartCount": 0, "state": {"running": {}}}]))
        self.assertEqual(starting["lifecycle"], "starting")

        pending = build_pod(make(phase="Pending", conditions=[{"type": "PodScheduled", "status": "False", "reason": "Unschedulable"}]))
        self.assertEqual(pending["lifecycle"], "pending")

        pull = build_pod(make(phase="Pending", containerStatuses=[{"name": "main", "ready": False, "restartCount": 0, "state": {"waiting": {"reason": "ImagePullBackOff", "message": "Back-off pulling image"}}}]))
        self.assertEqual(pull["lifecycle"], "image-error")
        self.assertEqual(pull["reason"], "ImagePullBackOff")

        crash = build_pod(make(phase="Running", containerStatuses=[{"name": "main", "ready": False, "restartCount": 7, "state": {"waiting": {"reason": "CrashLoopBackOff"}}}]))
        self.assertEqual(crash["lifecycle"], "crashloop")

        going = build_pod(make(phase="Running", conditions=[ready], metadata={"deletionTimestamp": "2026-12-20T18:10:00Z"}))
        self.assertEqual(going["lifecycle"], "terminating")

        failed = build_pod(make(phase="Failed", reason="Evicted"))
        self.assertEqual(failed["lifecycle"], "failed")

        for pod in (running, starting, pending, pull, crash, going, failed):
            report = flow_contract.Report()
            flow_contract.pod_state(pod, "pod", report)
            self.assertEqual(errors_of(report), [])

    def test_small_parsers(self) -> None:
        self.assertEqual(image_version("docker.elastic.co/elasticsearch/elasticsearch:8.19.5"), "8.19.5")
        self.assertEqual(image_version("localhost:5000/kibana:9.0.1@sha256:abc"), "9.0.1")
        self.assertIsNone(image_version("search-demo"))
        self.assertEqual(iso_utc("2026-12-20 13:09:17.574992 -0600 CST"), "2026-12-20T19:09:17Z")
        self.assertEqual(iso_utc("2026-12-20T13:04:22.96911-06:00"), "2026-12-20T19:04:22Z")
        self.assertEqual(iso_utc("2026-12-20T19:04:22Z"), "2026-12-20T19:04:22Z")

    def test_a_failing_section_is_soft(self) -> None:
        self.use(FakeCluster("helm"))
        (self.fake_dir / "k3d-eck-helm" / "elastic-stack.kibanas.kibana.k8s.elastic.co.json").write_text("{not json", encoding="utf-8")
        (self.fake_dir / "k3d-eck-helm" / "helm.list.json").unlink()
        state = Bridge(self.config()).refresh()
        self.assert_valid_state(state)
        self.assertEqual(state["mode"], "live")
        self.assertIsNone(state["helm"])
        self.assertIsNone(state["kibana"])
        self.assertEqual(len(state["elasticsearch"]), 1)
        joined = "\n".join(state["errors"])
        self.assertIn("helm list", joined)
        self.assertIn("kibana", joined.lower())

    def test_elasticsearch_api_failure_keeps_kubernetes_view(self) -> None:
        cluster = self.use(FakeCluster("helm"))
        self.ingress.fail_hosts.add(cluster.host("es01"))
        state = Bridge(self.config()).refresh()
        self.assert_valid_state(state)
        (es,) = state["elasticsearch"]
        self.assertEqual(es["phase"], "Ready")
        self.assertNotIn("cluster", es)
        self.assertIsNone(state["snapshots"])
        nodes = [n for s in es["nodeSets"] for n in s["nodes"]]
        self.assertTrue(all(n["esVersion"] is None for n in nodes))
        self.assertTrue(all(n["version"] == "8.19.5" for n in nodes))
        self.assertTrue(any("es01" in e for e in state["errors"]), state["errors"])

    def test_secrets_never_reach_the_state(self) -> None:
        self.use(FakeCluster("helm"))
        state = Bridge(self.config()).refresh()
        text = json.dumps(state)
        self.assertNotIn(ES_PASSWORD, text)
        # The leaked credential in a Kubernetes event was there to be redacted.
        self.assertTrue(any(e["reason"] == "Failed" and "demo-seed" in e["object"] for e in state["events"]))

        redactor = Redactor()
        redactor.add("s3cr3t-value")
        self.assertNotIn("s3cr3t-value", redactor.text("token s3cr3t-value here"))
        scrubbed = redactor.text("Authorization: Bearer abcdefgh.ijklmnop.qrstuvwx and password=hunter2hunter2")
        self.assertNotIn("abcdefgh.ijklmnop", scrubbed)
        self.assertNotIn("hunter2hunter2", scrubbed)

    def test_only_reads_and_always_with_a_context(self) -> None:
        self.use(FakeCluster("gitops"))
        self.git_repo()
        bridge = Bridge(self.config())
        bridge.refresh()
        bridge.refresh()
        calls = self.tool_calls()
        self.assertTrue(calls)
        for call in calls:
            tool, args = call[0], call[1:]
            if tool == "kubectl":
                self.assertIn("--context", args, call)
                self.assertEqual(args[args.index("--context") + 1], "k3d-eck-gitops", call)
                verbs = [a for a in args if not a.startswith("-") and a != "k3d-eck-gitops"]
                self.assertEqual(verbs[0], "get", call)
            elif tool == "k3d":
                self.assertEqual(args[:2], ["cluster", "list"], call)
            elif tool == "helm":
                self.assertIn(args[0], ("version", "list", "history"), call)
        methods = {method for method, _host, _path in self.ingress.requests}
        self.assertEqual(methods, {"GET"})
        self.assertTrue(self.ingress.requests)

    def test_unrelated_helm_on_path_is_skipped(self) -> None:
        decoy = self.tmp / "decoy"
        decoy.mkdir()
        install_decoy_helm(decoy)
        os.environ["PATH"] = f"{decoy}{os.pathsep}{os.environ['PATH']}"
        self.use(FakeCluster("helm"))
        state = Bridge(self.config()).refresh()
        self.assertEqual(state["errors"], [])
        self.assertTrue(state["helm"]["releases"])

    def test_helm_4_is_not_given_flags_it_dropped(self) -> None:
        os.environ["FAKE_HELM_VERSION"] = "v4.3.3+gcd79a89"
        self.use(FakeCluster("helm"))
        state = Bridge(self.config()).refresh()
        self.assertEqual(state["errors"], [])
        self.assertTrue(state["helm"]["releases"])

    def test_state_answers_fast_while_the_cluster_hangs(self) -> None:
        self.use(FakeCluster("helm"))
        server = self.serve(poll_seconds=0.1)
        server.bridge.start()
        self.wait_for(lambda: self.get_json("/api/flow/state")["elasticsearch"], what="first live state")

        (self.fake_dir / "k3d-eck-helm" / "delay").write_text("3", encoding="utf-8")
        time.sleep(0.4)
        slowest = 0.0
        for _ in range(5):
            started = time.monotonic()
            state = self.get_json("/api/flow/state")
            slowest = max(slowest, time.monotonic() - started)
        self.assertLess(slowest, 0.5)
        self.assertEqual(state["mode"], "live")
        self.assertEqual(len(state["elasticsearch"]), 1)


# ── Run reducer ─────────────────────────────────────────────────────────────


class ReducerTests(unittest.TestCase):
    def reduce(self, *events: dict[str, Any]) -> RunReducer:
        reducer = RunReducer()
        for ev in events:
            reducer.apply(ev)
        return reducer

    def assert_valid_run(self, run: dict[str, Any]) -> None:
        report = flow_contract.Report()
        flow_contract.run_state(run, "run", report)
        self.assertEqual(errors_of(report), [])

    def test_plan_then_steps(self) -> None:
        reducer = self.reduce(run_start())
        run = reducer.current()
        self.assert_valid_run(run)
        self.assertEqual((run["id"], run["flow"], run["kind"], run["status"]), ("r1", "gitops", "upgrade", "running"))
        self.assertEqual((run["from"], run["to"]), ("8.19.5", "8.19.26"))
        self.assertEqual([(s["id"], s["status"]) for s in run["steps"]], [("snapshot", "pending"), ("sync", "pending"), ("verify", "pending")])
        self.assertEqual(run["steps"][0]["explain"], "Why.")
        self.assertIsNone(run["currentStep"])

        reducer.apply(event("step.start", step="snapshot", status="running", ts="2026-12-20T18:00:05Z", command="make snapshot"))
        reducer.apply(event("note", step="snapshot", detail="snapshot started", ts="2026-12-20T18:00:06Z"))
        run = reducer.current()
        self.assertEqual(run["currentStep"], "snapshot")
        step = run["steps"][0]
        self.assertEqual((step["status"], step["startedAt"], step["title"]), ("running", "2026-12-20T18:00:05Z", "Take pre-upgrade snapshot"))
        self.assertEqual(step["notes"][0]["detail"], "snapshot started")

        reducer.apply(event("step.end", step="snapshot", status="ok", ts="2026-12-20T18:00:20Z", detail="SUCCESS"))
        reducer.apply(event("step.start", step="sync", status="running", ts="2026-12-20T18:00:21Z"))
        reducer.apply(event("step.end", step="sync", status="failed", ts="2026-12-20T18:03:00Z", detail="timed out"))
        reducer.apply(event("run.end", status="failed", ts="2026-12-20T18:03:01Z"))
        run = reducer.current()
        self.assert_valid_run(run)
        self.assertEqual((run["status"], run["endedAt"], run["currentStep"]), ("failed", "2026-12-20T18:03:01Z", None))
        self.assertEqual([(s["id"], s["status"]) for s in run["steps"]], [("snapshot", "ok"), ("sync", "failed"), ("verify", "skipped")])
        self.assertEqual(run["steps"][0]["endedAt"], "2026-12-20T18:00:20Z")

    def test_unplanned_step_is_added_where_it_happens(self) -> None:
        reducer = self.reduce(
            run_start(),
            event("step.start", step="snapshot", status="running"),
            event("step.end", step="snapshot", status="ok"),
            event("step.start", step="extra-check", title="Extra check", status="running", actor="make"),
        )
        run = reducer.current()
        self.assert_valid_run(run)
        self.assertEqual([s["id"] for s in run["steps"]], ["snapshot", "extra-check", "sync", "verify"])
        self.assertEqual(run["steps"][1]["title"], "Extra check")

    def test_steps_without_a_declared_run(self) -> None:
        reducer = self.reduce(event("step.start", run_id="adhoc-20261220", flow="unknown", step="snapshot", title="Take snapshot", status="running"))
        run = reducer.current()
        self.assert_valid_run(run)
        self.assertEqual((run["status"], run["currentStep"]), ("running", "snapshot"))
        reducer.apply(event("step.end", run_id="adhoc-20261220", flow="unknown", step="snapshot", status="ok"))
        run = reducer.current()
        self.assertEqual(run["status"], "ok")
        self.assertIsNotNone(run["endedAt"])

    def test_second_run_start_for_a_running_run_keeps_progress(self) -> None:
        reducer = self.reduce(
            run_start(plan=PLAN[:2]),
            event("step.start", step="snapshot", status="running"),
            event("step.end", step="snapshot", status="ok"),
            run_start(plan=PLAN),
        )
        run = reducer.current()
        self.assertEqual([(s["id"], s["status"]) for s in run["steps"]], [("snapshot", "ok"), ("sync", "pending"), ("verify", "pending")])

    def test_newest_open_run_wins_then_the_last_finished(self) -> None:
        reducer = self.reduce(run_start("a"), event("run.end", "a", status="ok"), run_start("b", flow="helm"))
        self.assertEqual(reducer.current()["id"], "b")
        reducer.apply(event("run.end", "b", flow="helm", status="rolled-back"))
        current = reducer.current()
        self.assertEqual((current["id"], current["status"]), ("b", "rolled-back"))
        self.assertEqual(reducer.get("a")["status"], "ok")

    def test_an_open_run_does_not_hide_a_run_that_started_later_and_finished(self) -> None:
        # Run a's writer was killed: the file is intact and never gets a run.end.
        reducer = self.reduce(
            run_start("a"),
            event("step.start", "a", step="snapshot", status="running"),
            run_start("b", flow="helm"),
        )
        self.assertEqual(reducer.current()["id"], "b")
        reducer.apply(event("run.end", "b", flow="helm", status="ok"))
        current = reducer.current()
        self.assertEqual((current["id"], current["status"]), ("b", "ok"), "the stale run came back in front of the newer one")
        # It is not declared dead: if it reports again it is the live run.
        reducer.apply(event("step.end", "a", step="snapshot", status="ok"))
        current = reducer.current()
        self.assertEqual((current["id"], current["status"]), ("a", "running"))

    def test_a_finished_run_does_not_hide_an_open_run_that_started_after_it(self) -> None:
        reducer = self.reduce(run_start("a"), run_start("b", flow="helm"), event("run.end", "a", status="ok"))
        self.assertEqual(reducer.current()["id"], "b")

    def detached(self, now: float = 100.0) -> RunReducer:
        reducer = self.reduce(
            run_start("a"),
            event("step.start", "a", step="snapshot", status="running", ts="2026-12-20T18:00:05Z"),
        )
        self.assertTrue(reducer.detach_open(now))
        return reducer

    def assert_lost(self, run: dict[str, Any]) -> None:
        self.assert_valid_run(run)
        self.assertEqual((run["status"], run["endedAt"], run["currentStep"]), ("failed", "2026-12-20T18:00:05Z", None))
        self.assertEqual([(s["id"], s["status"]) for s in run["steps"]], [("snapshot", "failed"), ("sync", "skipped"), ("verify", "skipped")])
        self.assertEqual(run["steps"][0]["detail"], flow_runs.LOST_STEP_DETAIL)
        self.assertEqual([n["detail"] for n in run["notes"]], [flow_runs.LOST_RUN_NOTE])

    def test_a_run_whose_events_vanished_stays_open_for_a_grace_period(self) -> None:
        reducer = self.detached(now=100.0)
        self.assertFalse(reducer.expire(100.0 + flow_runs.DETACH_GRACE_SECONDS - 0.1))
        current = reducer.current()
        self.assertEqual((current["id"], current["status"], current["currentStep"]), ("a", "running", "snapshot"))
        self.assertTrue(reducer.expire(100.0 + flow_runs.DETACH_GRACE_SECONDS))
        self.assert_lost(reducer.current())
        self.assertFalse(reducer.expire(10_000.0), "it is closed once")

    def test_a_run_whose_events_vanished_is_closed_when_another_run_starts(self) -> None:
        reducer = self.detached()
        reducer.apply(run_start("b", flow="helm"))
        self.assert_lost(reducer.get("a"))
        self.assertEqual(reducer.current()["id"], "b")
        reducer.apply(event("run.end", "b", flow="helm", status="ok"))
        current = reducer.current()
        self.assertEqual((current["id"], current["status"]), ("b", "ok"))

    def test_a_run_that_carries_on_after_its_events_vanished_is_not_given_up(self) -> None:
        reducer = self.detached(now=100.0)
        reducer.apply(event("step.end", "a", step="snapshot", status="ok"))
        self.assertFalse(reducer.expire(10_000.0))
        reducer.apply(run_start("b", flow="helm"))
        self.assertEqual(reducer.get("a")["status"], "running")

    def test_a_run_given_up_as_lost_comes_back_when_it_reports_again(self) -> None:
        reducer = self.detached(now=100.0)
        reducer.expire(10_000.0)
        self.assert_lost(reducer.get("a"))
        reducer.apply(event("note", "a", detail="still here", ts="2026-12-20T18:10:00Z"))
        run = reducer.current()
        self.assert_valid_run(run)
        self.assertEqual((run["id"], run["status"], run["endedAt"], run["currentStep"]), ("a", "running", None, "snapshot"))
        self.assertEqual([(s["id"], s["status"]) for s in run["steps"]], [("snapshot", "running"), ("sync", "pending"), ("verify", "pending")])
        self.assertNotIn("detail", run["steps"][0])
        self.assertNotIn("notes", run)
        reducer.apply(event("run.end", "a", status="ok"))
        self.assertEqual(reducer.current()["status"], "ok")

    def test_a_lost_run_that_reports_its_own_end_gets_that_end(self) -> None:
        reducer = self.detached(now=100.0)
        reducer.expire(10_000.0)
        reducer.apply(event("run.end", "a", status="rolled-back"))
        run = reducer.current()
        self.assertEqual(run["status"], "rolled-back")
        self.assertNotIn("notes", run)

    def test_old_runs_are_dropped(self) -> None:
        reducer = RunReducer()
        reducer.apply(run_start("stuck"))  # never ends, never speaks again
        total = flow_runs.MAX_RUNS * 5
        for n in range(total):
            reducer.apply(run_start(f"r{n}"))
            reducer.apply(event("step.start", f"r{n}", step="snapshot", status="running"))
            reducer.apply(event("run.end", f"r{n}", status="ok"))
            self.assertLessEqual(len(reducer.runs()), flow_runs.MAX_RUNS)
        ids = [r["id"] for r in reducer.runs()]
        self.assertEqual(len(ids), flow_runs.MAX_RUNS)
        self.assertIn(f"r{total - 1}", ids)
        self.assertNotIn("r0", ids)
        # Finished runs go before an open one.
        self.assertIn("stuck", ids)
        self.assertEqual(reducer.current()["id"], f"r{total - 1}")
        for table in (reducer._started_order, reducer._ended_order, reducer._activity, reducer._last_ts, reducer._detached, reducer._lost):
            self.assertLessEqual(len(table), flow_runs.MAX_RUNS)

    def test_open_runs_are_dropped_too_when_nothing_else_is_left(self) -> None:
        reducer = RunReducer()
        for n in range(flow_runs.MAX_RUNS * 3):
            reducer.apply(run_start(f"open{n}"))
        ids = [r["id"] for r in reducer.runs()]
        self.assertEqual(len(ids), flow_runs.MAX_RUNS)
        self.assertEqual(reducer.current()["id"], f"open{flow_runs.MAX_RUNS * 3 - 1}")

    def test_a_run_cannot_grow_without_bound(self) -> None:
        reducer = self.reduce(run_start(plan=[]))
        for n in range(flow_runs.MAX_STEPS_PER_RUN + 50):
            reducer.apply(event("step.start", step=f"s{n}", status="running"))
            reducer.apply(event("step.end", step=f"s{n}", status="ok"))
        for n in range(flow_runs.MAX_NOTES_PER_STEP + 50):
            reducer.apply(event("note", step="s0", detail=f"note {n}"))
            reducer.apply(event("run.end", status="ok", detail=f"ended {n}"))
        run = reducer.current()
        self.assertEqual(len(run["steps"]), flow_runs.MAX_STEPS_PER_RUN)
        self.assertEqual(len(run["steps"][0]["notes"]), flow_runs.MAX_NOTES_PER_STEP)
        self.assertEqual(len(run["notes"]), flow_runs.MAX_NOTES_PER_STEP)

    def test_garbage_is_ignored(self) -> None:
        reducer = self.reduce(
            "not an event",  # type: ignore[arg-type]
            {"type": "step.start"},
            {"type": "made.up", "run_id": "x", "flow": "gitops", "ts": "2026-12-20T18:00:00Z"},
            run_start(),
            event("step.end", step="snapshot", status="nonsense"),
        )
        run = reducer.current()
        self.assertEqual(run["id"], "r1")
        self.assert_valid_run(run)

    def test_emitter_output_reduces_cleanly(self) -> None:
        if not shutil.which("jq") or not Path("/bin/bash").exists():
            self.skipTest("needs jq and /bin/bash")
        tmp = Path(tempfile.mkdtemp(prefix="flow-emit-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        script = """
set -euo pipefail
source "$1/scripts/lib/flow_events.sh"
PLAN="$(flow_plan "$(flow_plan_step snapshot 'Take pre-upgrade snapshot' elasticsearch es01 'Why.')" "$(flow_plan_step verify 'Verify' make)")"
flow_run_start helm upgrade "Upgrade 8.19.5 -> 8.19.26" from=8.19.5 to=8.19.26 plan="$PLAN"
flow_step_start snapshot "Take pre-upgrade snapshot" actor=elasticsearch target=es01
flow_note snapshot 'it said "done" with a \\\\ backslash' actor=elasticsearch
flow_step_end snapshot ok detail="SUCCESS"
flow_step verify "Verify" actor=make -- true
flow_run_end ok
"""
        env = {**os.environ, "FLOW_DIR": str(tmp), "RUN_ID": "run-1", "FLOW_EVENTS": "1"}
        for key in ("FLOW_RUN_ID", "FLOW_NAME", "FLOW_EVENTS_FILE", "FLOW_RUN_SHARED", "FLOW_RUN_ACTIVE"):
            env.pop(key, None)
        done = subprocess.run(["/bin/bash", "-c", script, "emit", str(REPO_ROOT)], env=env, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        kind, report = flow_contract.validate_file(tmp / "events.jsonl")
        self.assertEqual((kind, errors_of(report)), ("events", []))

        tail = EventTail(tmp / "events.jsonl")
        events = tail.poll()
        self.assertEqual([e["type"] for e in events], ["run.start", "step.start", "note", "step.end", "step.start", "step.end", "run.end"])
        self.assertEqual([e["seq"] for e in events], list(range(1, 8)))
        run = tail.current_run()
        self.assert_valid_run(run)
        self.assertEqual((run["id"], run["flow"], run["status"], run["to"]), ("run-1", "helm", "ok", "8.19.26"))
        self.assertEqual([(s["id"], s["status"]) for s in run["steps"]], [("snapshot", "ok"), ("verify", "ok")])
        self.assertIn('"done"', run["steps"][0]["notes"][0]["detail"])
        self.assertFalse((tmp / "current_run").exists())


class EventTailTests(FlowTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.path = self.root / "generated" / "flow" / "events.jsonl"
        self.tail = EventTail(self.path)

    def test_missing_file_is_no_run(self) -> None:
        self.assertEqual(self.tail.poll(), [])
        self.assertIsNone(self.tail.current_run())
        self.assertEqual(self.tail.last_seq, 0)

    def test_sequence_numbers_are_line_numbers(self) -> None:
        self.append_events(run_start(), event("step.start", step="snapshot", status="running"))
        self.assertEqual([e["seq"] for e in self.tail.poll()], [1, 2])
        self.append_events(event("step.end", step="snapshot", status="ok"))
        self.assertEqual([e["seq"] for e in self.tail.poll()], [3])
        self.assertEqual(self.tail.poll(), [])
        self.assertEqual([e["seq"] for e in self.tail.events_after(1)], [2, 3])
        self.assertEqual(self.tail.events_after(3), [])

    def test_half_written_line_waits_for_its_newline(self) -> None:
        self.append_events(run_start())
        self.tail.poll()
        line = json.dumps(event("step.start", step="snapshot", status="running"))
        with self.path.open("a", encoding="utf-8") as fh:
            fh.write(line[:40])
        self.assertEqual(self.tail.poll(), [])
        with self.path.open("a", encoding="utf-8") as fh:
            fh.write(line[40:] + "\n")
        (ev,) = self.tail.poll()
        self.assertEqual((ev["seq"], ev["step"]), (2, "snapshot"))

    def test_malformed_lines_keep_their_line_number(self) -> None:
        self.append_events(run_start())
        with self.path.open("a", encoding="utf-8") as fh:
            fh.write("{broken\n\n[1, 2]\n")
        self.append_events(event("step.start", step="snapshot", status="running"))
        events = self.tail.poll()
        self.assertEqual([(e["seq"], e["type"]) for e in events], [(1, "run.start"), (5, "step.start")])

    def test_run_survives_the_file_being_deleted(self) -> None:
        self.append_events(run_start(), event("step.start", step="snapshot", status="running"))
        self.tail.poll()
        generation = self.tail.generation
        self.path.unlink()
        self.assertEqual(self.tail.poll(), [])
        run = self.tail.current_run()
        self.assertEqual((run["id"], run["status"], run["currentStep"]), ("r1", "running", "snapshot"))
        self.assertEqual(self.tail.generation, generation + 1)

        # The emitter recreates the file: numbering restarts, the run carries on.
        self.append_events(event("step.end", step="snapshot", status="ok"), event("run.end", status="ok"))
        events = self.tail.poll()
        self.assertEqual([e["seq"] for e in events], [1, 2])
        run = self.tail.current_run()
        self.assertEqual(run["status"], "ok")
        self.assertEqual([(s["id"], s["status"]) for s in run["steps"]], [("snapshot", "ok"), ("sync", "skipped"), ("verify", "skipped")])

    def test_run_survives_truncation_mid_run(self) -> None:
        self.append_events(run_start(), event("step.start", step="snapshot", status="running"), event("step.end", step="snapshot", status="ok"))
        self.tail.poll()
        generation = self.tail.generation
        self.path.write_text(json.dumps(event("step.start", step="sync", status="running")) + "\n", encoding="utf-8")
        events = self.tail.poll()
        self.assertEqual([(e["seq"], e["step"]) for e in events], [(1, "sync")])
        self.assertEqual(self.tail.generation, generation + 1)
        run = self.tail.current_run()
        self.assertEqual(run["currentStep"], "sync")
        self.assertEqual([(s["id"], s["status"]) for s in run["steps"]], [("snapshot", "ok"), ("sync", "running"), ("verify", "pending")])
        # A client that was ahead of the new file gets everything again.
        self.assertEqual([e["seq"] for e in self.tail.events_after(3, generation)], [1])

    def test_file_replaced_with_same_size_content(self) -> None:
        first = event("step.start", step="snapshot", status="running")
        second = event("step.start", step="snapshoT", status="running")
        self.append_events(first)
        self.tail.poll()
        generation = self.tail.generation
        self.path.write_text(json.dumps(second) + "\n", encoding="utf-8")
        events = self.tail.poll()
        self.assertEqual(len(events), 1)
        self.assertEqual(self.tail.generation, generation + 1)

    def replace_with(self, *events: dict[str, Any]) -> None:
        """Swap the events file for a new one, the way `rm -rf generated` and a
        later script do."""
        fresh = self.path.with_name("events.jsonl.new")
        fresh.write_text("".join(json.dumps(ev) + "\n" for ev in events), encoding="utf-8")
        os.replace(fresh, self.path)

    def test_lines_written_just_before_the_file_is_deleted_are_still_read(self) -> None:
        # teardown.sh: run.end, then rm -rf generated at once.
        self.append_events(run_start(), event("step.start", step="snapshot", status="running"))
        self.tail.poll()
        generation = self.tail.generation
        self.append_events(event("step.end", step="snapshot", status="ok"), event("run.end", status="ok"))
        shutil.rmtree(self.path.parent)
        events = self.tail.poll()
        self.assertEqual([(e["seq"], e["type"]) for e in events], [(3, "step.end"), (4, "run.end")])
        run = self.tail.current_run()
        self.assertEqual((run["id"], run["status"]), ("r1", "ok"))
        self.assertEqual(self.tail.generation, generation + 1)
        self.assertEqual(self.tail.events_after(0), [], "the file is gone")
        self.assertEqual(self.tail.poll(), [])

    def test_a_replaced_file_does_not_leave_a_ghost_run(self) -> None:
        # Run a starts, the file is replaced, run b starts and ends.
        self.append_events(run_start("a"), event("step.start", "a", step="snapshot", status="running", ts="2026-12-20T18:00:05Z"))
        self.tail.poll()
        generation = self.tail.generation
        self.replace_with(run_start("b", flow="helm"), event("run.end", "b", flow="helm", status="ok"))
        events = self.tail.poll()
        self.assertEqual([(e["seq"], e["run_id"], e["type"]) for e in events], [(1, "b", "run.start"), (2, "b", "run.end")])
        self.assertEqual(self.tail.generation, generation + 1)
        current = self.tail.current_run()
        self.assertEqual((current["id"], current["status"]), ("b", "ok"), "the run whose events vanished is still in front")
        runs = {r["id"]: r for r in self.tail.reducer.runs()}
        self.assertEqual({rid: r["status"] for rid, r in runs.items()}, {"a": "failed", "b": "ok"})
        self.assertEqual(runs["a"]["endedAt"], "2026-12-20T18:00:05Z")
        self.assertEqual([(s["id"], s["status"]) for s in runs["a"]["steps"]], [("snapshot", "failed"), ("sync", "skipped"), ("verify", "skipped")])
        self.assertEqual([n["detail"] for n in runs["a"]["notes"]], [flow_runs.LOST_RUN_NOTE])
        # And it stays that way.
        for _ in range(3):
            self.tail.poll()
            self.assertEqual(self.tail.current_run()["id"], "b")

    def test_no_ghost_run_when_the_file_is_deleted_and_written_again(self) -> None:
        self.append_events(run_start("a"), event("step.start", "a", step="snapshot", status="running"))
        self.tail.poll()
        self.path.unlink()
        self.append_events(run_start("b", flow="helm"))
        self.tail.poll()
        self.assertEqual(self.tail.current_run()["id"], "b")
        self.append_events(event("run.end", "b", flow="helm", status="failed"))
        self.tail.poll()
        current = self.tail.current_run()
        self.assertEqual((current["id"], current["status"]), ("b", "failed"))
        self.assertEqual(self.tail.reducer.get("a")["status"], "failed")

    def test_no_ghost_run_when_the_file_is_truncated_in_place(self) -> None:
        self.append_events(run_start("a"), event("step.start", "a", step="snapshot", status="running"))
        self.tail.poll()
        self.path.write_text(
            json.dumps(run_start("b", flow="helm")) + "\n" + json.dumps(event("run.end", "b", flow="helm", status="ok")) + "\n",
            encoding="utf-8",
        )
        self.tail.poll()
        current = self.tail.current_run()
        self.assertEqual((current["id"], current["status"]), ("b", "ok"))
        self.assertEqual(self.tail.reducer.get("a")["status"], "failed")

    def test_a_run_whose_file_vanished_and_that_never_speaks_again_ends_by_itself(self) -> None:
        clock = [1000.0]
        tail = EventTail(self.path, clock=lambda: clock[0], detach_grace=30.0)
        self.append_events(run_start("a"), event("step.start", "a", step="snapshot", status="running"))
        tail.poll()
        self.path.unlink()
        tail.poll()
        revision = tail.revision
        clock[0] += 29.0
        tail.poll()
        self.assertEqual(tail.current_run()["status"], "running")
        self.assertEqual(tail.revision, revision)
        clock[0] += 2.0
        self.assertEqual(tail.poll(), [])
        run = tail.current_run()
        self.assertEqual((run["id"], run["status"], run["currentStep"]), ("a", "failed", None))
        self.assertEqual([n["detail"] for n in run["notes"]], [flow_runs.LOST_RUN_NOTE])
        self.assertGreater(tail.revision, revision, "the bridge is told that the run changed without an event")

    def test_the_bridge_state_follows_a_replaced_events_file(self) -> None:
        bridge = Bridge(self.config())
        self.addCleanup(bridge.tail.close)
        self.append_events(run_start("a"), event("step.start", "a", step="snapshot", status="running"))
        self.assertEqual(bridge.refresh()["run"]["id"], "a")
        self.replace_with(run_start("b", flow="helm"), event("run.end", "b", flow="helm", status="ok"))
        state = bridge.refresh()
        self.assert_valid_state(state)
        self.assertEqual((state["run"]["id"], state["run"]["status"]), ("b", "ok"))

    def test_secrets_in_events_are_redacted(self) -> None:
        redactor = Redactor()
        redactor.add(ES_PASSWORD)
        tail = EventTail(self.path, sanitize=redactor.deep)
        self.append_events(run_start(), event("note", detail=f"curl -u elastic:{ES_PASSWORD} failed"))
        events = tail.poll()
        self.assertNotIn(ES_PASSWORD, json.dumps(events))
        self.assertNotIn(ES_PASSWORD, json.dumps(tail.current_run()))


# ── HTTP ────────────────────────────────────────────────────────────────────


class HttpTests(FlowTestCase):
    def test_health(self) -> None:
        self.serve()
        health = self.get_json("/api/flow/health")
        self.assertEqual(health["ok"], True)
        self.assertEqual(health["pid"], os.getpid())

    def test_state_endpoint_idle_and_live(self) -> None:
        server = self.serve()
        server.bridge.refresh()
        state = self.get_json("/api/flow/state")
        self.assertEqual(state["mode"], "idle")
        self.assert_valid_state(state)

        self.use(FakeCluster("helm"))
        server.bridge.refresh()
        state = self.get_json("/api/flow/state")
        self.assertEqual((state["mode"], state["flow"]), ("live", "helm"))
        self.assert_valid_state(state)

    def test_state_includes_the_current_run_even_when_idle(self) -> None:
        server = self.serve()
        self.append_events(run_start(flow="helm"), event("step.start", flow="helm", step="snapshot", status="running"))
        server.bridge.refresh()
        state = self.get_json("/api/flow/state")
        self.assertEqual(state["mode"], "idle")
        self.assertEqual((state["run"]["id"], state["run"]["currentStep"]), ("r1", "snapshot"))
        self.assert_valid_state(state)

    def test_events_endpoint(self) -> None:
        server = self.serve()
        self.append_events(run_start(), event("step.start", step="snapshot", status="running"), event("step.end", step="snapshot", status="ok"))
        server.bridge.refresh()
        body = self.get_json("/api/flow/events")
        self.assertEqual([e["seq"] for e in body["events"]], [1, 2, 3])
        self.assertEqual(body["lastSeq"], 3)
        for ev in body["events"]:
            self.assertEqual(errors_of(flow_contract.validate_flow_event(ev)), [])
        self.assertEqual([e["seq"] for e in self.get_json("/api/flow/events?after=2")["events"]], [3])
        self.assertEqual(self.get_json("/api/flow/events?after=3")["events"], [])
        self.assertEqual(self.get_json("/api/flow/events?after=junk")["events"][0]["seq"], 1)

        generation = body["generation"]
        (self.root / "generated" / "flow" / "events.jsonl").unlink()
        self.append_events(event("step.start", step="sync", status="running"))
        server.bridge.refresh()
        again = self.get_json(f"/api/flow/events?after=3&gen={generation}")
        self.assertEqual([(e["seq"], e["step"]) for e in again["events"]], [(1, "sync")])
        self.assertGreater(again["generation"], generation)

    def read_stream(self, path: str = "/api/flow/stream", headers: dict[str, str] | None = None) -> tuple[http.client.HTTPConnection, Any]:
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        conn.request("GET", path, headers={"Host": f"127.0.0.1:{self.port}", "Accept": "text/event-stream", **(headers or {})})
        res = conn.getresponse()
        self.addCleanup(conn.close)
        self.assertEqual(res.status, 200)
        self.assertIn("text/event-stream", res.getheader("Content-Type"))
        return conn, res

    def next_message(self, res: Any, want: str | None = None) -> tuple[str, Any, str | None]:
        while True:
            name, data, event_id = "message", [], None
            while True:
                line = res.readline()
                if not line:
                    self.fail("stream closed")
                text = line.decode("utf-8").rstrip("\n")
                if text == "":
                    break
                if text.startswith("event:"):
                    name = text[6:].strip()
                elif text.startswith("data:"):
                    data.append(text[5:].strip())
                elif text.startswith("id:"):
                    event_id = text[3:].strip()
            if not data:
                continue
            if want is None or name == want:
                return name, json.loads("\n".join(data)), event_id

    def test_stream_sends_state_then_changes_and_events(self) -> None:
        self.use(FakeCluster("helm"))
        server = self.serve(poll_seconds=0.1, event_poll_seconds=0.05)
        self.append_events(run_start(flow="helm"))
        server.bridge.refresh()
        server.bridge.start()
        _conn, res = self.read_stream()

        name, state, _id = self.next_message(res)
        self.assertEqual(name, "state")
        self.assertEqual(state["flow"], "helm")
        self.assert_valid_state(state)

        self.append_events(event("step.start", flow="helm", step="snapshot", status="running"))
        name, ev, event_id = self.next_message(res, "flow")
        self.assertEqual((ev["type"], ev["step"], ev["seq"]), ("step.start", "snapshot", 2))
        self.assertEqual(event_id, "2")
        self.assertEqual(errors_of(flow_contract.validate_flow_event(ev)), [])

        deadline = time.monotonic() + 8
        while True:
            self.assertLess(time.monotonic(), deadline, "no state with the running step")
            _name, state, _id = self.next_message(res, "state")
            if (state.get("run") or {}).get("currentStep") == "snapshot":
                break

        cluster = FakeCluster("helm")
        cluster.begin_upgrade("8.19.26", restarted=[], terminating="es01-es-data-2")
        self.use(cluster)
        deadline = time.monotonic() + 8
        while True:
            self.assertLess(time.monotonic(), deadline, "no state with the upgrade")
            _name, state, _id = self.next_message(res, "state")
            if state["elasticsearch"] and state["elasticsearch"][0]["phase"] == "ApplyingChanges":
                break

    def test_stream_can_replay_events_after_a_sequence_number(self) -> None:
        server = self.serve(event_poll_seconds=0.05)
        self.append_events(run_start(), event("step.start", step="snapshot", status="running"), event("step.end", step="snapshot", status="ok"))
        server.bridge.refresh()
        server.bridge.start()
        _conn, res = self.read_stream("/api/flow/stream?after=1")
        self.assertEqual(self.next_message(res)[0], "state")
        self.assertEqual(self.next_message(res, "flow")[1]["seq"], 2)
        self.assertEqual(self.next_message(res, "flow")[1]["seq"], 3)

        _conn, res = self.read_stream(headers={"Last-Event-ID": "2"})
        self.assertEqual(self.next_message(res, "flow")[1]["seq"], 3)

    def test_non_local_host_and_origin_are_rejected(self) -> None:
        self.serve()
        for path in ("/api/flow/health", "/api/flow/state", "/api/flow/events", "/api/flow/stream", "/api/flow/replays", "/", "/api/flow/record"):
            status, _h, raw = self.request(path, headers={"Host": "evil.example"})
            self.assertEqual(status, 403, path)
            self.assertNotIn(b'"mode"', raw)
            status, _h, _raw = self.request(path, headers={"Host": f"127.0.0.1.evil.example:{self.port}"})
            self.assertEqual(status, 403, path)
            status, _h, _raw = self.request(path, headers={"Origin": "https://evil.example"})
            self.assertEqual(status, 403, path)

        status, _h, _raw = self.request("/api/flow/record/start", method="POST", body={}, headers={"Origin": "https://evil.example"})
        self.assertEqual(status, 403)
        status, _h, _raw = self.request("/api/flow/record/start", method="POST", body={}, headers={"Sec-Fetch-Site": "cross-site"})
        self.assertEqual(status, 403)
        status, _h, _raw = self.request("/api/flow/record/stop", method="POST", body={}, headers={"Host": "evil.example"})
        self.assertEqual(status, 403)
        self.assertFalse(self.get_json("/api/flow/record")["recording"])

    def test_local_names_are_accepted(self) -> None:
        self.serve().bridge.refresh()
        for host in (f"localhost:{self.port}", f"127.0.0.1:{self.port}", f"[::1]:{self.port}", "localhost"):
            status, _h, _raw = self.request("/api/flow/health", headers={"Host": host})
            self.assertEqual(status, 200, host)
        # The UI's dev server is another local origin; it may read.
        status, headers, _raw = self.request("/api/flow/state", headers={"Origin": "http://localhost:5173"})
        self.assertEqual(status, 200)
        self.assertEqual(headers.get("access-control-allow-origin"), "http://localhost:5173")
        status, headers, _raw = self.request("/api/flow/state")
        self.assertNotIn("access-control-allow-origin", headers)

        self.assertTrue(is_local_host_header("LOCALHOST:8098"))
        self.assertFalse(is_local_host_header("localhost.evil.example"))
        self.assertFalse(is_local_host_header(None))
        self.assertTrue(is_local_origin("http://127.0.0.1:8098"))
        self.assertFalse(is_local_origin("http://127.0.0.1.evil.example"))
        self.assertFalse(is_local_origin("null"))

    def test_unknown_api_paths_and_methods(self) -> None:
        self.serve()
        status, _h, raw = self.request("/api/flow/nope")
        self.assertEqual(status, 404)
        self.assertIn("error", json.loads(raw))
        status, _h, _raw = self.request("/api/flow/state", method="POST", body={})
        self.assertIn(status, (404, 405))
        status, _h, _raw = self.request("/api/flow/state", method="DELETE")
        self.assertIn(status, (405, 501))


class StaticTests(FlowTestCase):
    def test_explains_how_to_build_when_the_ui_is_missing(self) -> None:
        self.serve()
        for path in ("/", "/replay/demo"):
            status, headers, raw = self.request(path)
            self.assertEqual(status, 200)
            self.assertIn("text/html", headers["content-type"])
            self.assertIn(b"npm run build", raw)
            self.assertIn(b"make flow", raw)

    def test_serves_the_built_ui_with_spa_fallback(self) -> None:
        dist = self.root / "ui" / "flow" / "dist"
        (dist / "assets").mkdir(parents=True)
        (dist / "index.html").write_text("<!doctype html><title>Flow</title><div id=root></div>", encoding="utf-8")
        (dist / "assets" / "app-1a2b.js").write_text("console.log('flow')", encoding="utf-8")
        (self.root / "secret.txt").write_text("outside dist", encoding="utf-8")
        self.serve()

        status, headers, raw = self.request("/")
        self.assertEqual(status, 200)
        self.assertIn(b"<title>Flow</title>", raw)
        self.assertIn("text/html", headers["content-type"])

        status, headers, raw = self.request("/assets/app-1a2b.js")
        self.assertEqual(status, 200)
        self.assertIn("javascript", headers["content-type"])
        self.assertEqual(raw, b"console.log('flow')")

        # Client-side routes fall back to the app shell; missing files do not.
        status, _h, raw = self.request("/replay/some-run")
        self.assertEqual(status, 200)
        self.assertIn(b"<title>Flow</title>", raw)
        status, _h, _raw = self.request("/assets/missing.js")
        self.assertEqual(status, 404)

        for path in ("/../secret.txt", "/..%2f..%2f..%2fsecret.txt", "/assets/../../../secret.txt", "//etc/passwd"):
            status, _h, raw = self.request(path)
            self.assertNotIn(b"outside dist", raw, path)
            self.assertNotIn(b"root:", raw, path)


# ── Replays and recording ───────────────────────────────────────────────────


class ReplayTests(FlowTestCase):
    def replay(self, replay_id: str, recorded_at: str = "2026-12-20T18:00:00Z") -> dict[str, Any]:
        state = Bridge(self.config()).refresh()
        return {
            "v": 1,
            "meta": {
                "id": replay_id,
                "title": f"Replay {replay_id}",
                "flow": "helm",
                "kind": "upgrade",
                "source": "recorded",
                "recordedAt": recorded_at,
                "durationMs": 1000,
                "outcome": "ok",
            },
            "frames": [{"t": 0, "state": state}],
            "events": [],
        }

    def write_replay(self, name: str, doc: Any) -> Path:
        folder = self.root / "tools" / "flow" / "replays"
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / name
        path.write_text(doc if isinstance(doc, str) else json.dumps(doc), encoding="utf-8")
        return path

    def test_empty_listing(self) -> None:
        self.serve()
        self.assertEqual(self.get_json("/api/flow/replays"), {"replays": []})

    def test_listing_and_fetching(self) -> None:
        self.write_replay("older.json", self.replay("older", "2026-12-19T10:00:00Z"))
        self.write_replay("newer.json", self.replay("newer", "2026-12-20T10:00:00Z"))
        self.write_replay("broken.json", "{nope")
        self.write_replay("notes.txt", "not a replay")
        self.serve()

        listing = self.get_json("/api/flow/replays")["replays"]
        self.assertEqual([m["id"] for m in listing], ["newer", "older"])
        for meta in listing:
            report = flow_contract.Report()
            flow_contract.replay_meta(meta, "meta", report)
            self.assertEqual(errors_of(report), [])

        doc = self.get_json("/api/flow/replays/newer")
        self.assertEqual(doc["meta"]["id"], "newer")
        self.assertEqual(errors_of(flow_contract.validate_replay(doc)), [])

        for missing in ("/api/flow/replays/nope", "/api/flow/replays/broken", "/api/flow/replays/..%2F..%2Fsecret", "/api/flow/replays/a/b"):
            status, _h, _raw = self.request(missing)
            self.assertEqual(status, 404, missing)

    def test_record_over_http(self) -> None:
        self.use(FakeCluster("helm"))
        server = self.serve()
        bridge = server.bridge
        bridge.refresh()
        self.assertEqual(self.get_json("/api/flow/record"), {"recording": False})

        status, _h, raw = self.request("/api/flow/record/start", method="POST", body={"title": "Patch es01", "auto": False})
        self.assertEqual(status, 202, raw)
        self.assertTrue(self.get_json("/api/flow/record")["recording"])
        status, _h, _raw = self.request("/api/flow/record/start", method="POST", body={})
        self.assertEqual(status, 409)

        self.append_events(run_start(flow="helm"), event("step.start", flow="helm", step="snapshot", status="running"))
        bridge.refresh()
        bridge.refresh()  # nothing changed: no new frame
        cluster = FakeCluster("helm")
        cluster.begin_upgrade("8.19.26", restarted=[], terminating="es01-es-data-2")
        self.use(cluster)
        bridge.refresh()
        self.append_events(event("step.end", flow="helm", step="snapshot", status="ok"), event("run.end", flow="helm", status="ok"))
        cluster.finish_upgrade()
        self.use(cluster)
        bridge.refresh()

        status, _h, raw = self.request("/api/flow/record/stop", method="POST", body={})
        self.assertEqual(status, 200, raw)
        result = json.loads(raw)
        self.assertTrue(result["saved"])
        self.assertEqual(result["events"], 4)
        self.assertEqual(result["frames"], 4)
        path = Path(result["path"])
        self.assertEqual(path.parent, self.root / "tools" / "flow" / "replays")

        text = path.read_text(encoding="utf-8")
        self.assertNotIn(ES_PASSWORD, text)
        replay = json.loads(text)
        self.assertEqual(errors_of(flow_contract.validate_replay(replay)), [])
        meta = replay["meta"]
        self.assertEqual((meta["flow"], meta["kind"], meta["source"], meta["outcome"], meta["title"]), ("helm", "upgrade", "recorded", "ok", "Patch es01"))
        self.assertEqual((meta["from"], meta["to"]), ("8.19.5", "8.19.26"))
        phases = [f["state"]["elasticsearch"][0]["phase"] for f in replay["frames"]]
        self.assertEqual(phases, ["Ready", "Ready", "ApplyingChanges", "Ready"])
        self.assertEqual([e["type"] for e in replay["events"]], ["run.start", "step.start", "step.end", "run.end"])
        times = [f["t"] for f in replay["frames"]]
        self.assertEqual(times, sorted(times))

        listing = self.get_json("/api/flow/replays")["replays"]
        self.assertEqual([m["id"] for m in listing], [meta["id"]])
        self.assertEqual(self.get_json(f"/api/flow/replays/{meta['id']}")["meta"], meta)

        status, _h, raw = self.request("/api/flow/record/stop", method="POST", body={})
        self.assertEqual(status, 409, raw)

    def test_recording_started_mid_run_carries_the_plan(self) -> None:
        self.use(FakeCluster("helm"))
        bridge = Bridge(self.config())
        self.append_events(run_start(flow="helm"), event("step.start", flow="helm", step="snapshot", status="running"))
        bridge.refresh()
        bridge.record_start()
        self.append_events(event("step.end", flow="helm", step="snapshot", status="failed"), event("run.end", flow="helm", status="failed"))
        bridge.refresh()
        result = bridge.record_stop()
        replay = json.loads(Path(result["path"]).read_text(encoding="utf-8"))
        self.assertEqual([e["type"] for e in replay["events"]], ["run.start", "step.start", "step.end", "run.end"])
        self.assertEqual(replay["meta"]["outcome"], "failed")
        self.assertEqual(errors_of(flow_contract.validate_replay(replay)), [])

    def test_unchanged_frames_are_dropped(self) -> None:
        self.use(FakeCluster("helm"))
        bridge = Bridge(self.config())
        state = bridge.refresh()
        recorder = Recorder(ReplayStore(self.tmp / "replays"), lambda value: value, slow_interval=3600)
        recorder.start(state, [], auto_stop=False)
        for _ in range(5):
            later = json.loads(json.dumps(state))
            later["generatedAt"] = "2026-12-20T18:00:09Z"
            later["elasticsearch"][0]["docs"] = (later["elasticsearch"][0].get("docs") or 0) + 500
            recorder.on_state(later)
        changed = json.loads(json.dumps(state))
        changed["elasticsearch"][0]["health"] = "yellow"
        recorder.on_state(changed)
        result = recorder.stop(changed)
        self.assertEqual(result["frames"], 2)
        self.assertEqual(significant(state), significant(later))
        self.assertNotEqual(significant(state), significant(changed))

    def test_recording_stops_by_itself_after_the_run(self) -> None:
        self.use(FakeCluster("helm"))
        bridge = Bridge(self.config())
        bridge.recorder = Recorder(bridge.store, bridge.collector.redactor.deep, settle_seconds=0.0)
        bridge.refresh()
        bridge.record_start(title="Auto")
        self.append_events(run_start(flow="helm"))
        bridge.refresh()
        self.assertTrue(bridge.record_status()["recording"])
        self.append_events(event("run.end", flow="helm", status="rolled-back"))
        bridge.refresh()
        bridge.refresh()
        status = bridge.record_status()
        self.assertFalse(status["recording"])
        self.assertTrue(status["last"]["saved"])
        self.assertEqual(status["last"]["replay"]["outcome"], "rolled-back")

    def test_nothing_recorded_is_not_saved_as_idle_noise(self) -> None:
        bridge = Bridge(self.config())
        bridge.refresh()
        bridge.record_start()
        result = bridge.record_stop()
        # One idle frame and no events is still a valid, if dull, replay.
        if result["saved"]:
            replay = json.loads(Path(result["path"]).read_text(encoding="utf-8"))
            self.assertEqual(errors_of(flow_contract.validate_replay(replay)), [])
        else:
            self.assertTrue(result["reason"])

    def test_record_cli_talks_to_the_running_bridge(self) -> None:
        self.use(FakeCluster("helm"))
        server = self.serve()
        server.bridge.refresh()

        def cli(*args: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                [sys.executable, str(FLOW_DIR / "bridge.py"), "--port", str(self.port), "record", *args],
                capture_output=True,
                text=True,
                timeout=30,
            )

        started = cli("start", "--title", "From the CLI", "--id", "cli-run", "--no-auto")
        self.assertEqual(started.returncode, 0, started.stdout + started.stderr)
        self.assertIn("Recording started", started.stdout)
        self.assertIn('"recording": true', cli("status").stdout)
        again = cli("start")
        self.assertNotEqual(again.returncode, 0)

        self.append_events(run_start(flow="helm"), event("run.end", flow="helm", status="ok"))
        server.bridge.refresh()
        stopped = cli("stop")
        self.assertEqual(stopped.returncode, 0, stopped.stdout + stopped.stderr)
        self.assertIn("cli-run.json", stopped.stdout)
        saved = self.root / "tools" / "flow" / "replays" / "cli-run.json"
        self.assertTrue(saved.exists())
        check = subprocess.run([sys.executable, str(FLOW_DIR / "bridge.py"), "--validate", str(saved)], capture_output=True, text=True)
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)
        self.assertIn("valid Replay", check.stdout)

    def test_record_cli_without_a_bridge_says_so(self) -> None:
        done = subprocess.run(
            [sys.executable, str(FLOW_DIR / "bridge.py"), "--port", "1", "record", "status"], capture_output=True, text=True, timeout=30
        )
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("make flow", done.stdout + done.stderr)


class EceTests(FlowTestCase):
    def ece_server(self, ece: FakeEce | None = None) -> FakeEceServer:
        srv = FakeEceServer(ece or FakeEce())
        self.addCleanup(srv.close)
        return srv

    def ece_config(self, srv: FakeEceServer, **extra: str) -> Config:
        base = {
            "ECE_URL": srv.url,
            "ECE_USER": srv.user,
            "ECE_PASSWORD": srv.password,
        }
        base.update(extra)
        return self.config(**base)

    def assert_no_sentinels(self, *texts: str) -> None:
        import base64

        basic_tok = base64.b64encode(f"admin:{SENTINEL_ECE_PASSWORD}".encode("utf-8")).decode("ascii")
        for blob in texts:
            for secret in (SENTINEL_ECE_PASSWORD, SENTINEL_ELASTIC_PASSWORD, SENTINEL_API_KEY, basic_tok):
                self.assertNotIn(secret, blob)

    def test_ece_contract_shape_and_no_make_actor_rule(self) -> None:
        srv = self.ece_server(FakeEce.from_samples(REPO_ROOT / "docs" / "ece" / "samples", zone_count=3))
        state = Bridge(self.ece_config(srv)).refresh()
        self.assert_valid_state(state)
        self.assertEqual((state["mode"], state["flow"]), ("live", "ece"))
        self.assertTrue(state["detected"]["ece"])
        self.assertIsNone(state["cluster"])
        self.assertIsNone(state["helm"])
        self.assertEqual(state["errors"], [])
        self.assertEqual([c for c in self.tool_calls() if c and c[0] in ("kubectl", "helm")], [])
        self.assertTrue(all(method == "GET" for method, _ in srv.requests))

        ece = state["ece"]
        self.assertTrue(ece["deploymentName"].startswith("eck-flow-"))
        self.assertEqual(ece["currentVersion"], "8.19.5")
        self.assertEqual(ece["targetVersion"], "8.19.23")
        self.assertEqual(ece["hopKind"], "patch")
        self.assertEqual(ece["phase"], "per-zone-rolling")
        self.assertEqual(ece["planStatus"], "running")
        self.assertNotIn("traffic", ece)

        # No "make" actor is permitted anywhere on the ECE path.
        bad_plan = [{"id": "submit", "title": "Submit", "actor": "make"}]
        self.assertTrue(errors_of(flow_contract.validate_flow_event(run_start(flow="ece", plan=bad_plan))))
        bad_ev = event("step.start", flow="ece", step="submit", status="running", actor="make")
        self.assertTrue(errors_of(flow_contract.validate_flow_event(bad_ev)))

        # Non-eck-flow deployment names are rejected by the contract validator.
        broken = json.loads(json.dumps(state))
        broken["ece"]["deploymentName"] = "security-cluster"
        self.assertTrue(errors_of(flow_contract.validate_flow_state(broken)))

        # Live ECE state requires state.ece to be non-null.
        missing_ece = json.loads(json.dumps(state))
        missing_ece["ece"] = None
        self.assertTrue(errors_of(flow_contract.validate_flow_state(missing_ece)))

    def test_default_fake_has_only_observed_steps_and_no_snapshot_steps(self) -> None:
        fake = FakeEce(version="8.19.5", zone_count=3)
        for stage in ("submit", "plan-steps", "rolling", "verify"):
            fake.begin_upgrade("8.19.23", stage=stage)
            srv = self.ece_server(fake)
            state = Bridge(self.ece_config(srv, FLOW_PATH="ece")).refresh()
            self.assert_valid_state(state)
            step_ids = [s["id"] for s in state["ece"]["steps"]]
            self.assertTrue(all(s["known"] for s in state["ece"]["steps"]), step_ids)
            for banned in ("plan-validator", "detect-plan-strategy", "snapshot-before-change", "suspend-snapshotting"):
                self.assertNotIn(banned, step_ids)
            self.assertFalse(any("snapshot" in sid for sid in step_ids), step_ids)

    def test_unknown_step_ids_render_with_safe_fallback_label(self) -> None:
        fake = FakeEce(version="8.19.5", zone_count=2, mode="unknown-steps")
        fake.begin_upgrade("8.19.23", stage="rolling")
        srv = self.ece_server(fake)
        state = Bridge(self.ece_config(srv, FLOW_PATH="ece")).refresh()
        self.assert_valid_state(state)
        by_id = {s["id"]: s for s in state["ece"]["steps"] if s["resource"] == "elasticsearch"}
        self.assertIn("custom-allocator-quiesce", by_id)
        self.assertFalse(by_id["custom-allocator-quiesce"]["known"])
        self.assertEqual(by_id["custom-allocator-quiesce"]["label"], "Custom allocator quiesce")
        self.assertEqual(by_id["custom-allocator-quiesce"]["status"], "ok")

        self.assertIn("future_vendor_hook.v2", by_id)
        self.assertFalse(by_id["future_vendor_hook.v2"]["known"])
        self.assertEqual(by_id["future_vendor_hook.v2"]["label"], "Future vendor hook v2")
        self.assertEqual(by_id["future_vendor_hook.v2"]["status"], "running")

        self.assertIn("snapshot-before-change", by_id)
        self.assertFalse(by_id["snapshot-before-change"]["known"])

        # Known steps in the same attempt still carry known=True and friendly labels.
        self.assertTrue(by_id["rolling-upgrade"]["known"])
        self.assertEqual(by_id["rolling-upgrade"]["label"], "Roll instances zone by zone")

    def test_hop_kind_classification_patch_minor_major(self) -> None:
        self.assertEqual(classify_hop("8.19.5", "8.19.23"), "patch")
        self.assertEqual(classify_hop("9.4.9", "9.5.8"), "minor")
        self.assertEqual(classify_hop("8.18.2", "8.19.5"), "minor")
        self.assertEqual(classify_hop("8.19.23", "9.4.9"), "major")
        self.assertIsNone(classify_hop("8.19.23", "8.19.23"))
        self.assertIsNone(classify_hop(None, "8.19.23"))

        for start_v, target_v, expected in (
            ("8.19.5", "8.19.23", "patch"),
            ("9.4.9", "9.5.8", "minor"),
            ("8.19.23", "9.4.9", "major"),
        ):
            with self.subTest(hop=f"{start_v}->{target_v}"):
                fake = FakeEce(version=start_v, zone_count=2)
                fake.begin_upgrade(target_v, stage="plan-steps")
                srv = self.ece_server(fake)
                state = Bridge(self.ece_config(srv, FLOW_PATH="ece")).refresh()
                self.assert_valid_state(state)
                self.assertEqual(state["ece"]["hopKind"], expected)
                self.assertEqual(state["ece"]["currentVersion"], start_v)
                self.assertEqual(state["ece"]["targetVersion"], target_v)

                fake.finish_upgrade()
                settled = Bridge(self.ece_config(srv, FLOW_PATH="ece")).refresh()
                self.assert_valid_state(settled)
                self.assertEqual(settled["ece"]["currentVersion"], target_v)
                self.assertIsNone(settled["ece"]["targetVersion"])
                self.assertEqual(settled["ece"]["previousVersion"], start_v)
                self.assertEqual(settled["ece"]["hopKind"], expected)
                self.assertEqual(settled["ece"]["phase"], "done")

    def test_zone_counts_one_two_three(self) -> None:
        for zc in (1, 2, 3):
            with self.subTest(zones=zc):
                fake = FakeEce(version="8.19.23", zone_count=zc)
                srv = self.ece_server(fake)
                state = Bridge(self.ece_config(srv, FLOW_PATH="ece")).refresh()
                self.assert_valid_state(state)
                ece = state["ece"]
                self.assertEqual(ece["zoneCount"], zc)
                self.assertEqual([z["zone"] for z in ece["zones"]], [f"zone-{i}" for i in range(1, zc + 1)])
                self.assertTrue(all(z["healthy"] for z in ece["zones"]))
                es_insts = ece["elasticsearch"]["instances"]
                self.assertEqual(len(es_insts), zc)
                self.assertTrue(all(i["running"] and i["healthy"] and i["version"] == "8.19.23" for i in es_insts))
                self.assertEqual(sum(1 for i in es_insts if i.get("isMaster")), 1)
                expected_kb = 2 if zc >= 3 else 1
                self.assertEqual(len(ece["kibana"]["instances"]), expected_kb)

    def test_failed_plan_and_rollback_keep_previous_version(self) -> None:
        # 1. Pending plan fails before rollback/cancellation: live instances stay on 8.19.23.
        fake = FakeEce(version="8.19.23", zone_count=3)
        fake.fail_upgrade(
            "9.4.9",
            failed_step="rolling-upgrade",
            error_message="unknown setting [this.setting.does.not.exist]",
            rolled_back=False,
        )
        srv = self.ece_server(fake)
        state = Bridge(self.ece_config(srv, FLOW_PATH="ece")).refresh()
        self.assert_valid_state(state)
        ece = state["ece"]
        self.assertEqual(ece["phase"], "failed")
        self.assertEqual(ece["planStatus"], "failed")
        self.assertEqual(ece["currentVersion"], "8.19.23")
        self.assertEqual(ece["targetVersion"], "9.4.9")
        self.assertEqual(ece["hopKind"], "major")
        self.assertTrue(ece["stayedOnPreviousVersion"])
        self.assertIsNotNone(ece["failedAttempt"])
        self.assertFalse(ece["failedAttempt"]["rolledBack"])
        self.assertTrue(ece["failedAttempt"]["stayedOnPreviousVersion"])
        self.assertEqual(ece["failedAttempt"]["previousVersion"], "8.19.23")
        self.assertIn("unknown setting", ece["failedAttempt"]["error"])

        # 2. Failed attempt rolls back candidate instances (`rollback-clean-up` + `plan-completed` error).
        fake_rb = FakeEce(version="8.19.23", zone_count=3)
        fake_rb.fail_upgrade("9.4.9", rolled_back=True)
        srv_rb = self.ece_server(fake_rb)
        rolled = Bridge(self.ece_config(srv_rb, FLOW_PATH="ece")).refresh()
        self.assert_valid_state(rolled)
        ece_rb = rolled["ece"]
        self.assertEqual(ece_rb["phase"], "failed")
        self.assertEqual(ece_rb["planStatus"], "rolled-back")
        self.assertEqual(ece_rb["currentVersion"], "8.19.23")
        self.assertEqual(ece_rb["targetVersion"], "9.4.9")
        self.assertTrue(ece_rb["stayedOnPreviousVersion"])
        self.assertTrue(ece_rb["failedAttempt"]["rolledBack"])
        self.assertEqual(ece_rb["failedAttempt"]["failedStepId"], "rolling-upgrade")
        self.assertTrue(ece_rb["elasticsearch"]["healthy"])
        self.assertEqual(ece_rb["history"][-1]["status"], "rolled-back")

    def test_degraded_api_errors_never_leak_sentinel_credentials(self) -> None:
        import io

        state_dir = self.root / "generated" / "ece"
        state_dir.mkdir(parents=True, exist_ok=True)
        (state_dir / "elastic_password").write_text(SENTINEL_ELASTIC_PASSWORD + "\n", encoding="utf-8")

        srv = self.ece_server(FakeEce(inject_secret_fields=True))

        # First verify healthy state scrubs injected payload credentials & URL userinfo.
        ok_state = Bridge(self.ece_config(srv, FLOW_PATH="ece")).refresh()
        self.assert_valid_state(ok_state)
        self.assert_no_sentinels(json.dumps(ok_state))
        self.assertEqual(
            ok_state["ece"]["elasticsearch"]["endpoint"],
            "https://99b60f4c92434ac28a800da8daf90326.ece.example.invalid:9243",
        )

        # Case A: HTTP 401 with server echoing auth header & password in error payload.
        stderr_buf = io.StringIO()
        with mock.patch("sys.stderr", stderr_buf):
            bad_auth_cfg = self.config(
                FLOW_PATH="ece",
                ECE_URL=f"http://admin:{SENTINEL_ECE_PASSWORD}@127.0.0.1:{srv._server.server_address[1]}",
                ECE_USER="admin",
                ECE_PASSWORD="wrong-" + SENTINEL_ECE_PASSWORD,
            )
            bad_auth = Bridge(bad_auth_cfg).refresh()
        self.assert_valid_state(bad_auth)
        self.assertTrue(bad_auth["ece"]["degraded"])
        self.assertIn("HTTP 401", bad_auth["ece"]["error"])
        self.assertTrue(any("HTTP 401" in e for e in bad_auth["errors"]))
        self.assert_no_sentinels(json.dumps(bad_auth), stderr_buf.getvalue())
        self.assertNotIn("wrong-" + SENTINEL_ECE_PASSWORD, json.dumps(bad_auth))

        # Case B: HTTP 500 echoing admin:password in JSON error body.
        srv.fail_status = 500
        with mock.patch("sys.stderr", stderr_buf):
            err_500 = Bridge(self.ece_config(srv, FLOW_PATH="ece")).refresh()
        self.assert_valid_state(err_500)
        self.assertTrue(err_500["ece"]["degraded"])
        self.assertIn("HTTP 500", err_500["ece"]["error"])
        self.assert_no_sentinels(json.dumps(err_500), stderr_buf.getvalue())

        # Case C: Unreadable JSON body.
        srv.fail_status = None
        srv.raw_body_override = f"not-json password={SENTINEL_ECE_PASSWORD}".encode("utf-8")
        bad_json = Bridge(self.ece_config(srv, FLOW_PATH="ece")).refresh()
        self.assert_valid_state(bad_json)
        self.assertTrue(bad_json["ece"]["degraded"])
        self.assertIn("unreadable JSON", bad_json["ece"]["error"])
        self.assert_no_sentinels(json.dumps(bad_json))

        # Case D: Connection refused on closed port in auto mode -> idle with degraded ece & scrubbed error.
        dead_port = srv._server.server_address[1]
        srv.close()
        dead_state = Bridge(
            self.config(
                ECE_URL=f"http://admin:{SENTINEL_ECE_PASSWORD}@127.0.0.1:{dead_port}",
                ECE_USER="admin",
                ECE_PASSWORD=SENTINEL_ECE_PASSWORD,
            )
        ).refresh()
        self.assert_valid_state(dead_state)
        self.assertEqual(dead_state["mode"], "idle")
        self.assertTrue(dead_state["ece"]["degraded"])
        self.assertTrue(dead_state["errors"])
        self.assert_no_sentinels(json.dumps(dead_state))

    def test_deployment_filtering_selector_and_optional_traffic(self) -> None:
        older = FakeEce(
            deployment_id="11111111111144448888000000000001",
            deployment_name="eck-flow-older",
            version="8.19.5",
            zone_count=1,
            created_at="2026-12-21T19:00:00.000Z",
        )
        stopped_newer = FakeEce(
            deployment_id="22222222222244448888000000000002",
            deployment_name="eck-flow-stopped",
            version="8.19.23",
            zone_count=1,
            created_at="2026-12-21T23:00:00.000Z",
        )
        stopped_newer.status = "stopped"
        active_newest = FakeEce(
            deployment_id="33333333333344448888000000000003",
            deployment_name="eck-flow-active",
            version="8.19.23",
            zone_count=2,
            created_at="2026-12-21T22:00:00.000Z",
        )
        active_newest.extra_deployments = [older.deployment_json(), stopped_newer.deployment_json()]
        srv = self.ece_server(active_newest)

        # Default picks newest active eck-flow-* (skipping stopped and platform deployments).
        state = Bridge(self.ece_config(srv)).refresh()
        self.assertEqual(state["ece"]["deploymentName"], "eck-flow-active")
        self.assertNotIn("traffic", state["ece"])

        # Explicit FLOW_ECE_DEPLOYMENT selects another eck-flow-* deployment.
        picked = Bridge(self.ece_config(srv, FLOW_ECE_DEPLOYMENT="eck-flow-older")).refresh()
        self.assertEqual(picked["ece"]["deploymentName"], "eck-flow-older")

        # Requesting a platform deployment is ignored (never returned).
        plat = Bridge(self.ece_config(srv, FLOW_PATH="ece", FLOW_ECE_DEPLOYMENT="security-cluster")).refresh()
        self.assert_valid_state(plat)
        self.assertIsNone(plat["ece"]["deploymentName"])

        # Optional traffic files appear in state.ece.traffic when present.
        write_ece_traffic(
            self.root / "generated" / "ece",
            mode="peak",
            reads_ok=310,
            reads_err=2,
            writes_ok=940,
            writes_err=1,
            failed_windows=[1797891000.0, 1797891001.0],
        )
        with_traffic = Bridge(self.ece_config(srv)).refresh()
        self.assert_valid_state(with_traffic)
        tr = with_traffic["ece"]["traffic"]
        self.assertEqual((tr["mode"], tr["readsOk"], tr["readsErr"], tr["writesOk"], tr["writesErr"]), ("peak", 310, 2, 940, 1))
        self.assertEqual(tr["failedWindows"], 2)
        self.assertEqual(tr["failedWindow"]["seconds"], 2)

    def test_ece_fake_cli_and_recorder(self) -> None:
        res = subprocess.run(
            [sys.executable, str(FLOW_DIR / "bridge.py"), "--repo-root", str(self.root), "--flow", "ece", "--once"],
            env={**os.environ, "FLOW_ECE_FAKE": "patch"},
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        doc = json.loads(res.stdout)
        self.assert_valid_state(doc)
        self.assertEqual(doc["flow"], "ece")
        self.assertEqual(doc["ece"]["zoneCount"], 3)
        self.assertEqual(doc["ece"]["source"], "synthetic (fake ECE)")

        # Recording against FakeEceServer (the live HTTP path) produces source='recorded'
        # and origin='live ECE (<YYYY-MM-DD>)'; recording with FLOW_ECE_FAKE produces source='synthetic'.
        fake = FakeEce(version="8.19.5", zone_count=3, inject_secret_fields=True)
        srv = self.ece_server(fake)
        bridge = Bridge(self.ece_config(srv, FLOW_PATH="ece"))
        bridge.refresh()
        bridge.record_start(title="Live ECE chain", replay_id="ece-rec-test", auto_stop=False)
        fake.begin_upgrade("8.19.23", stage="rolling", upgraded_zones=1)
        bridge.refresh()
        fake.finish_upgrade()
        bridge.refresh()
        fake.begin_upgrade("9.4.9", stage="rolling", upgraded_zones=2)
        bridge.refresh()
        fake.finish_upgrade()
        bridge.refresh()
        saved = bridge.record_stop()
        self.assertTrue(saved["saved"])
        replay_path = Path(saved["path"])
        kind, rep = flow_contract.validate_file(replay_path)
        self.assertEqual((kind, rep.errors, rep.warnings), ("replay", [], []))
        raw_replay = replay_path.read_text(encoding="utf-8")
        self.assert_no_sentinels(raw_replay)
        meta = json.loads(raw_replay)["meta"]
        self.assertEqual(meta["source"], "recorded")
        self.assertTrue(meta["origin"].startswith("live ECE ("), meta)
        self.assertEqual((meta["from"], meta["to"], meta["kind"]), ("8.19.5", "9.4.9", "upgrade"))

        # End-to-end verification of `flow.sh record-ece --cmd ...` against FakeEceServer.
        free_sock_port = self._free_port()
        mutator = self.tmp / "mutate_ece.py"
        ctrl_file = self.tmp / "step.txt"
        # Drive FakeEce transitions while flow.sh record-ece runs --cmd in a subprocess.
        def watcher() -> None:
            while not ctrl_file.exists():
                time.sleep(0.05)
            fake.begin_upgrade("8.19.23", stage="rolling", upgraded_zones=1)
            time.sleep(0.3)
            fake.finish_upgrade()

        fake = FakeEce(version="8.19.5", zone_count=3, inject_secret_fields=False)
        srv2 = self.ece_server(fake)
        t = threading.Thread(target=watcher, daemon=True)
        t.start()
        mutator.write_text(
            f"from pathlib import Path; import time\nPath({str(ctrl_file)!r}).write_text('go')\ntime.sleep(3.2)\n",
            encoding="utf-8",
        )
        replays_out = self.root / "tools" / "flow" / "replays"
        env_sub = {
            **os.environ,
            "FLOW_REPO_ROOT": str(self.root),
            "FLOW_REPLAYS_DIR": str(replays_out),
            "FLOW_PORT": str(free_sock_port),
            "FLOW_PATH": "ece",
            "FLOW_SKIP_UI_BUILD": "1",
            "FLOW_RECORD_SETTLE": "1",
            "ECE_URL": srv2.url,
            "ECE_USER": srv2.user,
            "ECE_PASSWORD": srv2.password,
        }
        try:
            rec_proc = subprocess.run(
                [
                    "/bin/bash",
                    str(FLOW_DIR / "flow.sh"),
                    "record-ece",
                    "--id",
                    "e2e-record-ece-check",
                    "--title",
                    "Verify record-ece",
                    "--cmd",
                    f"{sys.executable} {mutator}",
                ],
                env=env_sub,
                capture_output=True,
                text=True,
                timeout=40,
            )
            self.assertEqual(rec_proc.returncode, 0, rec_proc.stdout + rec_proc.stderr)
            out_file = replays_out / "e2e-record-ece-check.json"
            self.assertTrue(out_file.is_file(), rec_proc.stdout + rec_proc.stderr)
            k2, r2 = flow_contract.validate_file(out_file)
            self.assertEqual((k2, r2.errors, r2.warnings), ("replay", [], []))
            rec_doc = json.loads(out_file.read_text(encoding="utf-8"))
            self.assertEqual(rec_doc["meta"]["source"], "recorded")
            self.assertTrue(rec_doc["meta"]["origin"].startswith("live ECE ("))
            self.assertEqual((rec_doc["meta"]["from"], rec_doc["meta"]["to"]), ("8.19.5", "8.19.23"))
        finally:
            subprocess.run(
                ["/bin/bash", str(FLOW_DIR / "flow.sh"), "stop"],
                env=env_sub,
                capture_output=True,
                timeout=15,
            )

    @staticmethod
    def _free_port() -> int:
        import socket

        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            s.bind(("127.0.0.1", 0))
            return int(s.getsockname()[1])


class ModuleTests(unittest.TestCase):
    def test_bridge_uses_only_the_standard_library(self) -> None:
        allowed = set(sys.stdlib_module_names) | {
            "bridge",
            "ece_collect",
            "fake_cluster",
            "fake_ece",
            "flow_collect",
            "flow_contract",
            "flow_record",
            "flow_runs",
        }
        for path in sorted(FLOW_DIR.glob("*.py")):
            for line in path.read_text(encoding="utf-8").splitlines():
                parts = line.split()
                if len(parts) >= 2 and parts[0] in ("import", "from") and not line.startswith((" ", "\t")):
                    module = parts[1].split(".")[0].rstrip(",")
                    self.assertIn(module, allowed, f"{path.name}: {line}")

    def test_default_port_is_not_the_console_port(self) -> None:
        self.assertEqual(bridge_mod.DEFAULT_PORT, 8098)


if __name__ == "__main__":
    unittest.main()
