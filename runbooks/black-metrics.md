# black metrics for the status checker

The MODUS status checker (`apps/status/` in NicolaiSchmid/june) scrapes
every metric black has, keeps the full history for analysis in its admin
dashboard, and alerts when a latency rises with statistical significance
(june repository, `.plans/2026-12-15-latency-monitoring.md`). black's part
is one endpoint:

```
GET https://metrics.modusservice.com/metrics
Authorization: Bearer <key>
```

It answers Prometheus text. Behind it is one OpenTelemetry Collector
(contrib 0.166.0) that every 15 seconds scrapes the Prometheus endpoints of
June's and the gateway's production Convex backends, all of black's host
figures and its own. Declared in `hosts/black/metrics.nix`,
`hosts/black/metrics/` and `hosts/black/traefik/dynamic/metrics-deny.yml`;
the two backends switch the endpoint on in
`hosts/black/convex/deployments.nix`. Decided by Nicolai Schmid on
2026-12-15: all metrics, full history.

## Data rule

Technical state only, never client data, as the status pages plan requires
("No client data leaves black", june repository,
`.plans/2026-12-09-status-pages.md`). Every metric name leaves black; labels
are where data could hide, so labels are guarded twice, both in
`hosts/black/metrics/otelcol.yaml`.

**1. The denylist.** Removed from every Convex metric
(`transform/convex`); series that only differed in a removed label are then
summed into one, so no count is lost or duplicated:

| Label | Where Convex sets it | Why it goes |
|---|---|---|
| `client_version` | `http_handle_duration_seconds` | Copied from the `Convex-Client` request header: any caller chooses its value |
| `version` | `client_version_unsupported_total` | The same header, on a rejected request |
| `.+_id`: `client_id`, `index_id`, `partition_id` | Isolate client hold time and pool counts, search index archives (cloud only), sync partitions | Identifiers. `partition_id` is only a small worker number, but the rule takes every label named like an id, including ones a later Convex version adds |
| `key` | MySQL persistence (not used here) | A storage key |

**2. Kept after review** (Convex source at `bb31399c`, the commit both
backend images are built from), each with a fixed, technical set of values:

| Labels | Values |
|---|---|
| `status`, `result`, `outcome`, `grpc_status`, `cache_status`, `cache_hit`, `hit` | Success, error kinds, HTTP and gRPC status codes |
| `udf_type`, `runtime`, `env_type`, `environment`, `state`, `inner_type`, `outer_type` | Query, mutation, action, HTTP action; V8 or Node; the function runner's states |
| `endpoint`, `method` | The matched route template of Convex's own API (`/api/query`, `/http/:user_http_action`, ...) and HTTP method, never a raw path: an unmatched request is `unknown` |
| `syscall`, `op` | The name of a Convex syscall or op (`1.0/db/get`, ...) |
| `table` | Table names from the June and gateway schemas (index cache, system table cleanup): names, no rows |
| `identity`, `inner_observed_identity`, `outer_observed_identity`, `has_user_identity` | The kind of caller (system, admin, user) and booleans, never who |
| `provider`, `algorithm`, `key_type` | The authentication provider configured on the deployment, JWT algorithms Convex recognizes, the deploy key's kind |
| `reason`, `family`, `type`, `kind`, `source`, `phase`, `operation`, `mode`, `purpose`, `limit`, `format`, `label`, `pool_name`, `service_name`, `component`, `metric`, `metric_name`, `instance_name`, `binary`, `system_udf_path` | Fixed names from Convex's code: rejection reasons, error families, cache and pool names, Convex's own system functions |
| Booleans (`cached`, `is_dynamic`, `is_system`, `is_system_index`, `is_test`, `is_paginated`, `is_bootstrapping`, `compressed`, `reused`, `optimistic`, `leader`, `tombstone`, `prev_rev`, `overlaps`, `filtered`, `prefix`) | true or false |
| Search and vector labels (`search_type`, `search_file_type`, `vector_index_type`, `index_type`, `index_update_type`, `filter_type`, `cluster`, `attribution`, `resolution`, `convex_deployment`) | Index kinds and sizes |
| `vmrange` | The bucket of a histogram (below) |

