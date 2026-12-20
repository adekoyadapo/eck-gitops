"""Offline unit tests for the local console UI server (stdlib unittest only)."""

from __future__ import annotations

import http.client
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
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
            {"CLUSTER": "es02", "TARGET_VERSION": "9.6.0", "RUN_ID": "20261219-120000"},
        )
        self.assertEqual(
            params,
            {"CLUSTER": "es02", "TARGET_VERSION": "9.6.0", "RUN_ID": "20261219-120000"},
        )
        argv = server.build_make_command(target, params)
        self.assertIsInstance(argv, list)
        self.assertEqual(
            argv,
            [
                "make",
                "--no-print-directory",
                "upgrade",
                "CLUSTER=es02",
                "ES_VERSION_TO=9.6.0",
                "TARGET_VERSION=9.6.0",
                "RUN_ID=20261219-120000",
            ],
        )

        p_target, p_params = server.validate_job_request("patch", {"TARGET_VERSION": "8.19.26"})
        self.assertEqual(
            server.build_make_command(p_target, p_params),
            [
                "make",
                "--no-print-directory",
                "patch",
                "PATCH_VERSION=8.19.26",
                "ES_VERSION_TO=8.19.26",
                "TARGET_VERSION=8.19.26",
            ],
        )

    def test_upgrade_gated_defaults_gated_yes(self) -> None:
        target, params = server.validate_job_request("upgrade-gated", {"TARGET_VERSION": "9.0.8"})
        argv = server.build_make_command(target, params)
        self.assertIn("GATED_YES=1", argv)

    def test_invalid_params_rejected(self) -> None:
        cases = [
            ("upgrade", {"TARGET_VERSION": "9.6.0; id"}),
            ("upgrade", {"TARGET_VERSION": "$(id)"}),
            ("upgrade", {"TARGET_VERSION": "9.6.99-evil"}),
            ("upgrade", {"TARGET_VERSION": "8.19.0"}),
            ("upgrade", {"CLUSTER": "es03"}),
            ("upgrade", {"CLUSTER": "es01; id"}),
            ("upgrade", {"SHELL": "/bin/sh"}),
            ("upgrade", {"MAKEFLAGS": "-B"}),
            ("teardown", {"TARGET_VERSION": "9.6.0"}),
            ("status", {"RUN_ID": "run1"}),
            ("status", {"CLUSTER": "es01"}),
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

    def test_catalog_loaded_and_upgrade_rules_enforced(self) -> None:
        cat = server.load_version_catalog()
        self.assertEqual(cat.baseline, "8.19.5")
        self.assertIn("8.19.5", cat.versions)
        self.assertIn(cat.latest_8_19, cat.versions)
        self.assertIn("9.2.8", cat.versions)
        self.assertIn("9.4.9", cat.versions)
        self.assertIn("9.6.0", cat.versions)

        # Valid patch from baseline 8.19.5 -> latest 8.19
        _, p = server.validate_job_request(
            "patch", {"TARGET_VERSION": cat.latest_8_19}, catalog=cat, current_version="8.19.5"
        )
        self.assertEqual(p["TARGET_VERSION"], cat.latest_8_19)

        # Invalid major jump directly from 8.19.5 -> 9.4.10 (must hit latest 8.19 first)
        with self.assertRaises(server.ValidationError) as ctx:
            server.validate_job_request(
                "upgrade", {"TARGET_VERSION": "9.4.10"}, catalog=cat, current_version="8.19.5"
            )
        self.assertIn(cat.latest_8_19, str(ctx.exception))

        # Invalid major jump from 8.19.26 -> older 9.0.8 (predates 8.19.26 metadata)
        with self.assertRaises(server.ValidationError) as ctx2:
            server.validate_job_request(
                "upgrade", {"TARGET_VERSION": "9.0.8"}, catalog=cat, current_version=cat.latest_8_19
            )
        self.assertIn("9.4.10", str(ctx2.exception))

        # Valid major jump from latest 8.19 -> 9.4.10 and minor 9.4.10 -> 9.5.8 -> 9.6.0
        server.validate_job_request(
            "upgrade", {"TARGET_VERSION": "9.4.10"}, catalog=cat, current_version=cat.latest_8_19
        )
        server.validate_job_request(
            "upgrade", {"TARGET_VERSION": "9.5.8"}, catalog=cat, current_version="9.4.10"
        )
        server.validate_job_request(
            "upgrade", {"TARGET_VERSION": "9.6.0"}, catalog=cat, current_version="9.5.8"
        )

        # Valid minor jump 9.0.8 -> 9.2.8 and patch 9.4.9 -> 9.4.10
        server.validate_job_request(
            "upgrade", {"TARGET_VERSION": "9.2.8"}, catalog=cat, current_version="9.0.8"
        )
        server.validate_job_request(
            "patch", {"TARGET_VERSION": "9.4.10"}, catalog=cat, current_version="9.4.9"
        )

        # Patch mode rejects minor/major jump
        with self.assertRaises(server.ValidationError):
            server.validate_job_request(
                "patch", {"TARGET_VERSION": "9.2.8"}, catalog=cat, current_version="9.0.8"
            )

        # Downgrade and same-version rejected
        with self.assertRaises(server.ValidationError):
            server.validate_job_request(
                "upgrade", {"TARGET_VERSION": "9.0.8"}, catalog=cat, current_version="9.2.8"
            )
        with self.assertRaises(server.ValidationError):
            server.validate_job_request(
                "upgrade", {"TARGET_VERSION": "9.2.8"}, catalog=cat, current_version="9.2.8"
            )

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
        self.assertTrue(server.is_local_origin("http://[::1]:8099"))
        self.assertFalse(server.is_local_origin("null"))
        self.assertFalse(server.is_local_origin("file://"))
        self.assertFalse(server.is_local_origin("http://evil.com:8099"))
        self.assertFalse(server.is_local_origin("http://localhost.evil.com:8099"))

    def test_fetch_site_header(self) -> None:
        self.assertTrue(server.is_allowed_fetch_site(None))
        self.assertTrue(server.is_allowed_fetch_site("same-origin"))
        self.assertTrue(server.is_allowed_fetch_site("same-site"))
        self.assertTrue(server.is_allowed_fetch_site("none"))
        self.assertFalse(server.is_allowed_fetch_site("cross-site"))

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
        finally:
            conn.close()
            srv.shutdown()
            srv.server_close()

    def test_resilience_when_generated_dir_deleted_before_and_during_job(self) -> None:
        """Simulates `make teardown` deleting generated/ while server.py keeps running."""
        (self.root / "Makefile").write_text(
            "status:\n\t@echo ok-after-delete\n"
            "teardown:\n\t@rm -rf generated && echo teardown-cleaned\n",
            encoding="utf-8",
        )
        srv = server.create_server(
            repo_root=self.root,
            port=0,
            state_dir=self.root / "generated" / "console",
        )
        host, port = srv.server_address
        thread = threading.Thread(target=srv.serve_forever, daemon=True)
        thread.start()
        try:
            # 1) Delete generated/ before clicking a button (POST /api/jobs)
            shutil.rmtree(self.root / "generated")
            conn = http.client.HTTPConnection(host, port, timeout=5)
            conn.request(
                "POST",
                "/api/jobs",
                body=json.dumps({"target": "status", "params": {}}),
                headers={
                    "Host": f"localhost:{port}",
                    "Origin": f"http://localhost:{port}",
                    "Referer": f"http://localhost:{port}/",
                    "Sec-Fetch-Site": "same-origin",
                    "Content-Type": "application/json",
                },
            )
            resp = conn.getresponse()
            job = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(resp.status, 202)
            self.assertEqual(job["target"], "status")

            # Wait for job completion via SSE stream
            conn.request(
                "GET",
                f"/api/jobs/{job['id']}/stream",
                headers={"Host": f"localhost:{port}"},
            )
            resp = conn.getresponse()
            self.assertEqual(resp.status, 200)
            sse_body = resp.read().decode("utf-8")
            self.assertIn("event: log", sse_body)
            self.assertIn("ok-after-delete", sse_body)
            self.assertIn("event: done", sse_body)

            # 2) Run a job that deletes generated/ while running (like `make teardown`)
            conn.request(
                "POST",
                "/api/jobs",
                body=json.dumps({"target": "teardown", "params": {}}),
                headers={
                    "Host": f"127.0.0.1:{port}",
                    "Origin": f"http://127.0.0.1:{port}",
                    "Sec-Fetch-Site": "same-origin",
                    "Content-Type": "application/json",
                },
            )
            resp = conn.getresponse()
            td_job = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(resp.status, 202)

            conn.request(
                "GET",
                f"/api/jobs/{td_job['id']}/stream",
                headers={"Host": f"127.0.0.1:{port}"},
            )
            resp = conn.getresponse()
            td_sse = resp.read().decode("utf-8")
            self.assertEqual(resp.status, 200)
            self.assertIn("event: done", td_sse)

            # Verify running_job_id is cleared and another job can immediately start
            conn.request("GET", "/api/jobs", headers={"Host": f"127.0.0.1:{port}"})
            resp = conn.getresponse()
            jobs_payload = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(resp.status, 200)
            self.assertIsNone(jobs_payload["running_job_id"])
        finally:
            conn.close()
            srv.shutdown()
            srv.server_close()

    def test_all_endpoints_browser_headers_cancel_and_error_json(self) -> None:
        (self.root / "Makefile").write_text(
            "status:\n\t@python3 -c 'import time; print(\"tick\", flush=True); time.sleep(5)'\n"
            "creds:\n"
            "\t@printf '%-24s  %-65s  %-18s  %s\\n' SERVICE URL USERNAME PASSWORD\n"
            "\t@printf '%-24s  %-65s  %-18s  %s\\n' Elasticsearch https://es01.127-0-0-1.sslip.io elastic '<not found>'\n",
            encoding="utf-8",
        )
        srv = server.create_server(
            repo_root=self.root,
            port=0,
            state_dir=self.root / "generated" / "console",
        )
        host, port = srv.server_address
        thread = threading.Thread(target=srv.serve_forever, daemon=True)
        thread.start()
        conn = http.client.HTTPConnection(host, port, timeout=5)
        try:

            # GET /api/health returns ok + pid
            conn.request("GET", "/api/health", headers={"Host": f"localhost:{port}"})
            resp = conn.getresponse()
            health = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(resp.status, 200)
            self.assertTrue(health["ok"])
            self.assertEqual(health["pid"], os.getpid())

            # GET /api/targets returns catalog metadata and per-cluster valid targets
            conn.request("GET", "/api/targets", headers={"Host": f"localhost:{port}"})
            resp = conn.getresponse()
            targets_data = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(resp.status, 200)
            self.assertGreaterEqual(len(targets_data["targets"]), 18)
            self.assertEqual(targets_data["baseline"], "8.19.5")
            self.assertEqual(targets_data["clusters"], ["es01", "es02"])
            es01_valid = targets_data["valid_targets_by_cluster"]["es01"]
            self.assertEqual(es01_valid["current_version"], "8.19.5")
            self.assertEqual(es01_valid["targets"], [{"version": "8.19.26", "type": "patch"}])

            # POST /api/jobs enforces live upgrade rules when cached status has a reachable version
            srv.status_cache._last_payload = {
                "cluster": {"reachable": True},
                "elasticsearch": {"version": "8.19.5"},
                "clusters": {"es01": {"version": "8.19.5"}, "es02": {"version": "8.19.26"}},
            }
            conn.request(
                "POST",
                "/api/jobs",
                body=json.dumps({"target": "upgrade", "params": {"CLUSTER": "es01", "TARGET_VERSION": "9.0.8"}}),
                headers={
                    "Host": f"localhost:{port}",
                    "Origin": f"http://localhost:{port}",
                    "Sec-Fetch-Site": "same-origin",
                    "Content-Type": "application/json",
                },
            )
            resp = conn.getresponse()
            bad_jump = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(resp.status, 400)
            self.assertIn("8.19.26", bad_jump["error"])
            srv.status_cache._last_payload = None

            # GET /api/status when status.sh is absent returns 200 JSON with error + offline cluster
            conn.request("GET", "/api/status?force=1", headers={"Host": f"localhost:{port}"})
            resp = conn.getresponse()
            status_data = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(resp.status, 200)
            self.assertIn("error", status_data)
            self.assertFalse(status_data["cluster"]["reachable"])

            # GET /api/access without access.txt falls back to make creds and handles <not found>
            conn.request("GET", "/api/access", headers={"Host": f"localhost:{port}"})
            resp = conn.getresponse()
            access_data = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(resp.status, 200)
            self.assertEqual(access_data["source"], "make creds")
            self.assertFalse(access_data["items"][0]["has_secret"])

            # Reject Origin: null and Sec-Fetch-Site: cross-site with 403 JSON (never empty socket drop)
            for bad_headers in (
                {"Host": f"localhost:{port}", "Origin": "null", "Content-Type": "application/json"},
                {"Host": f"localhost:{port}", "Origin": "http://evil.example:8099", "Content-Type": "application/json"},
                {"Host": f"localhost:{port}", "Origin": f"http://localhost:{port}", "Sec-Fetch-Site": "cross-site", "Content-Type": "application/json"},
            ):
                with self.subTest(headers=bad_headers):
                    conn.request("POST", "/api/jobs", body=json.dumps({"target": "status", "params": {}}), headers=bad_headers)
                    resp = conn.getresponse()
                    err_body = json.loads(resp.read().decode("utf-8"))
                    self.assertEqual(resp.status, 403)
                    self.assertIn("error", err_body)

            # POST /api/jobs/cancel when idle returns 404 JSON
            conn.request(
                "POST",
                "/api/jobs/cancel",
                body="{}",
                headers={
                    "Host": f"localhost:{port}",
                    "Origin": f"http://localhost:{port}",
                    "Sec-Fetch-Site": "same-origin",
                    "Content-Type": "application/json",
                },
            )
            resp = conn.getresponse()
            self.assertEqual(resp.status, 404)
            self.assertIn("error", json.loads(resp.read().decode("utf-8")))

            # Start long-running job, check GET /api/jobs/<id>, then cancel it
            conn.request(
                "POST",
                "/api/jobs",
                body=json.dumps({"target": "status", "params": {}}),
                headers={
                    "Host": f"localhost:{port}",
                    "Origin": f"http://localhost:{port}",
                    "Sec-Fetch-Site": "same-origin",
                    "Content-Type": "application/json",
                },
            )
            resp = conn.getresponse()
            running_job = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(resp.status, 202)

            conn.request("GET", f"/api/jobs/{running_job['id']}", headers={"Host": f"localhost:{port}"})
            resp = conn.getresponse()
            self.assertEqual(resp.status, 200)
            self.assertEqual(json.loads(resp.read().decode("utf-8"))["id"], running_job["id"])

            conn.request(
                "POST",
                "/api/jobs/cancel",
                body="{}",
                headers={
                    "Host": f"localhost:{port}",
                    "Origin": f"http://localhost:{port}",
                    "Sec-Fetch-Site": "same-origin",
                    "Content-Type": "application/json",
                },
            )
            resp = conn.getresponse()
            cancel_body = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(resp.status, 200)
            self.assertEqual(cancel_body["cancelling"], running_job["id"])

            # Wait for cancelled job to finish
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                cur = srv.job_manager.get_job(running_job["id"])
                if cur and cur["status"] != "running":
                    break
                time.sleep(0.05)
            cur = srv.job_manager.get_job(running_job["id"])
            self.assertIsNotNone(cur)
            assert cur is not None
            self.assertNotEqual(cur["status"], "running")

            # Unexpected internal handler error returns 500 JSON rather than dropping connection
            orig_list_jobs = srv.job_manager.list_jobs

            def boom() -> dict:
                raise RuntimeError("synthetic failure")

            srv.job_manager.list_jobs = boom  # type: ignore[method-assign]
            try:
                conn.request("GET", "/api/jobs", headers={"Host": f"localhost:{port}"})
                resp = conn.getresponse()
                err_payload = json.loads(resp.read().decode("utf-8"))
                self.assertEqual(resp.status, 500)
                self.assertIn("synthetic failure", err_payload["error"])
            finally:
                srv.job_manager.list_jobs = orig_list_jobs  # type: ignore[method-assign]

        finally:
            conn.close()
            srv.shutdown()
            srv.server_close()

    def test_ipv6_loopback_listener_when_available(self) -> None:
        srv = server.create_server(
            repo_root=self.root,
            port=0,
            state_dir=self.root / "generated" / "console",
        )
        addrs = srv.addresses
        if not any(h == "::1" for h, _ in addrs):
            srv.server_close()
            self.skipTest("IPv6 loopback ::1 unavailable in this environment")

        _, port = srv.server_address
        thread = threading.Thread(target=srv.serve_forever, daemon=True)
        thread.start()
        try:
            conn = http.client.HTTPConnection("::1", port, timeout=5)
            conn.request("GET", "/api/health", headers={"Host": f"[::1]:{port}"})
            resp = conn.getresponse()
            data = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(resp.status, 200)
            self.assertTrue(data["ok"])

            conn.request(
                "POST",
                "/api/jobs",
                body=json.dumps({"target": "invalid-target", "params": {}}),
                headers={
                    "Host": f"[::1]:{port}",
                    "Origin": f"http://[::1]:{port}",
                    "Sec-Fetch-Site": "same-origin",
                    "Content-Type": "application/json",
                },
            )
            resp = conn.getresponse()
            data = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(resp.status, 400)
            self.assertIn("error", data)
        finally:
            conn.close()
            srv.shutdown()
            srv.server_close()

    def test_status_script_graceful_without_cluster(self) -> None:
        repo_root = CONSOLE_DIR.parents[1]
        status_sh = CONSOLE_DIR / "status.sh"
        # 1) Empty kubeconfig -> fast offline JSON
        env = os.environ.copy()
        env["KUBECONFIG"] = "/dev/null"
        start = time.monotonic()
        res = subprocess.run(
            ["bash", str(status_sh)],
            cwd=str(repo_root),
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=6,
            shell=False,
        )
        elapsed = time.monotonic() - start
        self.assertEqual(res.returncode, 0, msg=res.stderr)
        payload = json.loads(res.stdout)
        self.assertFalse(payload["cluster"]["reachable"])
        self.assertEqual(payload["elasticsearch"]["health"], "unreachable")
        self.assertLess(elapsed, 4.0)

        # 2) Unreachable blackhole kubeconfig -> bounded timeout, never hangs
        kc_path = self.root / "unreachable.kubeconfig"
        kc_path.write_text(
            "apiVersion: v1\n"
            "kind: Config\n"
            "current-context: k3d-eck-gitops\n"
            "contexts:\n"
            "- name: k3d-eck-gitops\n"
            "  context:\n"
            "    cluster: c1\n"
            "    user: u1\n"
            "clusters:\n"
            "- name: c1\n"
            "  cluster:\n"
            "    server: https://10.255.255.1:6443\n"
            "    insecure-skip-tls-verify: true\n"
            "users:\n"
            "- name: u1\n"
            "  user:\n"
            "    token: dummy\n",
            encoding="utf-8",
        )
        env["KUBECONFIG"] = str(kc_path)
        start = time.monotonic()
        res2 = subprocess.run(
            ["bash", str(status_sh)],
            cwd=str(repo_root),
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=6,
            shell=False,
        )
        elapsed2 = time.monotonic() - start
        self.assertEqual(res2.returncode, 0, msg=res2.stderr)
        payload2 = json.loads(res2.stdout)
        self.assertFalse(payload2["cluster"]["reachable"])
        self.assertLess(elapsed2, 5.0)


if __name__ == "__main__":
    unittest.main()
