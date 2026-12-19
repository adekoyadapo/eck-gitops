"""Offline unit tests for the local console UI server (stdlib unittest only)."""

from __future__ import annotations

import http.client
import json
from pathlib import Path
import sys
import tempfile
import threading
import time
import unittest

CONSOLE_DIR = Path(__file__).resolve().parent
if str(CONSOLE_DIR) not in sys.path:
    sys.path.insert(0, str(CONSOLE_DIR))

import server  # noqa: E402


class TestAllowlistValidation(unittest.TestCase):
    EXPECTED_TARGETS = (
        "up",
        "creds",
        "status",
        "gate0",
        "upgrade",
        "patch",
        "upgrade-gated",
        "scenario-happy",
        "scenario-bad-tag",
        "scenario-mid-upgrade-fail",
        "scenario-restore-rollback",
        "scenario-kibana-fail",
        "traffic-peak",
        "traffic-offpeak",
        "traffic-pause",
        "evidence",
        "publish-sample",
        "teardown",
    )

    def test_all_required_targets_allowed(self) -> None:
        self.assertEqual(set(self.EXPECTED_TARGETS), set(server.ALLOWED_TARGETS))
        for target in self.EXPECTED_TARGETS:
            clean_t, clean_p = server.validate_job_request(target, {})
            self.assertEqual(clean_t, target)
            self.assertEqual(clean_p, {})

    def test_disallowed_targets_rejected(self) -> None:
        bad_targets = [
            "",
            None,
            123,
            "reset",
            "minio-wipe",
            "push-github",
            "ui",
            "ui-stop",
            "up; rm -rf /",
            "status && id",
            "$(whoami)",
            "../Makefile",
        ]
        for target in bad_targets:
            with self.subTest(target=target):
                with self.assertRaises(server.ValidationError):
                    server.validate_job_request(target, {})

    def test_valid_params_and_command_argv(self) -> None:
        target, params = server.validate_job_request(
            "upgrade",
            {"TARGET_VERSION": "9.6.0", "RUN_ID": "20261219-120000"},
        )
        self.assertEqual(params, {"TARGET_VERSION": "9.6.0", "RUN_ID": "20261219-120000"})
        argv = server.build_make_command(target, params)
        self.assertIsInstance(argv, list)
        self.assertEqual(
            argv,
            [
                "make",
                "--no-print-directory",
                "upgrade",
                "ES_VERSION_TO=9.6.0",
                "TARGET_VERSION=9.6.0",
                "RUN_ID=20261219-120000",
            ],
        )

        p_target, p_params = server.validate_job_request("patch", {"TARGET_VERSION": "9.5.4"})
        self.assertEqual(
            server.build_make_command(p_target, p_params),
            [
                "make",
                "--no-print-directory",
                "patch",
                "PATCH_VERSION=9.5.4",
                "ES_VERSION_TO=9.5.4",
                "TARGET_VERSION=9.5.4",
            ],
        )

    def test_upgrade_gated_defaults_gated_yes(self) -> None:
        target, params = server.validate_job_request("upgrade-gated", {"TARGET_VERSION": "9.6.0"})
        argv = server.build_make_command(target, params)
        self.assertIn("GATED_YES=1", argv)

    def test_invalid_params_rejected(self) -> None:
        cases = [
            ("upgrade", {"TARGET_VERSION": "9.6.0; id"}),
            ("upgrade", {"TARGET_VERSION": "$(id)"}),
            ("upgrade", {"TARGET_VERSION": "9.6.99-evil"}),
            ("upgrade", {"TARGET_VERSION": "8.19.0"}),
            ("upgrade", {"SHELL": "/bin/sh"}),
            ("upgrade", {"MAKEFLAGS": "-B"}),
            ("teardown", {"TARGET_VERSION": "9.6.0"}),
            ("status", {"RUN_ID": "run1"}),
            ("gate0", {"RUN_ID": "main"}),
            ("gate0", {"RUN_ID": "scratch-main"}),
            ("gate0", {"RUN_ID": "bad;id"}),
            ("gate0", {"RUN_ID": "../escape"}),
            ("upgrade-gated", {"GATED_YES": "true"}),
            ("upgrade", "not-a-dict"),
        ]
        for target, params in cases:
            with self.subTest(target=target, params=params):
                with self.assertRaises(server.ValidationError):
                    server.validate_job_request(target, params)

    def test_empty_optional_params_ignored(self) -> None:
        _, params = server.validate_job_request("upgrade", {"TARGET_VERSION": "", "RUN_ID": None})
        self.assertEqual(params, {})


