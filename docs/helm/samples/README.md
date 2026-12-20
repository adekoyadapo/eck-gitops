# Samples from real upgrades

These files were written on 20 December 2026 by two runs on the `eck-helm` cluster (ECK
operator 3.6.0, three masters, three data nodes, one Kibana):

- `make helm-patch`, run `20261220-160725`: 8.19.5 → 8.19.26, app traffic off-peak.
- `make helm-upgrade APP_DURING_UPGRADE=peak`, run `20261220-161859`: 8.19.26 → 9.4.10,
  app traffic at peak.

They are copies of the run files and the flow events, unedited. None of them holds a
secret: the status of the Elasticsearch resource has names, versions, phases and
messages only.

| File | What it is |
| --- | --- |
| `es-status-major-8.19.26-to-9.4.10.jsonl`, `es-status-patch-8.19.5-to-8.19.26.jsonl` | One line each time the operator's status of `es01` changed during the roll: `phase`, `health`, `availableNodes`, `version`, `conditions`, `inProgressOperations`, and Kibana's version and health at that moment |
| `es-status-raw-major-8.19.26-to-9.4.10.jsonl` | The same moments of the major upgrade with `.status` of the Elasticsearch resource exactly as the API returned it, plus `metadata.generation` and `spec.version` |
| `restart-order-major-8.19.26-to-9.4.10.tsv`, `restart-order-patch-8.19.5-to-8.19.26.tsv` | The order in which the operator restarted the nodes: when each pod went down, when the node was back in the cluster, and whether it was the elected master when it went down |
| `flow-notes-major-8.19.26-to-9.4.10.jsonl` | The `note` events of the major upgrade in `generated/flow/events.jsonl` (`actor=eck-operator`, `target=<pod>`) |

Times are UTC. The watcher polls every two seconds, so a time can be up to two seconds
after the event.

What to read in them (major upgrade):

- `inProgressOperations.upgrade.nodes` holds only nodes of the node set that is being
  upgraded and that have not come back yet. `DELETED` ("Deleting pod for rolling
  upgrade") is the node being restarted. `PENDING` is a node waiting for its turn, with
  `predicate: do_not_restart_healthy_node_if_MaxUnavailable_reached` while another node
  is away. The list is empty while the very first node, `es01-es-data-2`, is away
  (22:19:24 to 22:20:16); it first appears at 22:20:19 with the two data nodes that are
  left.
- `version` (`status.version`) is the lowest version among the running nodes. It stays at
  8.19.26 until `es01-es-master-0`, the last node, has gone down at 22:27:41, and shows
  9.4.10 from 22:28:36.
- `RunningDesiredVersion` turns `True` at 22:28:36 while `es01-es-master-0` is still
  away; the resource is `Ready` with six nodes at 22:29:18.
- `availableNodes` is 5 on every line until the end. `health` moves between green and
  yellow, and is `unknown` for a few seconds at 22:26:56 while the masters elect.
- Kibana stays on 8.19.26 and green until 22:28:36, is red while its pod is replaced, and
  answers on 9.4.10 at 22:29:24. In the patch upgrade the operator replaced Kibana at
  once instead: its version shows 8.19.26 at 22:08:32, three seconds after the first
  Elasticsearch node went down.
- `es01-es-master-2` was the elected master when it was restarted. The cluster then
  elected `es01-es-master-0`, which was restarted last, also while elected. In the patch
  upgrade it was `es01-es-master-1` and then `es01-es-master-0`.
