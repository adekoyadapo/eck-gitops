"""Offline tests for search-demo retry accounting."""

from __future__ import annotations

import unittest
from types import SimpleNamespace
from unittest.mock import patch

from search_demo.stats import StatsCollector
from search_demo.workloads import run_with_metrics


class ServiceUnavailableError(Exception):
    """Minimal Elasticsearch-like 503 exception."""

    def __init__(self) -> None:
        super().__init__("service unavailable")
        self.meta = SimpleNamespace(status=503)


class FakeElasticsearch:
    def __init__(self, failures: list[BaseException]) -> None:
        self._failures = iter(failures)
        self.calls = 0

    def search(self) -> dict[str, object]:
        self.calls += 1
        try:
            failure = next(self._failures)
        except StopIteration:
            return {"hits": {"hits": []}}
        raise failure


class RetryMetricsTest(unittest.TestCase):
    @patch("search_demo.workloads._backoff_seconds", return_value=0.0)
    def test_connection_and_503_failures_retry_then_succeed(self, _backoff: object) -> None:
        cases = (
            ("connection", lambda: ConnectionError("connection reset")),
            ("503", ServiceUnavailableError),
        )
        for label, failure_factory in cases:
            with self.subTest(label=label):
                stats = StatsCollector()
                client = FakeElasticsearch([failure_factory(), failure_factory()])

                succeeded = run_with_metrics(
                    stats,
                    "search",
                    client.search,
                    max_attempts=4,
                    retry_budget_s=10.0,
                )

                snapshot = stats.snapshot()
                self.assertTrue(succeeded)
                self.assertEqual(client.calls, 3)
                self.assertEqual(snapshot["totals"]["retried-ok"], 1)
                self.assertEqual(snapshot["totals"]["retry_attempts"], 2)
                self.assertEqual(snapshot["by_operation"]["search"]["retried-ok"], 1)

    @patch("search_demo.workloads._backoff_seconds", return_value=0.0)
    def test_non_retryable_error_is_not_retried(self, _backoff: object) -> None:
        stats = StatsCollector()
        client = FakeElasticsearch([ValueError("bad request")])

        succeeded = run_with_metrics(stats, "search", client.search, max_attempts=4)

        snapshot = stats.snapshot()
        self.assertFalse(succeeded)
        self.assertEqual(client.calls, 1)
        self.assertEqual(snapshot["totals"]["failed"], 1)
        self.assertEqual(snapshot["totals"].get("retry_attempts", 0), 0)

    @patch("search_demo.workloads._backoff_seconds", return_value=0.0)
    def test_exhausted_retries_count_as_one_failure(self, _backoff: object) -> None:
        stats = StatsCollector()
        client = FakeElasticsearch(
            [
                ConnectionError("connection reset"),
                ConnectionError("connection reset"),
                ConnectionError("connection reset"),
            ]
        )

        succeeded = run_with_metrics(
            stats,
            "search",
            client.search,
            max_attempts=3,
            retry_budget_s=10.0,
        )

        snapshot = stats.snapshot()
        self.assertFalse(succeeded)
        self.assertEqual(client.calls, 3)
        self.assertEqual(snapshot["totals"]["failed"], 1)
        self.assertEqual(snapshot["totals"]["retry_attempts"], 2)
        self.assertEqual(snapshot["error_classes"]["connection"], 1)


if __name__ == "__main__":
    unittest.main()