class TestHostAndSecretSecurity(unittest.TestCase):
    def test_local_host_headers(self) -> None:
        for h in ("localhost", "localhost:8099", "LOCALHOST:8099", "127.0.0.1", "127.0.0.1:8099", "[::1]:8099"):
            with self.subTest(host=h):
                self.assertTrue(server.is_local_host_header(h))

        for h in (
            None,
            "",
            "evil.com",
            "evil.com:8099",
            "localhost.evil.com:8099",
            "127.0.0.1.nip.io:8099",
            "192.168.1.50:8099",
            "0.0.0.0:8099",
            "localhost:99999",
            "localhost:0",
            "localhost:abc",
        ):
            with self.subTest(host=h):
                self.assertFalse(server.is_local_host_header(h))

    def test_local_origin(self) -> None:
        self.assertTrue(server.is_local_origin(None))
        self.assertTrue(server.is_local_origin("http://localhost:8099"))
        self.assertTrue(server.is_local_origin("http://127.0.0.1:8099"))
        self.assertFalse(server.is_local_origin("http://evil.com:8099"))
        self.assertFalse(server.is_local_origin("http://localhost.evil.com:8099"))

    def test_log_redaction(self) -> None:
        line = (
            "Connecting https://gitea_admin:MySecretPass99@gitea.local "
            "curl -u elastic:ElasticPass42! -H 'Authorization: Bearer tok_abcdefghijklmnop1234' "
            "password=InlinePass123\n"
        )
        redacted = server.redact_log_line(line, ["ElasticPass42!", "CustomSecretValue"])
        self.assertNotIn("MySecretPass99", redacted)
        self.assertNotIn("ElasticPass42!", redacted)
        self.assertNotIn("tok_abcdefghijklmnop1234", redacted)
        self.assertNotIn("InlinePass123", redacted)
        self.assertIn("[REDACTED", redacted)

    def test_parse_access_text(self) -> None:
        sample = (
            "Elasticsearch: https://es01.127-0-0-1.sslip.io (user: elastic, password: EsSecret123)\n"
            "Kibana:       https://kb01.127-0-0-1.sslip.io\n"
            "Gitea Password: GiteaSecret456\n"
        )
        items = server.parse_access_text(sample)
        self.assertEqual(len(items), 3)
        self.assertEqual(items[0]["label"], "Elasticsearch")
        self.assertEqual(items[0]["url"], "https://es01.127-0-0-1.sslip.io")
        self.assertEqual(items[0]["username"], "elastic")
        self.assertEqual(items[0]["secret"], "EsSecret123")
        self.assertEqual(items[1]["url"], "https://kb01.127-0-0-1.sslip.io")
        self.assertEqual(items[2]["secret"], "GiteaSecret456")

    def test_parse_access_fixed_width_table(self) -> None:
        sample = (
            "SERVICE                   URL                                                                USERNAME            PASSWORD\n"
            "------------------------  -----------------------------------------------------------------  ------------------  ------------------------\n"
            "Elasticsearch             https://es01.127-0-0-1.sslip.io                                    elastic             EsSecret123\n"
            "Search app stats          http://search.127-0-0-1.sslip.io/stats                             -                   -\n"
        )
        items = server.parse_access_text(sample)
        self.assertEqual(len(items), 2)
        self.assertEqual(items[0]["label"], "Elasticsearch")
        self.assertEqual(items[0]["username"], "elastic")
        self.assertEqual(items[0]["secret"], "EsSecret123")
        self.assertEqual(items[1]["label"], "Search app stats")
        self.assertIsNone(items[1]["username"])
        self.assertIsNone(items[1]["secret"])


