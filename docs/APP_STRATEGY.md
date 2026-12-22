# Search demo app — index, ILM, and shard strategy

This document explains how the in-cluster `search-demo` workload maps to Elasticsearch capacity on the **3-node** ECK GitOps demo cluster (`master`, `data`, `ingest` on each node). Numbers are **scaled down** for k3d; production-scale equivalents are noted inline.

## Goals

- Continuous **write + search** traffic during rolling Stack upgrades (`8.19.5 → 8.19.26 → 9.x`).
- Indices named `orders-*` and `logs-*` so SLM policy `eck-gitops-critical` (`logs-*`, `orders-*`) and gate0 doc-count checks stay valid.
- Doc-count baselines use **`traffic.sh pause`** (quiesce writes) before snapshot/compare — moving loads otherwise drift counts.

## Orders (`orders` write alias → `orders-000001`, …)

| Setting | Demo (k3d) | Production guidance |
|--------|------------|------------------------|
| Primaries | 3 (one per node) | 3–6 tied to data-node count |
| Replicas | 1 | 1+ for HA |
| `total_shards_per_node` | 3 | Must fit 3×(P+R) with ECK `k8s_node_name` awareness on 3 nodes |
| `refresh_interval` | 5s | 5–30s for bulk-heavy pipelines |
| Mapping | `dynamic: strict` | Prevent mapping leaks in shared clusters |
| Rollover | `max_docs: 2000`, `max_age: 1d` | `max_primary_shard_size: 50gb` typical hot phase |
| Warm | forcemerge, shrink → 1 shard, readonly | Reduce heap for old tiers |
| Delete | 14d demo / policy | Compliance-driven retention |

ILM policy: **`orders-policy`**. Rollover uses the **`orders`** alias (`is_write_index` on the latest generation).

## Logs (`logs-search-demo` data stream)

| Setting | Demo | Production guidance |
|--------|------|------------------------|
| Template priority | **500** | Must exceed bundled `logs-*-*` (~100) without replacing default `logs` DS |
| Shards | 1 primary, 1 replica | Scale with ingest rate |
| `index.mode` | `standard` | Explicit for 9.x |
| Rollover | `max_age: 1d`, 10gb cap | Time + size gates |
| Delete | 30d demo | Hot/warm/cold per observability SLO |

ILM policy: **`logs-search-policy`**.

## Application connectivity

- **In-cluster** HTTPS to `<ES_NAME>-es-http.<stack-ns>.svc:9200`.
- CA from ECK `*-es-http-certs-public` (`ca.crt`).
- Least-privilege user **`search_demo`** (role `search_demo_app`) created by `scripts/app_setup.sh`; password in `generated/` only.
- Python client: no sniffing, retries on `429,502,503,504`, timeouts, Service DNS for node restart survival.
- **Operator access** through ingress-nginx at
  `http://search.<HOST_IP_DASHED>.sslip.io/stats` and `/healthz`. Run `make urls` for the
  resolved host or `make creds` for the full access table.

## Live retry drill

To exercise retries during peak traffic, capture app statistics, delete one Elasticsearch
data pod, wait for ECK to replace it, and compare the counters:

```bash
export RUN_ID="retry-drill-$(date +%Y%m%d-%H%M%S)"
make traffic-peak
bash scripts/traffic.sh snapshot retry-before

ES_POD="$(kubectl --context "${KUBECONTEXT:-k3d-eck-gitops}" -n elastic-stack \
  get pods -l elasticsearch.k8s.elastic.co/cluster-name=es01 \
  -o jsonpath='{.items[0].metadata.name}')"
kubectl --context "${KUBECONTEXT:-k3d-eck-gitops}" -n elastic-stack delete pod "$ES_POD"
kubectl --context "${KUBECONTEXT:-k3d-eck-gitops}" -n elastic-stack \
  wait elasticsearch/es01 --for=jsonpath='{.status.health}'=green --timeout=10m

bash scripts/traffic.sh snapshot retry-after
bash scripts/traffic.sh report retry-before retry-after
```

The report should show a positive `retry_attempts_delta` and, when a retry succeeds,
`retried_ok_delta`. Pod deletion is intentionally a live-cluster drill; `make test-app`
covers the same retry accounting offline and deterministically.

## Traffic modes (ConfigMap `search-app-traffic`)

| Mode | Approx. aggregate rate | Purpose |
|------|-------------------------|---------|
| `peak` | ~30 writes/s, ~60 searches/s | Upgrade / load windows |
| `offpeak` | ~3 writes/s, ~6 searches/s | Background resilience (non-zero) |
| `pause` | 0 | Gate0 baselines, restore drill comparisons |

Mode is re-read every **5s** from the mounted ConfigMap; `scripts/traffic.sh` patches the same key contract other workers rely on.