**3. The cardinality guard** (`cardinality_guardian`). A label that gains
more than 500 values in a day that it did not have the day before is removed
from that metric; the metric stays, and its series that only differed in
that label are merged. Every label above has a fixed set of values, which
it sees completely on its first day and never grows after; the largest,
`table`, stays below 500 (June's schema has 168 tables in `schema.ts` and a
few dozen in its modules). A label that carries ids or request data gains
new values every day, so it is removed once it passes 500 in a day, even if
no one has added it to the denylist yet.
`deployment`, `job`, `instance` and `vmrange` are never removed. The guard
can only merge gauges, so Convex's counters are exported as gauges holding
their cumulative value (below). Its own metrics are exported too:
`otelcol_processor_cardinality_labels_stripped` (count of removals) and
`otelcol_processor_cardinality_top_offenders` (`metric_name`, `label_key`).
For up to a minute after a strip the export holds both the merged series
and the old ones of that metric, until the old ones expire; a consumer
summing that metric skips it for the minute after `labels_stripped` rises.
A strip is itself an alarm: someone adds the label to the denylist.

Host labels are bounded by configuration instead: disks `nvme*` and
`zram*` (not atlas's 64 network block devices), real filesystems (`btrfs`,
`ext4`, `vfat`, `xfs`; overlay mounts are named after container layer
ids), network interfaces except `veth*` (named after containers, new on
every start; the Docker bridges `br-<network>` stay, named after networks
that live as long as their stack). The per-process scraper (process names,
command lines, owners) is not enabled; `system.processes.*` are counts.

Network counters come from a second, small collector (`hostnet`,
`metrics/otelcol-hostnet.yaml`) in black's own network namespace: inside the
main collector's container `/proc/net` shows only the container's
interfaces. It serves port 13302, which the firewall accepts only from the
project's `metrics0` bridge and drops on the tailnet; the main collector
reads it through `host.docker.internal` and exports it with the rest.

**Container pids.** The Convex backend containers' task count and pids
limit come from the Docker API (`docker_stats` in `otelcol.yaml`, decided
by Nicolai Schmid on 2026-12-29). The collector never sees the socket:
nginx (`metrics/docker-api.conf`, service `docker-api`, on an internal
network only the collector joins) passes GET and HEAD on `/_ping`,
`/version`, `/containers/json`, `/containers/<id>/json`,
`/containers/<id>/stats` and `/events`, and answers 403 to everything else.
nginx runs as its image's user with black's `docker` group, not as root.
The receiver reads every running container, and a container's inspection
carries its environment; the receiver exports none of it
(`env_vars_to_metric_labels` is not set), and `filter/containers` keeps
only `container.pids.count` and `container.pids.limit` of the containers
named `convex-<deployment>-backend-1`, labelled `deployment` and stripped of
every resource attribute (container ids, image digests). The collector
logs a one-time warning that the TCP connection to the Docker API is
unauthenticated; the connection never leaves the internal network.

Convex serves `/metrics` on both of its ports, ahead of any HTTP action.
Traefik's `convex-metrics-deny` router answers 403 for `/metrics` on every
public host, so no Convex hostname or custom domain exposes it. Only
`metrics.modusservice.com` routes it, to the collector, which requires the
key.

## What is exposed