class TestJobManagerAndHTTP(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="eck_console_test_")
        self.root = Path(self._tmp.name)
        (self.root / "generated").mkdir(parents=True, exist_ok=True)
        (self.root / "generated" / "es_pass").write_text("SuperEsSecret99\n", encoding="utf-8")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_single_job_persistence_and_redaction(self) -> None:
        state_dir = self.root / "generated" / "console"
        jm = server.JobManager(repo_root=self.root, state_dir=state_dir)

        job1 = jm.start_job(
            "status",
            {},
            argv_override=[
                sys.executable,
                "-c",
                "import time; print('secret=SuperEsSecret99'); time.sleep(0.25); print('done')",
            ],
        )
        with self.assertRaises(server.JobConflictError):
            jm.start_job("creds", {}, argv_override=[sys.executable, "-c", "print('x')"])

        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            cur = jm.get_job(job1["id"])
            if cur and cur["status"] != "running":
                break
            time.sleep(0.05)

        final = jm.get_job(job1["id"])
        self.assertIsNotNone(final)
        assert final is not None
        self.assertEqual(final["status"], "succeeded")
        self.assertEqual(final["exit_code"], 0)

        log_text = (state_dir / f"{job1['id']}.log").read_text(encoding="utf-8")
        self.assertNotIn("SuperEsSecret99", log_text)
        self.assertIn("[REDACTED]", log_text)
        self.assertIn("done", log_text)

        # Reload from disk into a new JobManager instance
        jm2 = server.JobManager(repo_root=self.root, state_dir=state_dir)
        reloaded = jm2.list_jobs()
        self.assertEqual(len(reloaded["jobs"]), 1)
        self.assertEqual(reloaded["jobs"][0]["exit_code"], 0)

    def test_http_server_host_header_and_allowlist(self) -> None:
        srv = server.create_server(
            repo_root=self.root,
            port=0,
            state_dir=self.root / "generated" / "console",
        )
        host, port = srv.server_address
        self.assertEqual(host, "127.0.0.1")

        thread = threading.Thread(target=srv.serve_forever, daemon=True)
        thread.start()
        try:
            # Non-local Host header must be rejected with 403
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
            conn.putrequest("GET", "/api/health", skip_host=True)
            conn.putheader("Host", "evil.example.com:8099")
            conn.endheaders()
            resp = conn.getresponse()
            resp.read()
            self.assertEqual(resp.status, 403)
            conn.close()

            # Valid Host header serves HTML and targets
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
            conn.request("GET", "/", headers={"Host": f"127.0.0.1:{port}"})
            resp = conn.getresponse()
            html = resp.read().decode("utf-8")
            self.assertEqual(resp.status, 200)
            self.assertIn("ECK GitOps Console", html)

            # Reject disallowed target via POST /api/jobs
            conn.request(
                "POST",
                "/api/jobs",
                body=json.dumps({"target": "minio-wipe", "params": {}}),
                headers={"Host": f"localhost:{port}", "Content-Type": "application/json"},
            )
            resp = conn.getresponse()
            resp.read()
            self.assertEqual(resp.status, 400)

            # Reject disallowed TARGET_VERSION via POST /api/jobs
            conn.request(
                "POST",
                "/api/jobs",
                body=json.dumps({"target": "upgrade", "params": {"TARGET_VERSION": "9.6.0; id"}}),
                headers={"Host": f"localhost:{port}", "Content-Type": "application/json"},
            )
            resp = conn.getresponse()
            resp.read()
            self.assertEqual(resp.status, 400)

            # /api/access masks secrets by default and reveals only with ?reveal=1
            (self.root / "generated" / "access.txt").write_text(
                "SERVICE                   URL                                                                USERNAME            PASSWORD\n"
                "------------------------  -----------------------------------------------------------------  ------------------  ------------------------\n"
                "Elasticsearch             https://es01.127-0-0-1.sslip.io                                    elastic             SuperEsSecret99\n",
                encoding="utf-8",
            )
            conn.request("GET", "/api/access", headers={"Host": f"127.0.0.1:{port}"})
            resp = conn.getresponse()
            masked_payload = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(resp.status, 200)
            self.assertFalse(masked_payload["revealed"])
            self.assertNotIn("SuperEsSecret99", json.dumps(masked_payload))
            self.assertTrue(masked_payload["items"][0]["masked"])

            conn.request("GET", "/api/access?reveal=1", headers={"Host": f"127.0.0.1:{port}"})
            resp = conn.getresponse()
            revealed_payload = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(resp.status, 200)
            self.assertTrue(revealed_payload["revealed"])
            self.assertEqual(revealed_payload["items"][0]["secret"], "SuperEsSecret99")
            self.assertFalse(revealed_payload["items"][0]["masked"])
            conn.close()
        finally:
            srv.shutdown()
            srv.server_close()


if __name__ == "__main__":
    unittest.main()
