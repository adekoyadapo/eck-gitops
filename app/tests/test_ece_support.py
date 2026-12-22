"""Offline unit tests for ECE client config, mode parsing, stats adapter, and bootstrap."""

from __future__ import annotations

import json
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from search_demo.bootstrap import bootstrap_indices
from search_demo.es_client import (
    _resolve_password,
    build_client,
    resolve_target_url,
    resolve_verify_certs,
)
from search_demo.stats import StatsCollector, write_ece_stats_atomic
from search_demo.traffic import TrafficConfig


class EsClientConfigTest(unittest.TestCase):
    def test_defaults_remain_secure_for_eck(self) -> None:
        captured: dict[str, object] = {}

        class FakeES:
            def __init__(self, **kwargs: object) -> None:
                captured.update(kwargs)

        with patch.dict(os.environ, {}, clear=True):
            self.assertTrue(resolve_verify_certs())
            scheme, url = resolve_target_url()
            self.assertEqual(scheme, "https")
            self.assertEqual(url, "https://es01-es-http.elastic-stack.svc:9200")
            self.assertEqual(_resolve_password(), "")
            with patch.dict("sys.modules", {"elasticsearch": SimpleNamespace(Elasticsearch=FakeES)}):
                build_client()
            self.assertEqual(captured["hosts"], ["https://es01-es-http.elastic-stack.svc:9200"])
            self.assertEqual(captured["verify_certs"], True)
            self.assertEqual(captured["ca_certs"], "/etc/elasticsearch/certs/ca.crt")
            self.assertNotIn("ssl_show_warn", captured)

    def test_insecure_flags_and_es_url(self) -> None:
        captured: dict[str, object] = {}

        class FakeES:
            def __init__(self, **kwargs: object) -> None:
                captured.update(kwargs)

        with patch.dict(
            os.environ,
            {
                "ES_URL": "https://user:secret@dep-123.ece.example.internal:9243/",
                "ES_VERIFY_CERTS": "false",
            },
            clear=True,
        ):
            self.assertFalse(resolve_verify_certs())
            scheme, url = resolve_target_url()
            self.assertEqual(scheme, "https")
            self.assertEqual(url, "https://dep-123.ece.example.internal:9243")
            with patch.dict("sys.modules", {"elasticsearch": SimpleNamespace(Elasticsearch=FakeES)}):
                build_client()
            self.assertEqual(captured["hosts"], ["https://dep-123.ece.example.internal:9243"])
            self.assertEqual(captured["verify_certs"], False)
            self.assertEqual(captured["ssl_show_warn"], False)
            self.assertNotIn("ca_certs", captured)

        with patch.dict(os.environ, {"ES_INSECURE": "true"}, clear=True):
            self.assertFalse(resolve_verify_certs())

    def test_password_file_preferred_and_ece_password_ignored(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pw_path = Path(tmp) / "elastic_password"
            pw_path.write_text("file-secret-value\n", encoding="utf-8")
            with patch.dict(
                os.environ,
                {
                    "ECE_PASSWORD": "must-never-be-used",
                    "ES_PASSWORD": "env-fallback",
                    "ES_PASSWORD_FILE": str(pw_path),
                },
                clear=True,
            ):
                self.assertEqual(_resolve_password(), "file-secret-value")

            with patch.dict(os.environ, {"ECE_PASSWORD": "must-never-be-used"}, clear=True):
                self.assertEqual(_resolve_password(), "")


class TrafficModeFileTest(unittest.TestCase):
    def test_supports_eck_key_value_and_ece_bare_mode_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            eck_file = Path(tmp) / "eck_mode"
            eck_file.write_text("mode: offpeak\n", encoding="utf-8")
            cfg_eck = TrafficConfig(str(eck_file), reload_interval=60.0)
            self.assertEqual(cfg_eck.get().mode, "offpeak")

            ece_file = Path(tmp) / "traffic.mode"
            ece_file.write_text("offpeak\n", encoding="utf-8")
            cfg_ece = TrafficConfig(str(ece_file), reload_interval=60.0)
            self.assertEqual(cfg_ece.get().mode, "offpeak")

            with patch.dict(os.environ, {"TRAFFIC_PERSIST_MODE": "1"}, clear=False):
                cfg_ece.set_mode("peak")
                self.assertEqual(cfg_ece.get().mode, "peak")
                self.assertEqual(ece_file.read_text(encoding="utf-8").strip(), "peak")


class EceStatsContractTest(unittest.TestCase):
    def test_ece_snapshot_matches_flow_collector_contract(self) -> None:
        stats = StatsCollector()
        stats.set_mode("offpeak")
        stats.record("orders_index", "ok", 12.0)
        stats.record("logs_bulk_index", "retried-ok", 25.0, attempts=2)
        stats.record("orders_index", "failed", 40.0, error_class="503", attempts=3)
        stats.record("orders_search", "ok", 8.0)
        stats.record("orders_get", "ok", 6.0)
        stats.record("logs_search", "failed", 15.0, error_class="timeout")

        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "traffic.stats"
            snap = stats.ece_snapshot()
            write_ece_stats_atomic(out_file, snap)
            loaded = json.loads(out_file.read_text(encoding="utf-8"))

        self.assertEqual(loaded["mode"], "offpeak")
        self.assertEqual(loaded["writes_ok"], 2)
        self.assertEqual(loaded["writes_err"], 1)
        self.assertEqual(loaded["reads_ok"], 2)
        self.assertEqual(loaded["reads_err"], 1)
        self.assertEqual(loaded["retried_ok"], 1)
        self.assertEqual(loaded["retry_attempts"], 3)
        self.assertGreaterEqual(len(loaded["failed_windows"]), 1)
        self.assertEqual(loaded["latency_ms"]["count"], 6)
        self.assertGreater(loaded["latency_ms"]["p95"], 0.0)


class FakeBootstrapClient:
    def __init__(self) -> None:
        self.calls: list[tuple[str, str]] = []

    def options(self, **_kwargs: object) -> FakeBootstrapClient:
        return self

    def perform_request(
        self,
        method: str,
        path: str,
        *,
        headers: object = None,
        body: object = None,
    ) -> object:
        _ = (headers, body)
        self.calls.append((method, path))
        if method == "GET" and path.startswith("/_alias/"):
            return SimpleNamespace(meta=SimpleNamespace(status=404), body={})
        if method == "GET" and path.startswith("/_data_stream/"):
            return SimpleNamespace(meta=SimpleNamespace(status=404), body={"data_streams": []})
        return SimpleNamespace(meta=SimpleNamespace(status=200), body={"acknowledged": True})


class BootstrapIndicesTest(unittest.TestCase):
    def test_bootstrap_creates_ilm_templates_alias_and_stream(self) -> None:
        fake = FakeBootstrapClient()
        bootstrap_indices(fake)  # type: ignore[arg-type]
        self.assertEqual(
            fake.calls,
            [
                ("PUT", "/_ilm/policy/orders-policy"),
                ("PUT", "/_ilm/policy/logs-search-policy"),
                ("PUT", "/_index_template/orders-template"),
                ("PUT", "/_index_template/logs-search-demo-template"),
                ("GET", "/_alias/orders"),
                ("PUT", "/orders-000001"),
                ("GET", "/_data_stream/logs-search-demo"),
                ("PUT", "/_data_stream/logs-search-demo"),
            ],
        )


if __name__ == "__main__":
    unittest.main()