| Source | Series | Notes |
|---|---|---|
| Convex, `deployment="june-prod"` and `"modus-gateway-prod"` | Every metric Convex has recorded since its last start | Labels as above |
| Convex histograms | `convex_local_backend_<name>_vmbucket{vmrange="<start>...<end>"}`, `_vmsum`, `_vmcount` (self-hosted Convex prefixes every metric) | Gauges holding cumulative counts. 18 log-spaced buckets per decade from 1e-9 to 1e18; only non-empty buckets appear. Count of observations at or above a bound = sum of the buckets whose start is at or above it |
| Convex counters | `<name>` (most end in `_total`) | Gauges holding the cumulative count |
| Both | Restart at zero when their backend restarts; a decrease is a reset | |
| Host, `deployment="black"` | `system_cpu_*` (time and utilization per CPU and state, frequency, counts, load averages), `system_memory_*` and `system_linux_memory_*` (usage, utilization, limit, hugepages, dirty, shared), `system_disk_*` (io, io_time, operations, operation_time, pending, merged, weighted_io_time), `system_filesystem_*`, `system_network_*` (io, packets, errors, dropped, connections, conntrack), `system_paging_*`, `system_processes_*` | Every metric of the scrapers, optional ones included |
| Convex backend containers, `deployment="june-prod"`, `"june-dev"`, `"modus-gateway-prod"`, `"modus-gateway-dev"` | `container_pids_count`, `container_pids_limit` | Every 30 seconds. The container's task (thread) count and its `pids_limit` (`hosts/black/convex/deployments.nix`); the slice's `TasksMax` is larger, so the container limit binds first |
| Collector, `deployment="black"` | `otelcol_*`: receiver, processor (refusals, cardinality guard), exporter, process | Their own types and labels; not through the Convex pipeline |
| Scrape health | `up`, `scrape_duration_seconds`, `scrape_samples_*`, `scrape_series_added`, `target_info` | `up{deployment="june-prod"}` 0 = that backend did not answer; `up{job="hostnet"}` 0 = no network counters |

Why the renaming: Convex exposes VictoriaMetrics histograms (`# TYPE <name>
vmhistogram`), which the Prometheus text parser rejects, failing the whole
scrape. nginx (`metrics/rewrite.conf`) rewrites that type line, and the
collector renames `_bucket`, `_sum` and `_count` to `_vmbucket`, `_vmsum`,
`_vmcount`, without which the three would be folded into one series and
the buckets lost. Checked with the pinned images on 2026-12-15.

## Series count and resources

From Convex's registrations at `bb31399c`: 622 metrics, of which 478 live
in crates a self-hosted SQLite backend runs (327 of all are histograms).
A series only appears once its backend has recorded it. If every one of
those 478 were recorded with the label combinations they can take and 25
non-empty buckets per histogram, one backend would expose about 44,000
series; June's busiest are `http_handle_duration_seconds` (route template
× method × status), `udf_op_seconds`, `udf_syscall_seconds`,
`sync_handle_message_seconds` and the per-table index cache histograms.
Expected in practice: 10,000 to 20,000 for June prod, fewer for the
gateway, about 1,000 for the host and the collector. Measure after the
switch: `curl -s -H "Authorization: Bearer $key" http://127.0.0.1:13300/metrics | grep -vc '^#'`.

Load test on 2026-12-15 with the pinned images: two fake backends of 46,000
series each (93,000 exported) peaked at 650 MiB resident while being
scraped, 64 ms per backend scrape, nothing refused. So the collector gets
896m (`GOMEMLIMIT` 720 MiB, memory limiter 720 MiB with a 144 MiB spike
allowance: above 576 MiB it refuses a scrape rather than grow), the
network sidecar 64m, two nginx 32m each, `metrics.slice` 1280M hard with no swap and
75% of one CPU, shared with the history shippers (vmagent 160M, Vector
192M, the two function log pollers 128M each). At the expected size the collector should sit near 250 to
300 MiB. All three are the first to go in a host-wide OOM.

## History

Everything this endpoint serves is also shipped every 15 seconds to the
history host (an IONOS SE VPS), together with black's logs
(`hosts/black/history-shipping.nix`, `runbooks/observability.md`). Metrics
are kept without expiry, logs one year (compose-services
`nixos/hosts/history/stores.nix`). The
shippers' delivery counters are part of this endpoint, so the pager can
alert when the history stops receiving (`runbooks/observability.md`,
"Delivery").
The history host's own disk, memory and OOM counters come here too
(`deployment="history"`, `job="history"`), read over the tailnet by the
hostnet collector from the host's node exporter
(`metrics/otelcol-hostnet.yaml`; `compose-services nixos/hosts/history/README.md`, "Disk"):
technical state only, a fixed list of names.

