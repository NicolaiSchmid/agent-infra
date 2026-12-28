# Observability: querying black's history

Black sends metrics and selected log metadata to the history host, an IONOS SE VPS (compose-services `nixos/hosts/history`; setup and
recovery in `compose-services nixos/hosts/history/README.md`). Agents query it over the tailnet,
from Atlas or the Mac:

| Store | Paths on `http://history.takaya-buri.ts.net:8427` | Query language |
|---|---|---|
| VictoriaMetrics | `/api/v1/query`, `/api/v1/query_range`, `/api/v1/series`, `/api/v1/labels`, `/api/v1/label/<name>/values`, `/api/v1/export`, `/api/v1/metadata`, `/api/v1/status/tsdb` | PromQL with VictoriaMetrics' extensions (MetricsQL) |
| Security and legacy VictoriaLogs | `/select/logsql/...` | LogsQL |
| Operational VictoriaLogs | `/operational/select/logsql/...` | LogsQL |

Port 8427 is read-only (vmauth passes only these paths, `compose-services nixos/hosts/history/query.nix`).
No UI, no public endpoint, no authentication beyond the tailnet policy: only
Atlas and the Mac reach the query port, and only black the stores' own
ports, where it writes (`tag:history`). Decided by
Nicolai Schmid on 2026-12-15.

The status pager keeps scraping `https://metrics.modusservice.com/metrics`
for alerts (`runbooks/black-metrics.md`); that endpoint has metrics only,
never logs. Logs can contain client content: raw error objects and function
log lines echo what a function received. They stay on black and the history
host (IONOS SE, bound to § 203 StGB) and never go to Cloudflare or any other
service; do not paste them into tickets, PRs or chats outside MODUS.

## How data gets there

| What | From | Shipper on black | Delay |
|---|---|---|---|
| Metrics | the collector's keyed endpoint, after its label denylist and cardinality guard | vmagent, every 15 s, remote write | seconds |
| Shipper metrics | vmagent and Vector themselves | vmagent | seconds |
| Journal | every unit on black | Vector | seconds |
| Container output | every Docker container on black (Convex backends, Garage, Traefik, executor and data databases, messages) | Vector | seconds |
| Convex function logs | `/api/stream_function_logs` of `june-prod` and `modus-gateway-prod` | one poller per deployment, through Vector | seconds |

## Coordinated cutover

1. First prepare history in compose-services. Allow black alone to reach
   TCP 9430 on the tailnet, keep security on 9428, and verify both stores,
   the read-only operational route, partition expiry and the separate backup.
   Stage June pager rules for the two new Vector component IDs. Keep the old
   rule until the switch. Check the independent admin access shipper is
   caught up before shortening the shared journal window.
2. Check the old `history` buffer is empty and delivery healthy before switching
   black. New sinks have fresh names. Never rename or replay a mixed queue
   into a new sink. Inventory any residual queue, old container maps, existing
   Docker files, raw poller cursors and historical snapshots as legacy data.
   They require separate disposition. This change does not erase them.
3. Recreate metrics containers with journald and verify the actual drivers
   for all containers. Docker keeps the old driver until recreation. The
   legacy json-file reader remains operational only. Size rotation alone
   cannot bound age. Check journal rotation, oldest archived file and disk
   usage after the switch. The mixed journal targets 180 days and 4 GiB.
   Whole-file vacuum, quiet periods and clock changes preclude an exact
   per-entry guarantee. Local raw messages can still contain client content.
4. Verify synthetic events with the queries below, checking the opposite
   store for absence over the same post-cutover interval. Verify both
   `up{job="history-logs",deployment="history"}` series (`store="security"`
   and `store="operational"`). Check the June pager detects missing or stale
   `history_operational_backup_last_success_timestamp_seconds` (daily 09 UTC)
   and `history_operational_expire_last_success_timestamp_seconds` (hourly)
   from `job="history"`. Security can be idle indefinitely.
5. On trouble keep routes isolated. Repair 9430 or pause shipping and
   monitor local capacity. Reverting to the old mixed configuration would
   put new operational events in long-lived storage.

