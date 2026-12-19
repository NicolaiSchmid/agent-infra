# Observability: querying black's history

Every metric black's collector exposes and every log line black writes are
kept, for good, on the history host, an IONOS SE VPS (compose-services `nixos/hosts/history`; setup and
recovery in `compose-services nixos/hosts/history/README.md`). Agents query it over the tailnet,
from Atlas or the Mac:

| Store | Paths on `http://history.takaya-buri.ts.net:8427` | Query language |
|---|---|---|
| VictoriaMetrics | `/api/v1/query`, `/api/v1/query_range`, `/api/v1/series`, `/api/v1/labels`, `/api/v1/label/<name>/values`, `/api/v1/export`, `/api/v1/metadata`, `/api/v1/status/tsdb` | PromQL with VictoriaMetrics' extensions (MetricsQL) |
| VictoriaLogs | `/select/logsql/...` | LogsQL |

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

While the history host is unreachable, vmagent and Vector buffer on black's
disk, up to 2 GiB each, and send the backlog when it is back. When a buffer
is full they lose data differently, and count it (delivery counters,
below): vmagent drops the **oldest** buffered metrics to make room, so the
start of a long outage is missing; Vector drops the **newest** logs, so its
end is missing.
`hosts/black/history-shipping.nix` has the details.

Function logs are delivered at least once: in the rare case that Vector
took a batch but the poller missed the acknowledgement, the batch arrives
twice. Count `executionId` values (`count_uniq`), not lines.

Container output is read from Docker's log files with a saved position, so
output written while Vector is down ships once it is back (as long as
Docker has not rotated it away: 5 files of 20 MB per container). The first
start ships everything Docker still keeps. A container that is created and
removed again within about a second, or while Vector restarts, takes its
log file with it before Vector opens it; black's containers are long-lived
compose services, so this concerns one-off `docker run --rm` commands. Such
a container that lives only seconds between two refreshes of the name table
(every 30 s) keeps only its `container_id` in the history, without a name. A new
container's first lines may carry its short id instead of its name for up
to 30 seconds; every container's id, name and compose labels are logged
once when it is first seen (`{source="journald", stream="container-map"}`),
so `container_id` names those lines too.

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
| `journald` | the syslog identifier or unit (`sshd`, `convex-june-prod.service`, `kernel`) | `_SYSTEMD_UNIT`, `PRIORITY`, `_PID` |
| `docker` | the container name (`convex-june-prod-backend-1`) | `compose_project`, `compose_service`, `container_id`, `output` (`stdout` or `stderr`), `partial` (a line over 16 KiB, split by Docker into consecutive parts) |
| `convex-function` | the deployment (`june-prod`) | `identifier` (module:function), `udfType`, `kind` (`Completion`, `Progress`), `error`, `logLines`, `executionTime`, `requestId`, `executionId`, `cachedResult`, `caller` |

`host` is always `black`. `_msg` is the log line; for Convex function logs
it is `<identifier>` or `<identifier>: <error>`.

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
vl=http://history.takaya-buri.ts.net:8427

# June prod function errors in a window
curl -s "$vl/select/logsql/query" --data-urlencode \
  'query=_time:[2026-12-15T14:00:00Z, 2026-12-15T15:00:00Z] {source="convex-function", stream="june-prod"} error:*' \
  | jq -c '{t: ._time, fn: .identifier, error: .error}'

# Everything from one deployment's backend container around a moment
curl -s "$vl/select/logsql/query" --data-urlencode \
  'query=_time:[2026-12-15T14:02:00Z, 2026-12-15T14:08:00Z] {source="docker", stream="convex-june-prod-backend-1"} | sort by (_time)' \
  | jq -r '[._time, ._msg] | @tsv'

# One request across function logs (requestId from a log line or an error)
curl -s "$vl/select/logsql/query" --data-urlencode 'query=_time:1d requestId:"<request id>"'

# Error counts per function per hour, last day (distinct executions:
# function logs are delivered at least once, so count executionId, not lines)
curl -s "$vl/select/logsql/query" --data-urlencode \
  'query=_time:1d {source="convex-function", stream="june-prod"} kind:Completion error:* | stats by (_time:1h, identifier) count_uniq(executionId) errors'

# Kernel and OOM messages on black
curl -s "$vl/select/logsql/query" --data-urlencode 'query=_time:7d {source="journald"} "Out of memory" OR oom-kill'

# What is there
curl -s "$vl/select/logsql/streams" --data-urlencode 'query=_time:1d *'
curl -s "$vl/select/logsql/field_names" --data-urlencode 'query=_time:1h {source="convex-function"}'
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
| Logs (Vector) | `vector_component_sent_events_total{component_id="history"}` | `vector_http_client_errors_total{component_id="history"}` (`error_kind`), `vector_http_client_responses_total{component_id="history", status!="200"}`, `vector_component_errors_total{component_id="history"}` | `vector_buffer_events{component_id="history"}`, `vector_buffer_byte_size{component_id="history"}` | `vector_buffer_discarded_events_total{component_id="history"}` |
| Function logs into Vector | `vector_component_received_events_total{component_id="convex"}` | the pollers' journal (`stream:convex-function-logs-*` in the history, or `journalctl -u 'convex-function-logs-*'` on black) | | |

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
