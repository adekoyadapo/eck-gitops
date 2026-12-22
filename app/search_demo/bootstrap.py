"""Idempotent index, template, ILM, and data-stream setup for local/ECE runs.

In Kubernetes (ECK GitOps / Helm / kubectl), a dedicated setup step creates
these objects before deploying `search-demo` under a least-privilege user, so
`APP_BOOTSTRAP_INDICES` remains disabled by default. On ECE, `search-demo` runs
locally against the deployment endpoint with `APP_BOOTSTRAP_INDICES=true` and
creates the same `orders` rollover alias and `logs-search-demo` data stream.
"""

from __future__ import annotations

import os
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from elasticsearch import Elasticsearch


def _perform(
    client: Any,
    method: str,
    path: str,
    body: dict[str, Any] | None = None,
    *,
    ignore_statuses: tuple[int, ...] = (),
) -> tuple[int, Any]:
    target = client.options(ignore_status=list(ignore_statuses)) if ignore_statuses and hasattr(client, "options") else client
    headers = {"accept": "application/vnd.elasticsearch+json; compatible-with=8"}
    if body is not None:
        headers["content-type"] = "application/vnd.elasticsearch+json; compatible-with=8"
    resp = target.perform_request(method, path, headers=headers, body=body)
    status = getattr(getattr(resp, "meta", None), "status", 200)
    data = getattr(resp, "body", resp)
    return int(status), data


def bootstrap_indices(client: Elasticsearch) -> None:
    orders_policy = os.environ.get("APP_ORDERS_ILM_POLICY", "orders-policy")
    logs_policy = os.environ.get("APP_LOGS_ILM_POLICY", "logs-search-policy")
    orders_write_index = os.environ.get("APP_ORDERS_WRITE_INDEX", "orders-000001")
    orders_alias = os.environ.get("APP_ORDERS_ALIAS", "orders")
    logs_stream = os.environ.get("APP_LOGS_DATA_STREAM", "logs-search-demo")

    orders_ilm_body: dict[str, Any] = {
        "policy": {
            "phases": {
                "hot": {
                    "actions": {
                        "rollover": {
                            "max_primary_shard_size": "50gb",
                            "max_docs": 2000,
                            "max_age": "1d",
                        }
                    }
                },
                "warm": {
                    "min_age": "2m",
                    "actions": {
                        "readonly": {},
                    },
                },
                "delete": {
                    "min_age": "14d",
                    "actions": {"delete": {}},
                },
            }
        }
    }
    logs_ilm_body: dict[str, Any] = {
        "policy": {
            "phases": {
                "hot": {
                    "actions": {
                        "rollover": {
                            "max_primary_shard_size": "10gb",
                            "max_age": "1d",
                        }
                    }
                },
                "warm": {
                    "min_age": "2m",
                    "actions": {"readonly": {}},
                },
                "delete": {
                    "min_age": "30d",
                    "actions": {"delete": {}},
                },
            }
        }
    }

    _perform(client, "PUT", f"/_ilm/policy/{orders_policy}", orders_ilm_body)
    _perform(client, "PUT", f"/_ilm/policy/{logs_policy}", logs_ilm_body)

    orders_template_body: dict[str, Any] = {
        "index_patterns": ["orders-*"],
        "template": {
            "settings": {
                "index": {
                    "number_of_shards": 1,
                    "auto_expand_replicas": "0-1",
                    "refresh_interval": "5s",
                    "lifecycle": {"name": orders_policy, "rollover_alias": orders_alias},
                }
            },
            "mappings": {
                "dynamic": "strict",
                "properties": {
                    "order_id": {"type": "keyword"},
                    "customer_id": {"type": "keyword"},
                    "status": {"type": "keyword"},
                    "amount": {"type": "scaled_float", "scaling_factor": 100},
                    "created_at": {"type": "date"},
                    "notes": {
                        "type": "text",
                        "fields": {"keyword": {"type": "keyword", "ignore_above": 256}},
                    },
                },
            },
        },
        "priority": 250,
        "_meta": {"description": "ECE/local search-demo orders (ILM alias rollover)"},
    }
    _perform(client, "PUT", "/_index_template/orders-template", orders_template_body)

    logs_template_body: dict[str, Any] = {
        "index_patterns": [logs_stream],
        "data_stream": {},
        "template": {
            "settings": {
                "index": {
                    "number_of_shards": 1,
                    "auto_expand_replicas": "0-1",
                    "mode": "standard",
                    "lifecycle": {"name": logs_policy},
                }
            },
            "mappings": {
                "dynamic": "strict",
                "properties": {
                    "@timestamp": {"type": "date"},
                    "message": {"type": "text"},
                    "event.action": {"type": "keyword"},
                    "event.category": {"type": "keyword"},
                    "event.outcome": {"type": "keyword"},
                    "service.name": {"type": "keyword"},
                },
            },
        },
        "priority": 500,
        "_meta": {"description": "Search demo logs data stream (priority > logs-* builtins)"},
    }
    _perform(client, "PUT", "/_index_template/logs-search-demo-template", logs_template_body)

    alias_status, alias_body = _perform(
        client, "GET", f"/_alias/{orders_alias}", ignore_statuses=(404,)
    )
    has_alias = (
        alias_status == 200
        and isinstance(alias_body, dict)
        and "error" not in alias_body
        and len(alias_body) > 0
    )
    if not has_alias:
        _perform(
            client,
            "PUT",
            f"/{orders_write_index}",
            {"aliases": {orders_alias: {"is_write_index": True}}},
            ignore_statuses=(400,),
        )

    ds_status, ds_body = _perform(
        client, "GET", f"/_data_stream/{logs_stream}", ignore_statuses=(404,)
    )
    streams = ds_body.get("data_streams", []) if isinstance(ds_body, dict) else []
    has_stream = ds_status == 200 and any(
        isinstance(s, dict) and s.get("name") == logs_stream for s in streams
    )
    if not has_stream:
        _perform(client, "PUT", f"/_data_stream/{logs_stream}", ignore_statuses=(400,))