## Setup

1. DNS: an A and an AAAA record for `metrics.modusservice.com` to black in
   NicolaiSchmid/dns, before the switch, or Let's Encrypt's HTTP-01
   challenge fails.
2. Switch black (below). Setting `DISABLE_METRICS_ENDPOINT=false` recreates
   the `convex-june-prod` and `convex-modus-gateway-prod` backends: June prod
   is unavailable while its backend restarts (about a minute; open
   WebSocket clients reconnect, running actions are cut). Pick a quiet hour.
3. Hand the key to the checker, from the root of the june repository:

   ```sh
   ssh root@black black-metrics-key | pnpm --dir apps/status exec wrangler secret put BLACK_METRICS_KEY --config wrangler.pager.jsonc
   ```

   and set the pager's plain variable
   `BLACK_METRICS_URL=https://metrics.modusservice.com/metrics` in
   `apps/status/wrangler.pager.jsonc`.

## Deploy

```sh
ssh root@black "nixos-rebuild switch --flake github:NicolaiSchmid/agent-infra/<rev>#black"
```

## Verify

On black:

```sh
systemctl status black-metrics
key=$(black-metrics-key)
curl -s -H "Authorization: Bearer $key" http://127.0.0.1:13300/metrics | grep '^up{'
curl -s -H "Authorization: Bearer $key" http://127.0.0.1:13300/metrics | grep -c '_vmbucket{'
curl -s -H "Authorization: Bearer $key" http://127.0.0.1:13300/metrics | grep -vc '^#'
curl -s -H "Authorization: Bearer $key" http://127.0.0.1:13300/metrics | grep -E 'client_version=|_id="' | head   # nothing
curl -s -H "Authorization: Bearer $key" http://127.0.0.1:13300/metrics | grep '^container_pids_'   # next to: docker stats --no-stream --format '{{.Name}} {{.PIDs}}'
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:13300/metrics   # 401
docker stats --no-stream black-metrics-otelcol-1
```

From anywhere:

```sh
curl -s -o /dev/null -w '%{http_code}\n' https://metrics.modusservice.com/metrics          # 401
curl -s -o /dev/null -w '%{http_code}\n' https://apis.junepartner.com/metrics              # 403
curl -s -o /dev/null -w '%{http_code}\n' https://june-prod.convex.modusservice.com/metrics # 403
curl -s -o /dev/null -w '%{http_code}\n' https://inference.modusservice.com/metrics        # 403
```

Both Convex `up` series must be 1. A 0 means nginx cannot reach that
backend on `traefik-public`, the backend still has the endpoint off, or the
scrape failed to parse (the collector's log names the line).

## Rotate the key

The key file holds one key per line; the collector accepts any of them and
reloads the file when it changes (in place: the container mounts the
directory). So a rotation has no gap:

1. On black, add a new key on a line of its own:
   `openssl rand -hex 32 >> /var/lib/client-data/metrics/key/token`
2. Set the new key (the file's second line) as the checker's
   `BLACK_METRICS_KEY` and deploy the pager.
3. Remove the first line, so only the new key is left, and give the
   collector's user (10001) read access again, which `sed -i` drops:

   ```sh
   f=/var/lib/client-data/metrics/key/token
   sed -i 1d "$f" && chown root:10001 "$f" && chmod 0440 "$f"
   ```

   `black-metrics-key` prints the first line's key, so it prints the new
   one again. vmagent, which ships this endpoint to the history host, uses
   the first line too and restarts by itself whenever the file changes
   (`vmagent-history-key.path`), so it moves to the new key in this step
   without a gap.

Deleting the file and restarting `black-metrics` generates a fresh key,
with a gap until the checker has it.
