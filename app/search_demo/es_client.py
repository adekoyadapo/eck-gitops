"""Elasticsearch client factory (in-cluster TLS by default; optional insecure TLS for ECE)."""

from __future__ import annotations

import os
from pathlib import Path
from typing import TYPE_CHECKING
from urllib.parse import urlparse

if TYPE_CHECKING:
    from elasticsearch import Elasticsearch


def is_truthy(value: str | None) -> bool:
    if value is None:
        return False
    return value.strip().lower() in ("1", "true", "yes", "on")


def resolve_verify_certs() -> bool:
    if is_truthy(os.environ.get("ES_INSECURE")):
        return False
    raw = os.environ.get("ES_VERIFY_CERTS")
    if raw is not None and raw.strip() != "":
        return raw.strip().lower() not in ("0", "false", "no", "off")
    return True


def resolve_target_url() -> tuple[str, str]:
    """Return (scheme, sanitized base URL without userinfo)."""
    es_url = (os.environ.get("ES_URL") or "").strip()
    if es_url:
        parsed = urlparse(es_url if "://" in es_url else f"https://{es_url}")
        scheme = (parsed.scheme or "https").lower()
        hostname = parsed.hostname or "localhost"
        if ":" in hostname and not hostname.startswith("["):
            host_part = f"[{hostname}]"
        else:
            host_part = hostname
        port_part = f":{parsed.port}" if parsed.port else ""
        base_path = parsed.path.rstrip("/")
        return scheme, f"{scheme}://{host_part}{port_part}{base_path}"

    scheme = (os.environ.get("ES_SCHEME") or "https").strip().lower()
    host = os.environ.get("ES_HOST", "es01-es-http.elastic-stack.svc")
    port = int(os.environ.get("ES_PORT", "9200"))
    return scheme, f"{scheme}://{host}:{port}"


def _resolve_password() -> str:
    pw_file = (os.environ.get("ES_PASSWORD_FILE") or "").strip()
    if pw_file:
        return Path(pw_file).read_text(encoding="utf-8").strip()
    return os.environ.get("ES_PASSWORD", "")


def build_client() -> Elasticsearch:
    from elasticsearch import Elasticsearch

    scheme, target = resolve_target_url()
    user = os.environ.get("ES_USER", "elastic")
    password = _resolve_password()
    ca = os.environ.get("ES_CA_CERT", "/etc/elasticsearch/certs/ca.crt")
    timeout = float(os.environ.get("ES_REQUEST_TIMEOUT", "30"))
    max_retries = int(os.environ.get("ES_MAX_RETRIES", "3"))
    verify_certs = resolve_verify_certs()

    kwargs: dict[str, object] = {
        "hosts": [target],
        "basic_auth": (user, password),
        "sniff_on_start": False,
        "sniff_on_node_failure": False,
        "request_timeout": timeout,
        "max_retries": max_retries,
        "retry_on_timeout": True,
        "retry_on_status": {429, 502, 503, 504},
    }
    if scheme == "https":
        if verify_certs:
            kwargs["ca_certs"] = ca
            kwargs["verify_certs"] = True
        else:
            kwargs["verify_certs"] = False
            kwargs["ssl_show_warn"] = False

    return Elasticsearch(**kwargs)
