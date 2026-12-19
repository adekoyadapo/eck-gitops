"""Elasticsearch client factory (in-cluster TLS, no sniffing)."""

from __future__ import annotations

import os
from elasticsearch import Elasticsearch


def build_client() -> Elasticsearch:
    host = os.environ.get("ES_HOST", "es01-es-http.elastic-stack.svc.cluster.local")
    port = int(os.environ.get("ES_PORT", "9200"))
    user = os.environ.get("ES_USER", "elastic")
    password = os.environ.get("ES_PASSWORD", "")
    ca = os.environ.get("ES_CA_CERT", "/etc/elasticsearch/certs/ca.crt")
    timeout = float(os.environ.get("ES_REQUEST_TIMEOUT", "30"))
    max_retries = int(os.environ.get("ES_MAX_RETRIES", "3"))

    return Elasticsearch(
        hosts=[f"https://{host}:{port}"],
        basic_auth=(user, password),
        ca_certs=ca,
        verify_certs=True,
        sniff_on_start=False,
        sniff_on_node_failure=False,
        request_timeout=timeout,
        max_retries=max_retries,
        retry_on_timeout=True,
        retry_on_status={429, 502, 503, 504},
    )