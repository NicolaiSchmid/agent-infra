# black metrics for the status checker

The MODUS status checker (`apps/status/` in NicolaiSchmid/june) scrapes
latency and load figures from every deployment on a June turn's path and
alerts when one rises with statistical significance (june repository,
`.plans/2026-12-15-latency-monitoring.md`). black's part is one endpoint:

```
GET https://metrics.modusservice.com/metrics
Authorization: Bearer <key>
```

It answers Prometheus text. Behind it is one OpenTelemetry Collector
(contrib 0.166.0) that scrapes the Prometheus endpoints of June's and the
gateway's production Convex backends every 15 seconds and reads black's own
CPU, load, memory, disk and filesystem figures. Declared in
`hosts/black/metrics.nix`, `hosts/black/metrics/` and
`hosts/black/traefik/dynamic/metrics-deny.yml`; the two backends switch the
endpoint on in `hosts/black/convex/deployments.nix`. Decided by Nicolai
Schmid on 2026-12-15.

## Data rule

Technical state only, never client data, as the status pages plan requires
("No client data leaves black", june repository,
`.plans/2026-12-09-status-pages.md`). `hosts/black/metrics/otelcol.yaml`
holds the two allowlists that enforce it: the metric names that may leave
and the labels they may carry. Convex labels its metrics by function type,
runtime, status, HTTP route, syscall and rejection reason, never by
function arguments, ids, users or firms. A metric or label added to Convex
later stays on black until someone adds it to the allowlist in a reviewed
change.

Convex serves `/metrics` on both of its ports, ahead of any HTTP action.
Traefik's `convex-metrics-deny` router answers 403 for `/metrics` on every
public host, so no Convex hostname or custom domain exposes it. Only
`metrics.modusservice.com` routes it, to the collector, which requires the
key.

## What is exposed

| Series | Source | Labels |
|---|---|---|
| `udf_service_request_seconds`, `udf_queue_seconds`, `application_function_runner_{total,wait,run}_seconds`, `function_runner_begin_tx_seconds` | Convex: function latency, queue and permit wait | `deployment`, `status`, `udf_type`, `runtime`, `env_type` |
| `database_commit_{seconds,queue_seconds,client_seconds,persisted_seconds,persistence_write_seconds}`, `database_committer_full_total` | Convex: commit path to SQLite | `deployment`, `status` |
| `http_handle_duration_seconds` | Convex: HTTP handling per route | `deployment`, `endpoint`, `method`, `status` |
| `sync_mutation_queue_seconds`, `sync_query_invalidation_lag_seconds`, `database_subscription_invalidation_lag_seconds` | Convex: WebSocket sync and subscriptions | `deployment`, `status` |
| `scheduled_job_backlog_seconds` | Convex: age of the oldest runnable scheduled job | `deployment` |
| `udf_async_syscall_seconds`, `udf_fetch_seconds`, `node_executor_total_seconds`, `node_executor_cold_start_total` | Convex: syscalls, fetches, Node actions | `deployment`, `syscall`, `status`, `method` |
| `udf_{user,system}_timeout_total`, `udf_execute_full_total`, `udf_rejected_before_execution_total`, `application_function_runner_wait_timeout_total` | Convex: timeouts and rejections | `deployment`, `reason`, `udf_type` |
| `up`, `scrape_duration_seconds` | Collector: whether each backend answered | `deployment`, `job`, `instance` |
| `target_info` | Collector: one per backend, the scrape target | `job`, `instance`, `server_address`, `server_port`, `url_scheme` |
| `system_cpu_time_seconds_total` (summed over CPUs), `system_cpu_load_average_{1m,5m,15m}`, `system_cpu_logical_count` | black | `deployment="black"`, `state` |
| `system_memory_usage_bytes` | black | `state` |
| `system_disk_{io,io_time,operations,operation_time,pending_operations,merged}_*` | black, `nvme0n1` and `nvme1n1` | `device`, `direction` |
| `system_filesystem_usage_bytes`, `system_filesystem_inodes_usage` | black, `/` | `device`, `mountpoint`, `state`, `type` |

Convex histograms come with `_bucket`, `_sum` and `_count`. A series appears
only once Convex has recorded it at least once since its last start.

## Setup

1. DNS: an A and an AAAA record for `metrics.modusservice.com` to black in
   NicolaiSchmid/dns, before the switch, or Let's Encrypt's HTTP-01
   challenge fails.
2. Switch black (below). Setting `DISABLE_METRICS_ENDPOINT=false` recreates
   the `convex-june-prod` and `convex-modus-gateway-prod` backends: June prod
   is unavailable while its backend restarts (about a minute; open
   WebSocket clients reconnect, running actions are cut). Pick a quiet hour.
3. Hand the key to the checker:

   ```sh
   ssh root@black black-metrics-key | pnpm --dir apps/status exec wrangler secret put BLACK_METRICS_KEY --config wrangler.pager.jsonc
   ```

   (run from the root of the june repository) and set the pager's plain
   variable `BLACK_METRICS_URL=https://metrics.modusservice.com/metrics` in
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
curl -s -H "Authorization: Bearer $key" http://127.0.0.1:13300/metrics | grep -c '^udf_service_request_seconds_bucket'
curl -s -H "Authorization: Bearer $key" http://127.0.0.1:13300/metrics | grep '^up{'
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:13300/metrics   # 401
```

From anywhere:

```sh
curl -s -o /dev/null -w '%{http_code}\n' https://metrics.modusservice.com/metrics        # 401
curl -s -o /dev/null -w '%{http_code}\n' https://apis.junepartner.com/metrics            # 403
curl -s -o /dev/null -w '%{http_code}\n' https://june-prod.convex.modusservice.com/metrics # 403
curl -s -o /dev/null -w '%{http_code}\n' https://inference.modusservice.com/metrics      # 403
```

Both `up` series must be 1. A 0 means the collector cannot reach that
backend on `traefik-public`, or the backend still has the endpoint off.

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
   one again.

Deleting the file and restarting `black-metrics` generates a fresh key,
with a gap until the checker has it.

## Resources

The collector runs in `metrics.slice` (160M hard, a quarter of one CPU),
outside `client-data.slice`, with a container limit of 128m and the
collector's own memory limiter at 96 MiB. The first to go in a host-wide
OOM.
