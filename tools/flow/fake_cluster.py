"""Test double for a flow cluster (used by test_bridge.py, never by the bridge).

Builds Kubernetes-, Helm-, Elasticsearch- and Kibana-shaped JSON for either
flow, writes it where the fake `kubectl`, `k3d` and `helm` executables look,
and serves the ingress side (Elasticsearch, Kibana, the demo app) from a local
HTTP server. The shapes follow what ECK 3.x, Argo CD 2.14, Helm 3 and
Elasticsearch 8.19/9.x return; docs/samples/ holds the real captures the Argo
CD application below was trimmed from.
"""

from __future__ import annotations

import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import stat
import sys
import threading
from typing import Any
from urllib.parse import urlparse

ES_PASSWORD = "Fak3-Elastic-Passw0rd-9x7Q"
HOST_SUFFIX = "127-0-0-1.sslip.io"

FAKE_TOOL = r'''#!%(python)s -IS
"""Fake %(tool)s for the flow bridge tests: read-only verbs answered from files."""
import json, os, sys, time

root = os.environ.get("FAKE_DIR", "")
args = sys.argv[1:]
log = os.environ.get("FAKE_LOG")
if log:
    with open(log, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(["%(tool)s"] + args) + "\n")


def emit(path, missing):
    if os.path.isfile(path):
        sys.stdout.write(open(path, encoding="utf-8").read())
        sys.exit(0)
    sys.stderr.write(missing + "\n")
    sys.exit(1)


def option(name, default=None):
    for i, arg in enumerate(args):
        if arg == name and i + 1 < len(args):
            return args[i + 1]
        if arg.startswith(name + "="):
            return arg.split("=", 1)[1]
    return default


tool = "%(tool)s"
if tool == "k3d":
    if args[:2] != ["cluster", "list"]:
        sys.stderr.write("fake k3d: only 'cluster list' is allowed\n")
        sys.exit(2)
    emit(os.path.join(root, "k3d.json"), "fake k3d: no cluster list")

if tool == "helm":
    version = os.environ.get("FAKE_HELM_VERSION", "v3.17.3+ge4da497")
    if args[:1] == ["version"]:
        print(version)
        sys.exit(0)
    ctx = option("--kube-context", "")
    if version.startswith("v4") and "-a" in args:
        # Helm 4 dropped the flag (it lists pending releases anyway).
        sys.stderr.write("Error: unknown shorthand flag: 'a' in -a\n")
        sys.exit(1)
    if args[:1] == ["list"]:
        emit(os.path.join(root, ctx, "helm.list.json"), "Error: Kubernetes cluster unreachable")
    if args[:1] == ["history"]:
        emit(os.path.join(root, ctx, "helm.history.%%s.json" %% args[1]), "Error: release: not found")
    sys.stderr.write("fake helm: verb not allowed: %%s\n" %% " ".join(args[:1]))
    sys.exit(2)

# kubectl
ctx = option("--context")
if not ctx:
    sys.stderr.write("fake kubectl: refusing to run without --context\n")
    sys.exit(2)
rest = [a for a in args if not a.startswith("--context") and a != ctx and not a.startswith("--request-timeout")]
if not rest or rest[0] != "get":
    sys.stderr.write("fake kubectl: verb not allowed: %%s\n" %% " ".join(rest[:1]))
    sys.exit(2)
base = os.path.join(root, ctx)
delay = os.path.join(base, "delay")
if os.path.isfile(delay):
    time.sleep(float(open(delay).read().strip() or 0))
if not os.path.isdir(base):
    sys.stderr.write('error: context "%%s" does not exist\n' %% ctx)
    sys.exit(1)
if os.path.isfile(os.path.join(base, "down")):
    sys.stderr.write("The connection to the server 0.0.0.0:6443 was refused - did you specify the right host or port?\n")
    sys.exit(1)
rest = rest[1:]
if any(a.startswith("--raw") for a in rest):
    print("ok")
    sys.exit(0)
namespace, names = "_all", []
i = 0
while i < len(rest):
    arg = rest[i]
    if arg == "-n":
        namespace = rest[i + 1]
        i += 2
    elif arg == "-o":
        i += 2
    elif arg == "-A":
        i += 1
    else:
        names.append(arg)
        i += 1
key = ".".join([namespace] + names).replace(",", "+")
emit(
    os.path.join(base, key + ".json"),
    'Error from server (NotFound): %%s not found' %% " ".join(names),
)
'''