vmagent evicts oldest metrics at 2 GiB. Vector drops newest security events
at 2 GiB. Operational events use a 4096-event memory buffer because a disk
queue has no age limit. Backpressure can delay the shared journal reader,
including security events. The independent admin access shipper continues.
During prolonged outages the journal can rotate, legacy Docker files can
disappear and Convex's in-memory ring can wrap. A restart can lose in-flight
events or cause replay. Count distinct execution hashes for retries.

## Label conventions

**Metrics** carry the same names and labels as metrics.modusservice.com
(`runbooks/black-metrics.md`, "What is exposed"):

- `deployment`: `june-prod`, `modus-gateway-prod` for Convex; `black` for
  the host, the collector and the shippers.
- `job`: `convex`, `hostnet`, `otelcol`, the collector's host metrics, or
  `shippers`; `shipper`: `vmagent` or `vector`.
- Convex histograms are `convex_local_backend_<name>_vmbucket{vmrange="<lo>...<hi>"}`,
  `_vmsum`, `_vmcount` (self-hosted Convex prefixes every metric); counters and histograms are stored as
  gauges holding cumulative values. `rate()` and `increase()` work on them
  and treat a backend restart as a reset. MetricsQL's `histogram_quantile`
  reads `vmrange` buckets directly.
- `history_backup_last_success_timestamp_seconds{store}`: when the nightly
  backup of each store last finished; `history_backup_repository_bytes`:
  the backup bucket's size, against its quota
  (`compose-services nixos/hosts/history/README.md`, "Backups").
- `deployment="history"`, `job="history"`: the history host's own disk,
  memory and OOM counters from its node exporter
  (`node_filesystem_avail_bytes`, `node_memory_MemAvailable_bytes`, ...),
  through black's collector, so they are on metrics.modusservice.com too
  (`compose-services nixos/hosts/history/README.md`, "Disk").

**Logs** have three stream fields, so a query that names them is fast:

| `source` | `stream` | Fields worth knowing |
|---|---|---|
| `journald` | unit or `host`, security process or `audit` | `PRIORITY`, `security` |
| `docker` | container name or `unknown` | journal priority or legacy output channel |
| `convex-function` | deployment | `udfType`, `kind`, `failed`, `executionTime`, `executionHash` |

`host` is always `black`. New messages are fixed categories. Only journal
audit transport, root SSH, sudo, su and Tailscale SSH metadata go to security.
Containers and unclassified events go to operational. Detailed admin evidence
still follows the independent 90-day path in `admin-access-log.md`. Execution
hashes support deduplication and remain linkable within a deployment.

## Metrics: PromQL over HTTP

```sh
vm=http://history.takaya-buri.ts.net:8427

# Is everything arriving?
curl -s "$vm/api/v1/query" --data-urlencode 'query=up' | jq '.data.result[] | [.metric.job, .metric.deployment, .value[1]]'

# p95 function latency per function type, June prod, last hour, 5-minute steps
curl -s "$vm/api/v1/query_range" \
  --data-urlencode 'query=histogram_quantile(0.95, sum by (vmrange, udf_type) (rate(convex_local_backend_udf_service_request_seconds_vmbucket{deployment="june-prod"}[5m])))' \
  --data-urlencode "start=$(date -d '1 hour ago' +%s)" --data-urlencode "end=$(date +%s)" --data-urlencode step=5m \
  | jq '.data.result[] | {udf_type: .metric.udf_type, values: [.values[][1]]}'

# Failed function runs per type in a window (status: success, error,
# developer_error, canceled)
curl -s "$vm/api/v1/query" \
  --data-urlencode 'query=sum by (udf_type, status) (increase(convex_local_backend_udf_service_request_seconds_vmcount{deployment="june-prod", status!="success"}[1h]))' \
  --data-urlencode "time=2026-12-15T14:00:00Z"

# Commit latency to SQLite, p99, both deployments
curl -s "$vm/api/v1/query" --data-urlencode \
  'query=histogram_quantile(0.99, sum by (vmrange, deployment) (rate(convex_local_backend_database_commit_seconds_vmbucket[10m])))'

# black: CPU iowait share and load
curl -s "$vm/api/v1/query" --data-urlencode \
  'query=sum(rate(system_cpu_time_seconds_total{state="wait"}[5m])) / sum(rate(system_cpu_time_seconds_total[5m]))'

# Which metrics exist, and their labels
curl -s "$vm/api/v1/label/__name__/values" | jq -r '.data[]' | grep '^udf_'
curl -s "$vm/api/v1/series" --data-urlencode 'match[]=convex_local_backend_http_handle_duration_seconds_vmcount{deployment="june-prod"}' | jq '.data[0]'
```