def install_fake_tools(bin_dir: Path) -> None:
    """Write fake kubectl, k3d and helm executables into bin_dir."""
    bin_dir.mkdir(parents=True, exist_ok=True)
    for tool in ("kubectl", "k3d", "helm"):
        path = bin_dir / tool
        path.write_text(FAKE_TOOL % {"python": sys.executable, "tool": tool}, encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def install_decoy_helm(bin_dir: Path) -> None:
    """Something else that happens to be called `helm` (as on the demo machine)."""
    bin_dir.mkdir(parents=True, exist_ok=True)
    path = bin_dir / "helm"
    path.write_text("#!/bin/sh\necho 'helm: a ship steering simulator, version 0.4'\n", encoding="utf-8")
    path.chmod(0o755)


# ── Kubernetes object builders ──────────────────────────────────────────────


def k8s_list(items: list[dict[str, Any]]) -> dict[str, Any]:
    return {"apiVersion": "v1", "kind": "List", "metadata": {"resourceVersion": ""}, "items": items}


def node(name: str, server: bool) -> dict[str, Any]:
    labels = {"kubernetes.io/hostname": name, "node.kubernetes.io/instance-type": "k3s"}
    if server:
        labels["node-role.kubernetes.io/control-plane"] = "true"
        labels["node-role.kubernetes.io/master"] = "true"
    return {
        "apiVersion": "v1",
        "kind": "Node",
        "metadata": {"name": name, "labels": labels},
        "status": {
            "conditions": [
                {"type": "MemoryPressure", "status": "False", "reason": "KubeletHasSufficientMemory"},
                {"type": "Ready", "status": "True", "reason": "KubeletReady"},
            ],
            "nodeInfo": {"kubeletVersion": "v1.31.5+k3s1"},
        },
    }


def pod(
    name: str,
    namespace: str,
    image: str,
    container: str,
    labels: dict[str, str],
    *,
    k8s_node: str = "server-0",
    phase: str = "Running",
    ready: bool = True,
    waiting: str | None = None,
    restarts: int = 0,
    deleting: bool = False,
    scheduled: bool = True,
    started: str = "2026-12-20T17:02:11Z",
) -> dict[str, Any]:
    state: dict[str, Any]
    if waiting:
        state = {"waiting": {"reason": waiting, "message": f"Back-off pulling image {image}"}}
    elif phase == "Running":
        state = {"running": {"startedAt": started}}
    else:
        state = {"waiting": {"reason": "ContainerCreating"}}
    meta: dict[str, Any] = {
        "name": name,
        "namespace": namespace,
        "labels": labels,
        "creationTimestamp": started,
    }
    if deleting:
        meta["deletionTimestamp"] = "2026-12-20T18:10:00Z"
        meta["deletionGracePeriodSeconds"] = 180
    status: dict[str, Any] = {
        "phase": phase,
        "conditions": [
            {"type": "PodScheduled", "status": "True" if scheduled else "False", **({} if scheduled else {"reason": "Unschedulable"})},
            {"type": "Ready", "status": "True" if ready else "False"},
        ],
    }
    if scheduled:
        status["startTime"] = started
        status["containerStatuses"] = [
            {
                "name": container,
                "image": image,
                "ready": ready,
                "restartCount": restarts,
                "state": state,
            }
        ]
    return {
        "apiVersion": "v1",
        "kind": "Pod",
        "metadata": meta,
        "spec": {
            "nodeName": k8s_node if scheduled else None,
            "containers": [{"name": container, "image": image}],
        },
        "status": status,
    }


def event(
    namespace: str,
    kind: str,
    name: str,
    reason: str,
    message: str,
    ts: str,
    etype: str = "Normal",
    component: str = "kubelet",
) -> dict[str, Any]:
    return {
        "apiVersion": "v1",
        "kind": "Event",
        "metadata": {"name": f"{name}.{abs(hash((reason, ts))) % 10**12:x}", "namespace": namespace},
        "involvedObject": {"kind": kind, "name": name, "namespace": namespace},
        "reason": reason,
        "message": message,
        "type": etype,
        "firstTimestamp": ts,
        "lastTimestamp": ts,
        "count": 1,
        "source": {"component": component},
    }


class FakeCluster:
    """One flow's cluster at a chosen moment. Mutate, then `write()` again."""

    def __init__(self, flow: str, version: str = "8.19.5") -> None:
        self.flow = flow
        self.cluster = {"gitops": "eck-gitops", "kubectl": "eck-kubectl"}.get(flow, "eck-helm")
        self.context = f"k3d-{self.cluster}"
        self.version = version
        self.spec_version = version
        self.kb_version = version
        self.phase = "Ready"
        self.health = "green"
        self.generation = 1
        self.observed_generation = 1
        self.upgrade_nodes: list[dict[str, str]] = []
        self.traffic = "peak"
        self.events: list[dict[str, Any]] = []
        self.operator_ready = True
        self.snapshot_count = 3
        self.argocd_phase = "Succeeded"
        self.argocd_revision = "main"
        # pod name -> overrides for pod()
        self.pod_overrides: dict[str, dict[str, Any]] = {}
        if flow == "gitops":
            self.node_sets = {"es01": [("default", 3, ["master", "data", "ingest"])], "es02": [("default", 2, ["master", "data", "ingest"])]}
        else:
            self.node_sets = {"es01": [("master", 3, ["master"]), ("data", 3, ["data", "ingest"])]}
        self.node_versions: dict[str, str] = {p: version for p in self.es_pod_names()}
        self.events.append(
            event("elastic-stack", "Pod", "es01-es-%s-0" % self.node_sets["es01"][0][0], "Started", "Started container elasticsearch", "2026-12-20T17:02:40Z")
        )
        # A leaked credential must never reach FlowState or a replay.
        self.events.append(
            event(
                "elastic-stack",
                "Job",
                "demo-seed",
                "Failed",
                f"curl -u elastic:{ES_PASSWORD} https://es01-es-http:9200 failed: password={ES_PASSWORD}",
                "2026-12-20T17:05:00Z",
                "Warning",
                "job-controller",
            )
        )

    # ── names ──────────────────────────────────────────────────────────────

    def es_pod_names(self, es_name: str | None = None) -> list[str]:
        names = []
        for es, sets in self.node_sets.items():
            if es_name and es != es_name:
                continue
            for set_name, count, _roles in sets:
                names += [f"{es}-es-{set_name}-{i}" for i in range(count)]
        return names

    def k8s_nodes(self) -> list[str]:
        return [f"k3d-{self.cluster}-server-0", f"k3d-{self.cluster}-agent-0", f"k3d-{self.cluster}-agent-1"]

    def host(self, name: str) -> str:
        return f"{name}.{HOST_SUFFIX}"

    # ── scenarios ──────────────────────────────────────────────────────────

    def begin_upgrade(self, target: str, *, restarted: list[str], terminating: str | None = None) -> None:
        """Mid-roll: spec moved to `target`, some pods already restarted on it."""
        self.spec_version = target
        self.phase = "ApplyingChanges"
        self.health = "yellow"
        self.generation += 1
        self.observed_generation = self.generation
        for name in restarted:
            self.node_versions[name] = target
        waiting = [n for n in self.es_pod_names("es01") if n not in restarted and n != terminating]
        self.upgrade_nodes = [
            {
                "name": n,
                "status": "PENDING",
                "message": "Cannot restart node because of failed predicate",
                "predicate": "only_restart_healthy_node_if_green_or_yellow",
            }
            for n in waiting
        ]
        if terminating:
            self.pod_overrides[terminating] = {"deleting": True, "ready": False}
            self.upgrade_nodes.insert(0, {"name": terminating, "status": "DELETED"})
            self.events.append(
                event("elastic-stack", "Pod", terminating, "Killing", "Stopping container elasticsearch", "2026-12-20T18:10:00Z")
            )

    def finish_upgrade(self) -> None:
        self.version = self.spec_version
        self.kb_version = self.spec_version
        self.phase, self.health = "Ready", "green"
        self.upgrade_nodes = []
        self.pod_overrides = {}
        self.node_versions = {p: self.version for p in self.es_pod_names()}

    # ── documents ──────────────────────────────────────────────────────────

    def _es_pods(self) -> list[dict[str, Any]]:
        pods = []
        agents = self.k8s_nodes()
        for es, sets in self.node_sets.items():
            for set_name, count, roles in sets:
                for i in range(count):
                    name = f"{es}-es-{set_name}-{i}"
                    version = self.node_versions[name]
                    labels = {
                        "common.k8s.elastic.co/type": "elasticsearch",
                        "elasticsearch.k8s.elastic.co/cluster-name": es,
                        "elasticsearch.k8s.elastic.co/statefulset-name": f"{es}-es-{set_name}",
                        "elasticsearch.k8s.elastic.co/version": version,
                        "statefulset.kubernetes.io/pod-name": name,
                    }
                    for role in ("master", "data", "ingest", "ml", "transform"):
                        labels[f"elasticsearch.k8s.elastic.co/node-{role}"] = "true" if role in roles else "false"
                    pods.append(
                        pod(
                            name,
                            "elastic-stack",
                            f"docker.elastic.co/elasticsearch/elasticsearch:{version}",
                            "elasticsearch",
                            labels,
                            k8s_node=agents[i % len(agents)],
                            **self.pod_overrides.get(name, {}),
                        )
                    )
        return pods

    def _kibana_pod(self) -> dict[str, Any]:
        name = "kb01-kb-7c9d8b6f5d-x2x4q"
        return pod(
            name,
            "elastic-stack",
            f"docker.elastic.co/kibana/kibana:{self.kb_version}",
            "kibana",
            {"common.k8s.elastic.co/type": "kibana", "kibana.k8s.elastic.co/name": "kb01"},
            k8s_node=self.k8s_nodes()[1],
            **self.pod_overrides.get(name, {}),
        )

    def _statefulsets(self) -> list[dict[str, Any]]:
        out = []
        for es, sets in self.node_sets.items():
            for set_name, count, _roles in sets:
                out.append(
                    {
                        "apiVersion": "apps/v1",
                        "kind": "StatefulSet",
                        "metadata": {
                            "name": f"{es}-es-{set_name}",
                            "namespace": "elastic-stack",
                            "labels": {"elasticsearch.k8s.elastic.co/cluster-name": es},
                        },
                        "spec": {"replicas": count, "updateStrategy": {"type": "OnDelete"}},
                        "status": {"replicas": count, "readyReplicas": count, "updatedReplicas": count},
                    }
                )
        return out

    def _es_crs(self) -> list[dict[str, Any]]:
        out = []
        for es, sets in self.node_sets.items():
            primary = es == "es01"
            total = sum(count for _n, count, _r in sets)
            out.append(
                {
                    "apiVersion": "elasticsearch.k8s.elastic.co/v1",
                    "kind": "Elasticsearch",
                    "metadata": {
                        "name": es,
                        "namespace": "elastic-stack",
                        "generation": self.generation if primary else 1,
                        "annotations": {"eck.k8s.elastic.co/orchestration-hints": "{}"},
                    },
                    "spec": {
                        "version": self.spec_version if primary else self.version,
                        "nodeSets": [
                            {"name": n, "count": c, "config": {"node.roles": r, "node.store.allow_mmap": False}}
                            for n, c, r in sets
                        ],
                    },
                    "status": {
                        "availableNodes": total - (1 if primary and self.phase != "Ready" else 0),
                        "health": self.health if primary else "green",
                        "phase": self.phase if primary else "Ready",
                        "version": self.version,
                        "observedGeneration": self.observed_generation if primary else 1,
                        "conditions": [
                            {
                                "type": "ReconciliationComplete",
                                "status": "True" if (self.phase == "Ready" or not primary) else "False",
                                "lastTransitionTime": "2026-12-20T17:06:30Z",
                                **({} if (self.phase == "Ready" or not primary) else {"message": "Cannot restart some nodes for upgrade at this time"}),
                            },
                            {
                                "type": "RunningDesiredVersion",
                                "status": "True" if (self.spec_version == self.version or not primary) else "False",
                                "lastTransitionTime": "2026-12-20T17:06:30Z",
                                "message": f"All nodes are running version {self.version}",
                            },
                            {"type": "ElasticsearchIsReachable", "status": "True", "lastTransitionTime": "2026-12-20T17:04:02Z"},
                        ],
                        "inProgressOperations": {
                            "downscale": {"lastUpdatedTime": "2026-12-20T17:06:30Z"},
                            "upgrade": {
                                "lastUpdatedTime": "2026-12-20T18:10:02Z",
                                **({"nodes": self.upgrade_nodes} if primary and self.upgrade_nodes else {}),
                            },
                            "upscale": {"lastUpdatedTime": "2026-12-20T17:06:30Z"},
                        },
                    },
                }
            )
        return out

    def _kibana_cr(self) -> dict[str, Any]:
        return {
            "apiVersion": "kibana.k8s.elastic.co/v1",
            "kind": "Kibana",
            "metadata": {"name": "kb01", "namespace": "elastic-stack", "generation": 1},
            "spec": {"version": self.kb_version, "count": 1, "elasticsearchRef": {"name": "es01"}},
            "status": {
                "availableNodes": 1,
                "count": 1,
                "health": "green",
                "version": self.kb_version,
                "associationStatus": "Established",
                "selector": "common.k8s.elastic.co/type=kibana,kibana.k8s.elastic.co/name=kb01",
            },
        }

    def _operator(self) -> list[dict[str, Any]]:
        by_helm = self.flow == "helm"
        version = "3.5.0" if self.flow == "gitops" else "3.6.0"
        labels = {"control-plane": "elastic-operator"}
        if by_helm:
            labels.update(
                {
                    "app.kubernetes.io/managed-by": "Helm",
                    "app.kubernetes.io/name": "elastic-operator",
                    "app.kubernetes.io/version": version,
                    "helm.sh/chart": f"eck-operator-{version}",
                }
            )
        image = f"docker.elastic.co/eck/eck-operator:{version}"
        return [
            pod("elastic-operator-0", "elastic-system", image, "manager", labels, k8s_node=self.k8s_nodes()[0], ready=self.operator_ready),
            {
                "apiVersion": "apps/v1",
                "kind": "StatefulSet",
                "metadata": {"name": "elastic-operator", "namespace": "elastic-system", "labels": labels},
                "spec": {"replicas": 1, "template": {"spec": {"containers": [{"name": "manager", "image": image}]}}},
                "status": {"replicas": 1, "readyReplicas": 1 if self.operator_ready else 0},
            },
        ]

    def _ingresses(self) -> list[dict[str, Any]]:
        def rule(host: str, service: str, port: int) -> dict[str, Any]:
            return {
                "host": self.host(host),
                "http": {
                    "paths": [
                        {
                            "path": "/",
                            "pathType": "Prefix",
                            "backend": {"service": {"name": service, "port": {"number": port}}},
                        }
                    ]
                },
            }

        stack_rules = [rule("es01", "es01-es-http", 9200), rule("kb01", "kb01-kb-http", 5601)]
        if "es02" in self.node_sets:
            stack_rules.insert(1, rule("es02", "es02-es-http", 9200))
        return [
            {
                "apiVersion": "networking.k8s.io/v1",
                "kind": "Ingress",
                "metadata": {
                    "name": "eck-stack-ingress",
                    "namespace": "elastic-stack",
                    "annotations": {"nginx.ingress.kubernetes.io/backend-protocol": "HTTPS"},
                },
                "spec": {"ingressClassName": "nginx", "rules": stack_rules},
            },
            {
                "apiVersion": "networking.k8s.io/v1",
                "kind": "Ingress",
                "metadata": {"name": "search-demo", "namespace": "search-demo"},
                "spec": {"ingressClassName": "nginx", "rules": [rule("search", "search-demo", 8080)]},
            },
        ]

    def _app(self) -> list[dict[str, Any]]:
        return [
            {
                "apiVersion": "apps/v1",
                "kind": "Deployment",
                "metadata": {"name": "search-demo", "namespace": "search-demo"},
                "spec": {"replicas": 1},
                "status": {"replicas": 1, "readyReplicas": 1, "availableReplicas": 1},
            },
            {
                "apiVersion": "v1",
                "kind": "ConfigMap",
                "metadata": {"name": "search-demo-config", "namespace": "search-demo"},
                "data": {"ES_HOST": "es01-es-http.elastic-stack.svc"},
            },
            {
                "apiVersion": "v1",
                "kind": "ConfigMap",
                "metadata": {"name": "search-app-traffic", "namespace": "search-demo"},
                "data": {"mode": f"mode: {self.traffic}\n"},
            },
        ]

    def _helm(self) -> tuple[list[dict[str, Any]], dict[str, list[dict[str, Any]]]]:
        def release(name: str, ns: str, chart: str, app: str, rev: int = 1) -> dict[str, Any]:
            return {
                "name": name,
                "namespace": ns,
                "revision": str(rev),
                "updated": "2026-12-20 11:01:12.482911 -0600 CST",
                "status": "deployed",
                "chart": chart,
                "app_version": app,
            }

        def history(chart: str, app: str, revs: list[tuple[int, str, str]]) -> list[dict[str, Any]]:
            return [
                {
                    "revision": rev,
                    "updated": f"2026-12-20T11:{rev:02d}:12.482911-06:00",
                    "status": status,
                    "chart": chart,
                    "app_version": app,
                    "description": description,
                }
                for rev, status, description in revs
            ]

        if self.flow == "gitops":
            releases = [release("gitea", "gitea", "gitea-12.7.0", "1.24.3")]
            return releases, {"gitea": history("gitea-12.7.0", "1.24.3", [(1, "deployed", "Install complete")])}
        upgraded = self.spec_version != "8.19.5"
        releases = [
            release("ingress-nginx", "ingress-nginx", "ingress-nginx-4.12.0", "1.12.0"),
            release("elastic-operator", "elastic-system", "eck-operator-3.6.0", "3.6.0"),
            release("eck-stack", "elastic-stack", "eck-stack-0.21.0", self.spec_version, 2 if upgraded else 1),
            release("minio", "minio", "minio-5.4.0", "RELEASE.2025-10-15T17-29-55Z"),
            release("search-demo", "search-demo", "search-demo-0.1.0", "0.1.0"),
        ]
        stack_history = [(1, "superseded" if upgraded else "deployed", "Install complete")]
        if upgraded:
            stack_history.append((2, "deployed", "Upgrade complete"))
        return releases, {
            "ingress-nginx": history("ingress-nginx-4.12.0", "1.12.0", [(1, "deployed", "Install complete")]),
            "elastic-operator": history("eck-operator-3.6.0", "3.6.0", [(1, "deployed", "Install complete")]),
            "eck-stack": history("eck-stack-0.21.0", self.spec_version, stack_history),
            "minio": history("minio-5.4.0", "RELEASE.2025-10-15T17-29-55Z", [(1, "deployed", "Install complete")]),
            "search-demo": history("search-demo-0.1.0", "0.1.0", [(1, "deployed", "Install complete")]),
        }

    def _argocd_app(self) -> dict[str, Any]:
        """Trimmed from docs/samples/20261219-090026/argocd-app.json."""
        running = self.argocd_phase == "Running"
        return {
            "apiVersion": "argoproj.io/v1alpha1",
            "kind": "Application",
            "metadata": {"name": "eck-gitops", "namespace": "argocd"},
            "spec": {
                "destination": {"namespace": "elastic-stack", "server": "https://kubernetes.default.svc"},
                "project": "eck-gitops",
                "source": {
                    "path": "charts/eck-stack",
                    "repoURL": "http://gitea-http.gitea.svc.cluster.local:3000/gitea_admin/eck-gitops.git",
                    "targetRevision": self.argocd_revision,
                },
            },
            "status": {
                "sync": {"revision": "d0c289e995d54519c137c85b858910d7cd24baa2", "status": "OutOfSync" if running else "Synced"},
                "health": {"status": "Progressing" if running else "Healthy"},
                "operationState": {
                    "phase": self.argocd_phase,
                    "message": "waiting for healthy state of elasticsearch.k8s.elastic.co/Elasticsearch/es01" if running else "successfully synced (no more tasks)",
                    "startedAt": "2026-12-20T18:09:41Z",
                    "syncResult": {
                        "revision": "d0c289e995d54519c137c85b858910d7cd24baa2",
                        "resources": [
                            {"group": "batch", "hookPhase": "Succeeded", "hookType": "PreSync", "kind": "Job", "name": "eck-gitops-eck-stack-presync", "namespace": "elastic-stack", "syncPhase": "PreSync", "message": "Reached expected number of succeeded pods"},
                            {"group": "elasticsearch.k8s.elastic.co", "hookPhase": "Running" if running else "Succeeded", "kind": "Elasticsearch", "name": "es01", "namespace": "elastic-stack", "status": "Synced", "syncPhase": "Sync"},
                        ],
                    },
                },
                "resources": [
                    {"group": "batch", "hook": True, "kind": "Job", "name": "eck-gitops-eck-stack-presync", "namespace": "elastic-stack", "requiresPruning": True, "version": "v1"},
                    {"group": "elasticsearch.k8s.elastic.co", "health": {"message": "Elasticsearch Cluster status is Green", "status": "Progressing" if running else "Healthy"}, "kind": "Elasticsearch", "name": "es01", "namespace": "elastic-stack", "status": "Synced", "syncWave": 10, "version": "v1"},
                    {"group": "elasticsearch.k8s.elastic.co", "health": {"status": "Healthy"}, "kind": "Elasticsearch", "name": "es02", "namespace": "elastic-stack", "status": "Synced", "syncWave": 15, "version": "v1"},
                    {"group": "kibana.k8s.elastic.co", "kind": "Kibana", "name": "kb01", "namespace": "elastic-stack", "status": "OutOfSync" if running else "Synced", "syncWave": 20, "version": "v1"},
                    {"group": "networking.k8s.io", "health": {"status": "Healthy"}, "kind": "Ingress", "name": "eck-gitops-eck-stack-ingress", "namespace": "elastic-stack", "status": "Synced", "syncWave": 20, "version": "v1"},
                ],
            },
        }

    def files(self) -> dict[str, Any]:
        """Relative path under the context directory → JSON document."""
        ns = "elastic-stack"
        releases, histories = self._helm()
        docs: dict[str, Any] = {
            "_all.nodes": k8s_list([node(n, i == 0) for i, n in enumerate(self.k8s_nodes())]),
            f"{ns}.pods+statefulsets.apps": k8s_list(self._es_pods() + [self._kibana_pod()] + self._statefulsets()),
            f"{ns}.elasticsearches.elasticsearch.k8s.elastic.co": k8s_list(self._es_crs()),
            f"{ns}.kibanas.kibana.k8s.elastic.co": k8s_list([self._kibana_cr()]),
            f"{ns}.events": k8s_list(self.events),
            "elastic-system.pods+statefulsets.apps+deployments.apps": k8s_list(self._operator()),
            "_all.ingresses.networking.k8s.io": k8s_list(self._ingresses()),
            "ingress-nginx.pods": k8s_list(
                [
                    pod(
                        "ingress-nginx-controller-5d8f7c6b9-k2m4x",
                        "ingress-nginx",
                        "registry.k8s.io/ingress-nginx/controller:v1.12.0",
                        "controller",
                        {"app.kubernetes.io/component": "controller", "app.kubernetes.io/name": "ingress-nginx"},
                    )
                ]
            ),
            "search-demo.deployments.apps+configmaps": k8s_list(self._app()),
            "helm.list": releases,
        }
        for es in self.node_sets:
            docs[f"{ns}.secret.{es}-es-elastic-user"] = {
                "apiVersion": "v1",
                "kind": "Secret",
                "metadata": {"name": f"{es}-es-elastic-user", "namespace": ns},
                "type": "Opaque",
                "data": {"elastic": base64.b64encode(ES_PASSWORD.encode()).decode()},
            }
        for name, rows in histories.items():
            docs[f"helm.history.{name}"] = rows
        if self.flow == "gitops":
            docs["argocd.applications.argoproj.io.eck-gitops"] = self._argocd_app()
        return docs

    def write(self, fake_dir: Path, *, listed: bool = True) -> None:
        """Lay the cluster out for the fake tools. `listed=False` hides it from k3d."""
        ctx_dir = fake_dir / self.context
        ctx_dir.mkdir(parents=True, exist_ok=True)
        for name, doc in self.files().items():
            (ctx_dir / f"{name}.json").write_text(json.dumps(doc), encoding="utf-8")
        write_k3d_list(fake_dir, [self.cluster] if listed else [])

    # ── ingress side ───────────────────────────────────────────────────────

    def routes(self) -> dict[tuple[str, str], Any]:
        """(ingress host, path) → JSON the service answers with."""
        routes: dict[tuple[str, str], Any] = {}
        for es, sets in self.node_sets.items():
            host = self.host(es)
            names = self.es_pod_names(es)
            joined = [n for n in names if not self.pod_overrides.get(n, {}).get("deleting")]
            role_of = {f"{es}-es-{s}-{i}": roles for s, c, roles in sets for i in range(c)}
            primary = es == "es01"
            routes[(host, "/_cluster/health")] = {
                "cluster_name": es,
                "status": self.health if primary else "green",
                "timed_out": False,
                "number_of_nodes": len(joined),
                "number_of_data_nodes": len(joined),
                "active_primary_shards": 41,
                "active_shards": 82 if len(joined) == len(names) else 61,
                "relocating_shards": 0,
                "initializing_shards": 0 if len(joined) == len(names) else 2,
                "unassigned_shards": 0 if len(joined) == len(names) else 19,
                "active_shards_percent_as_number": 100.0 if len(joined) == len(names) else 74.39024390243902,
            }
            routes[(host, "/_nodes")] = {
                "nodes": {
                    f"id{idx:02d}": {"name": n, "version": self.node_versions[n], "roles": role_of[n]}
                    for idx, n in enumerate(joined)
                }
            }
            routes[(host, "/_cat/master")] = [{"node": joined[0]}]
            routes[(host, "/_cat/allocation")] = [{"node": n, "shards": str(82 // len(names))} for n in joined] + [
                {"node": "UNASSIGNED", "shards": "19"}
            ]
            routes[(host, "/_cluster/settings")] = (
                {"transient": {"cluster.routing.allocation.enable": "primaries"}} if (primary and self.phase != "Ready") else {}
            )
            routes[(host, "/_cat/count")] = [{"count": "184201"}]
            routes[(host, "/_snapshot")] = {"minio-s3": {"type": "s3", "settings": {"bucket": "eck-snapshots", "client": "minio"}}}
            routes[(host, "/_snapshot/minio-s3/*")] = {
                "snapshots": [
                    {
                        "snapshot": "pre-upgrade-2026.12.20-aa11bb22",
                        "repository": "minio-s3",
                        "state": "SUCCESS",
                        "indices": ["orders-000001", ".ds-logs-search-demo-2026.12.20-000001", ".kibana_8.19.5_001"],
                        "start_time": "2026-12-20T18:05:10.102Z",
                        "start_time_in_millis": 1797789910102,
                        "end_time": "2026-12-20T18:05:14.811Z",
                        "end_time_in_millis": 1797789914811,
                    }
                ],
                "total": self.snapshot_count,
                "remaining": self.snapshot_count - 1,
            }
        routes[(self.host("kb01"), "/api/status")] = {
            "name": "kb01",
            "version": {"number": self.kb_version, "build_number": 88012},
            "status": {"overall": {"level": "available", "summary": "All services and plugins are available"}},
        }
        routes[(self.host("search"), "/stats")] = {
            "captured_at_epoch": 1797789950,
            "mode": self.traffic,
            "totals": {"ok": 105693, "retried-ok": 4},
            "error_classes": {},
            "by_operation": {"orders_search": {"ok": 34202}, "orders_index": {"ok": 17095}},
            "latency_ms": {"p50": 4.5, "p95": 9.56, "p99": 14.68, "samples": 10000},
            "per_minute": [{"minute_epoch": 29963165 + i, "ok": 600, "latencies_ms": [4.2] * 500} for i in range(60)],
        }
        return routes


def write_k3d_list(fake_dir: Path, clusters: list[str]) -> None:
    fake_dir.mkdir(parents=True, exist_ok=True)
    doc = [
        {"name": name, "serversCount": 1, "serversRunning": 1, "agentsCount": 2, "agentsRunning": 2}
        for name in clusters
    ]
    (fake_dir / "k3d.json").write_text(json.dumps(doc), encoding="utf-8")


class FakeIngress:
    """Local HTTP stand-in for the cluster's ingress: routes by Host header and
    wants the elastic password for Elasticsearch and Kibana, like the real thing."""

    def __init__(self) -> None:
        self.routes: dict[tuple[str, str], Any] = {}
        self.requests: list[tuple[str, str, str]] = []
        self.fail_hosts: set[str] = set()
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: object) -> None:
                return

            def _answer(self, code: int, payload: Any) -> None:
                raw = json.dumps(payload).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self) -> None:  # noqa: N802
                host = (self.headers.get("Host") or "").split(":")[0]
                path = urlparse(self.path).path
                outer.requests.append((self.command, host, self.path))
                if host in outer.fail_hosts:
                    self._answer(503, {"error": "master_not_discovered_exception"})
                    return
                if not host.startswith("search."):
                    expected = "Basic " + base64.b64encode(f"elastic:{ES_PASSWORD}".encode()).decode()
                    if self.headers.get("Authorization") != expected:
                        self._answer(401, {"error": "security_exception"})
                        return
                doc = outer.routes.get((host, path))
                if doc is None:
                    self._answer(404, {"error": f"no route for {host}{path}"})
                else:
                    self._answer(200, doc)

            def _refuse(self) -> None:
                outer.requests.append((self.command, self.headers.get("Host") or "", self.path))
                self._answer(405, {"error": "the bridge must only GET"})

            do_POST = do_PUT = do_DELETE = do_PATCH = _refuse  # noqa: N815

        self._server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._server.daemon_threads = True
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self._server.server_address[1]}"

    def close(self) -> None:
        self._server.shutdown()
        self._server.server_close()


def fake_env(fake_dir: Path, bin_dir: Path, log: Path | None = None) -> dict[str, str]:
    """Environment changes that put the fake tools first on PATH."""
    env = {"FAKE_DIR": str(fake_dir), "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}"}
    if log is not None:
        env["FAKE_LOG"] = str(log)
    return env