`time` and `start`/`end` take Unix seconds or RFC 3339. Queries run up to 5
minutes and return up to 120,000 points per series, enough for a leap year
at 5-minute steps.

## Logs: LogsQL over HTTP

```sh
history=http://history.takaya-buri.ts.net:8427
vl=$history/operational

# Failed function executions by hour
curl -s "$vl/select/logsql/query" --data-urlencode \
  'query=_time:1d {source="convex-function", stream="june-prod"} kind:Completion failed:true | stats by (_time:1h) count_uniq(executionHash) errors'

# Container activity
curl -s "$vl/select/logsql/query" --data-urlencode \
  'query=_time:1h {source="docker"} | stats by (stream) count() events'

# Security events
curl -s "$history/select/logsql/query" --data-urlencode \
  'query=_time:1h {source="journald"} security:true | stats by (stream) count() events'
```

Always bound `_time`: a query without it scans the whole history. Add
`| limit 100` while exploring.

## Delivery: is the history still receiving?

The pager reads these from metrics.modusservice.com (they are also in the
history itself, in full). Labels: `deployment="black"`, `job="shippers"`,
`shipper="vmagent"` or `"vector"`.

| Path | Sent | Failed | Backlog | Lost |
|---|---|---|---|---|
| Metrics (vmagent) | `vmagent_remotewrite_requests_total{status_code="2XX"}`, `vmagent_remotewrite_rows_pushed_after_relabel_total`, `vmagent_remotewrite_bytes_sent_total` | `vmagent_remotewrite_errors_total`, `vmagent_remotewrite_requests_total{status_code!="2XX"}`, `vmagent_remotewrite_retries_count_total`; reading the collector: `vm_promscrape_scrapes_failed_total` | `vmagent_remotewrite_pending_data_bytes` | buffer full, oldest evicted: `vm_persistentqueue_blocks_dropped_total`, `vm_persistentqueue_bytes_dropped_total`; rejected before buffering: `vmagent_remotewrite_packets_dropped_total`, `vmagent_remotewrite_samples_dropped_total` |
| Logs (Vector) | `vector_component_sent_events_total{component_id=~"history_security\|history_operational"}` | `vector_http_client_errors_total{component_id=~"history_security\|history_operational"}` (`error_kind`), `vector_http_client_responses_total{component_id=~"history_security\|history_operational", status!="200"}`, `vector_component_errors_total{component_id=~"history_security\|history_operational"}` | `vector_buffer_events{component_id=~"history_security\|history_operational"}`, `vector_buffer_byte_size{component_id=~"history_security\|history_operational"}` | `vector_buffer_discarded_events_total{component_id=~"history_security\|history_operational"}` |
| Function logs into Vector | `vector_component_received_events_total{component_id="convex"}` | the pollers' local journal (`journalctl -u 'convex-function-logs-*'` on black) | | |

Error and loss counters appear after their first event. `up{job="shippers"}`
is 0 when the collector cannot read a shipper.

## Azure Monitor later

Azure Monitor metrics of the Azure OpenAI deployments (requests, latency,
tokens, throttling) are not collected yet. They belong on the history host,
not on black: an exporter there (for example
`webdevops/azure-metrics-exporter`) with a read-only Azure identity
(Monitoring Reader on the AI account, june repository
`infra/cloud/llm/azure`; its credential root-only on the history host,
like the backup key), scraped by a small vmagent on the history host that writes to its
local VictoriaMetrics with `deployment="azure-openai"`. That is one new
module, `compose-services nixos/hosts/history/azure-monitor.nix`, imported from
`compose-services nixos/hosts/history/default.nix`. Nothing on black changes.
