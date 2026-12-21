# Ships everything black's metrics endpoint exposes, and black's logs, to the
# history host, an IONOS SE VPS (compose-services nixos/hosts/history; runbooks/observability.md). Both run
# in metrics.slice (metrics.nix) with hard limits of their own, and buffer on
# disk, bounded, while the history host is unreachable: black's disk is the
# one thing they must not fill.
#
# Metrics: vmagent (the pinned VictoriaMetrics package) scrapes the
# collector's own keyed endpoint on loopback, exactly what
# metrics.modusservice.com serves after the label denylist and cardinality
# guard, every 15 s, and remote-writes it to VictoriaMetrics. Not the
# collector's own remote-write exporter: its write-ahead log has no size
# bound. It also ships its own and Vector's metrics.
#
# Logs: Vector reads the journal, every Docker container's log file, and the
# function logs of June's and the gateway's production Convex backends,
# which a small poller per deployment (metrics/convex-function-logs.py) takes
# from the backend's log stream with a read-only admin key, minted once per
# deployment from its instance secret (convex/read-only-key.py): the backend
# refuses that key every deploy, write, mutation, action, import, new export
# and environment change, so a compromised poller cannot change a deployment.
# It can still read what a read-only key reads (data, environment variables,
# existing exports; runbooks/convex-scoped-keys.md). The keys stay on black:
# each poller gets a checked copy of its key in its runtime directory, and
# sends it only to its backend on loopback. Logs can carry client content; they go
# only to the history host (a § 203 provider), never to the public metrics
# endpoint.
#
# vmagent reads the collector's key from black-metrics' key file (first
# line) and restarts when it changes, so a rotation never leaves it behind.
#
# Delivery counters for the pager (vmagent's and Vector's) reach
# metrics.modusservice.com through the collector (metrics/otelcol.yaml,
# prometheus/shippers); names in runbooks/observability.md. The history
# host's own disk and memory come the same way, through the hostnet
# collector (metrics/otelcol-hostnet.yaml).
#
# Backups of the history host: a bucket on this host's Garage with a size
# quota and a key for that bucket only (history-backup-garage), reached from
# the history host over the tailnet through a TCP proxy to Garage's
# loopback port (history-backup-garage-proxy). The history host encrypts
# with restic before anything leaves it; black never has the password
# (compose-services nixos/hosts/history/backup.nix).
{stateDir}: {
  config,
  lib,
  pkgs,
  ...
}: let
  history = import ./history-ports.nix;
  backupKeyFile = "${stateDir}/secrets/history-backup-garage.env";
  inherit (import ./convex/deployments.nix) deployments;
  ports = {
    # The collector's keyed endpoint (metrics.nix), loopback.
    collector = 13300;
    # Vector's HTTP source for the pollers, loopback.
    vectorIngest = 13303;
    # Vector's and vmagent's own metrics; the collector reads them from its
    # container through host-gateway, so they listen beyond loopback and the
    # firewall admits them from the metrics0 bridge only.
    vectorMetrics = 13304;
    vmagent = 13305;
  };
  # Bounded disk buffers on black's root disk (96 % full on 2026-12-15).
  metricsBufferBytes = "2GiB";
  logsBufferBytes = 2 * 1024 * 1024 * 1024;
  shipped = ["june-prod" "modus-gateway-prod"];

  keyFile = "${stateDir}/metrics/key/token";
  # The first line of the collector's key file (one key per line, the first
  # is always valid; runbooks/black-metrics.md, "Rotate the key"), copied at
  # every start; vmagent-history-key.path restarts vmagent when the file
  # changes.
  vmagentKey = "/run/vmagent-history/metrics-key";
  copyKey = pkgs.writeShellScript "vmagent-history-key" ''
    set -eu
    umask 077
    ${pkgs.gawk}/bin/awk 'NF && $1 !~ /^#/ { printf "%s", $1; exit }' ${keyFile} > ${vmagentKey}.tmp
    ${pkgs.coreutils}/bin/chown vmagent-history: ${vmagentKey}.tmp
    ${pkgs.coreutils}/bin/mv ${vmagentKey}.tmp ${vmagentKey}
  '';
  scrapeConfig = (pkgs.formats.yaml {}).generate "vmagent-scrape.yaml" {
    global.scrape_interval = "15s";
    scrape_configs = [
      {
        job_name = "black";
        # Keep the collector's own job, instance and deployment labels.
        honor_labels = true;
        static_configs = [{targets = ["127.0.0.1:${toString ports.collector}"];}];
        authorization.credentials_file = vmagentKey;
        scrape_timeout = "12s";
        # The collector's copy of the shippers' delivery counters is for the
        # pager; the history gets them in full from the job below. The
        # collector's own scrape health of the shippers (up, scrape_*) stays:
        # it is the pager's view, over the Docker bridge.
        metric_relabel_configs = [
          {
            source_labels = ["job" "__name__"];
            regex = "shippers;(vmagent|vm|vector)_.*";
            action = "drop";
          }
        ];
      }
      {
        job_name = "shippers";
        static_configs = [
          {
            targets = ["127.0.0.1:${toString ports.vmagent}"];
            labels = {
              deployment = "black";
              shipper = "vmagent";
            };
          }
          {
            targets = ["127.0.0.1:${toString ports.vectorMetrics}"];
            labels = {
              deployment = "black";
              shipper = "vector";
            };
          }
        ];
      }
    ];
  };

  containersCsv = "/run/vector-containers/containers.csv";
  containersTable = pkgs.writeShellApplication {
    name = "vector-containers";
    runtimeInputs = [config.virtualisation.docker.package pkgs.coreutils pkgs.diffutils pkgs.systemd pkgs.util-linux];
    text = ''
      dir=$(dirname ${containersCsv})
      state=/var/lib/vector-containers
      mkdir -p "$dir" "$state"
      tmp=$(mktemp "$dir/.containers.XXXXXX")
      echo "id,name,project,service" > "$tmp"
      if ! docker ps -a --no-trunc --format '{{.ID}},{{.Names}},{{.Label "com.docker.compose.project"}},{{.Label "com.docker.compose.service"}}' >> "$tmp"; then
        # Docker not up yet: keep the table there is (or an empty one, so
        # Vector starts); the timer fills it in.
        if [ -e ${containersCsv} ]; then rm -f "$tmp"; exit 0; fi
      fi
      chmod 0644 "$tmp"
      if cmp -s "$tmp" ${containersCsv}; then rm -f "$tmp"; else mv "$tmp" ${containersCsv}; fi

      if [ "''${1:-}" = --starting ]; then
        # Vector is about to start and load this table.
        cp ${containersCsv} "$dir/loaded.csv"
        exit 0
      fi

      # Every container not logged before, into the journal and so into the
      # history: a lasting id-to-name record for the lines a new container
      # wrote before this table knew it (runbooks/observability.md).
      touch "$state/logged"
      new=$(comm -13 <(sort "$state/logged") <(tail -n +2 ${containersCsv} | sort))
      if [ -n "$new" ]; then
        while IFS=, read -r id name project service; do
          logger -t container-map "container_id=$id name=$name project=$project service=$service"
        done <<<"$new"
      fi
      # Only containers that still exist: the registry stays as small as
      # the container list.
      tail -n +2 ${containersCsv} | sort > "$state/logged.tmp"
      mv "$state/logged.tmp" "$state/logged"

      # Vector loads the table when it starts (a reload by signal cannot
      # be confirmed), and its start records what it loaded (--starting):
      # until a start succeeds with this table, every run tries again.
      # Restarting is safe: every source resumes from its position.
      if ! cmp -s ${containersCsv} "$dir/loaded.csv"; then
        systemctl try-restart vector.service
      fi
    '';
  };

  poller = pkgs.writers.writePython3Bin "convex-function-logs" {
    flakeIgnore = ["E501"];
  } (builtins.readFile ./metrics/convex-function-logs.py);

  countOom = pkgs.writeShellScript "convex-function-logs-oom" ''
    [ "''${SERVICE_RESULT:-}" = oom-kill ] || exit 0
    f="$STATE_DIRECTORY/oom-kills"
    n=$(${pkgs.coreutils}/bin/cat "$f" 2>/dev/null || echo 0)
    echo $((n + 1)) > "$f"
  '';

  # Read-only admin keys (convex/read-only-key.py), root's 0600 files beside
  # the full ones (convex.nix). Only the instance secret is needed, not the
  # running backend, so a deployment's reload never has to mint it.
  readOnlyKey = pkgs.writers.writePython3Bin "convex-read-only-key" {
    libraries = [pkgs.python3Packages.cryptography];
    flakeIgnore = ["E501"];
  } (builtins.readFile ./convex/read-only-key.py);
  readOnlyKeyFile = name: "${stateDir}/secrets/convex-${name}-read-only-key";
  envFile = name: "${stateDir}/secrets/convex-${name}.env";
  # On every start of the poller, automatic restarts included, root ("+",
  # the instance secret is root's) reads the key file once, checks that it
  # is a read-only key this instance secret issued, never a full one copied
  # over it, and hands exactly those bytes to the poller in its runtime
  # directory. Not LoadCredential: systemd loads a credential again for each
  # command, so a check in ExecStartPre would not cover what ExecStart gets.
  pollerKey = name: "/run/convex-function-logs-${name}/admin-key";
  installReadOnlyKey = name: "+${readOnlyKey}/bin/convex-read-only-key --install ${name} ${envFile name} ${readOnlyKeyFile name} ${pollerKey name}";

  # Black's alerts go to June's prod deployment (scripts/june-alert.py), for
  # both pollers, as data-db.nix's do: a poller that stays failed (its start
  # limit hit) reports "firing"; June dedupes, writes the text and alerts its
  # operators. A failed key unit is covered too: the poller only wants it, so
  # its key check then fails every start until the limit. A stamp per unit,
  # written before the firing is sent (so a firing June took without
  # confirming is resolved too), tells the poller's next start to report
  # "resolved"; without one that sends nothing. Both reports of a unit hold
  # its lock, so a recovery never checks the stamp while the firing is still
  # on its way.
  alertStamps = "/var/lib/function-logs-alerts";
  alertUnit = description: script: {
    inherit description script;
    after = ["network-online.target"];
    wants = ["network-online.target"];
    path = [pkgs.python3 pkgs.coreutils config.systemd.package];
    serviceConfig = {
      Type = "oneshot";
      UMask = "0077";
      # A report June did not take is retried: a failed poller stays
      # stopped, so nothing else would ever report it again.
      Restart = "on-failure";
      RestartSec = 60;
    };
    unitConfig.StartLimitIntervalSec = 0;
    scriptArgs = "%i";
  };
  lock = ''
    mkdir -p ${alertStamps}
    exec 9>"${alertStamps}/$1.lock"
    ${pkgs.util-linux}/bin/flock 9
  '';
  failureAlert = alertUnit "Report to June that function-log unit %i failed" ''
    ${lock}
    # A retry after the unit already recovered reports nothing. A failed
    # query fails this unit (set -e), which retries it.
    state=$(systemctl show -P ActiveState "$1")
    [ "$state" = failed ] || exit 0
    echo "<2>Function-log unit $1 failed; Convex function logs no longer reach the history host. See runbooks/convex-scoped-keys.md" >&2
    # Stamp first: a firing June took but did not confirm (a lost response)
    # still gets its resolved; a resolved June never opened changes nothing.
    touch "${alertStamps}/$1.firing"
    python3 ${../../scripts/june-alert.py} june-prod function-logs "$1" firing
  '';
  recoveredAlert = alertUnit "Report to June that function-log unit %i recovered" ''
    ${lock}
    stamp="${alertStamps}/$1.firing"
    [ -e "$stamp" ] || exit 0
    # Only a poller that is running, or finishing the start whose
    # ExecStartPost asked for this, has recovered. Stopped, failed again or
    # in an automatic restart: the stamp stays for its next successful start.
    active=$(systemctl show -P ActiveState "$1")
    sub=$(systemctl show -P SubState "$1")
    case "$active/$sub" in
      active/* | activating/start-post) ;;
      *) exit 0 ;;
    esac
    python3 ${../../scripts/june-alert.py} june-prod function-logs "$1" resolved
    rm -f "$stamp"
  '';

  pollerService = name: {
    "convex-${name}-read-only-key" = {
      description = "Read-only admin key for Convex ${name}'s log poller";
      after = ["convex-provision.service"];
      wants = ["convex-provision.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        UMask = "0077";
      };
      # Mints only; the poller checks the key on each of its own starts
      # (installReadOnlyKey).
      script = ''
        file=${readOnlyKeyFile name}
        if [ ! -s "$file" ]; then
          ${readOnlyKey}/bin/convex-read-only-key ${name} ${envFile name} > "$file.tmp"
          mv "$file.tmp" "$file"
        fi
      '';
    };
    "convex-function-logs-${name}" = {
      description = "Ship ${name}'s Convex function logs to the history host";
      wantedBy = ["multi-user.target"];
      after = ["convex-${name}.service" "vector.service" "convex-${name}-read-only-key.service"];
      # Wants, not Requires: a failed key unit must fail the poller's own
      # start (its key check), so the poller's alert covers it.
      wants = ["convex-${name}-read-only-key.service"];
      unitConfig = {
        # Fires once the poller stays failed: RestartMode=direct keeps its
        # automatic restarts out of the failed state, so only the start limit
        # (ten starts in ten minutes, a refused key or a crash loop at the 10 s
        # RestartSec) ends in it. Then it stays stopped until an operator
        # starts it (runbooks/convex-scoped-keys.md).
        StartLimitIntervalSec = 600;
        StartLimitBurst = 10;
        OnFailure = ["function-logs-failed@%n.service"];
      };
      serviceConfig = {
        # A start that got its checked key resolves an open alert of this
        # unit; "-": a failed report never stops the poller.
        ExecStartPost = "-+${config.systemd.package}/bin/systemctl start --no-block function-logs-recovered@%n.service";
        RestartMode = "direct";
        ExecStart = "${poller}/bin/convex-function-logs ${name} http://127.0.0.1:${toString deployments.${name}.cloudPort} http://127.0.0.1:${toString ports.vectorIngest}/";
        ExecStartPre = installReadOnlyKey name;
        RuntimeDirectory = "convex-function-logs-${name}";
        RuntimeDirectoryMode = "0700";
        # Only a kill by the memory limit counts towards skipping a backlog
        # (metrics/convex-function-logs.py); restarts and errors do not.
        ExecStopPost = "${countOom}";
        DynamicUser = true;
        StateDirectory = "convex-function-logs-${name}";
        Restart = "always";
        RestartSec = 10;
        Slice = "metrics.slice";
        MemoryMax = "128M";
        CPUQuota = "10%";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        RestrictAddressFamilies = ["AF_INET" "AF_INET6"];
      };
    };
  };
in {
  services.vector = {
    enable = true;
    journaldAccess = false;
    settings = {
      data_dir = "/var/lib/vector";
      # Container id to name and compose labels, written by vector-containers
      # (below) whenever the set of containers changes.
      enrichment_tables.containers = {
        type = "file";
        file = {
          path = containersCsv;
          encoding.type = "csv";
        };
        schema = {
          id = "string";
          name = "string";
          project = "string";
          service = "string";
        };
      };
      sources = {
        journald = {
          type = "journald";
          # First start: from now, not the 1.5 GB already in the journal.
          # After that the checkpoint in data_dir resumes.
          since_now = true;
          # Across reboots from the checkpoint, so a crash's last lines
          # still ship.
          current_boot_only = false;
        };
        # Docker's json-file logs, read as files: Vector keeps its position
        # in each (data_dir), so output written while Vector is down ships
        # after it, and a file it has not seen (a new container, a rotation
        # while it was down) is read from its start. The first start
        # therefore ships everything Docker still keeps (at most 5 files of
        # 20 MB per container). Containers on the journald driver
        # (messages) have no such files; they come from the journal.
        docker = {
          type = "file";
          include = ["/var/lib/docker/containers/*/*-json.log*"];
          read_from = "beginning";
          # Files are read fairly, not oldest first: one busy container must
          # not hold up the others until Docker rotates their output away.
          # Let go of a rotated file after 2 minutes, so a file Docker
          # deleted keeps its space (at most one 20 MB file per container)
          # only briefly on black's full disk.
          rotate_wait_secs = 120;
          max_line_bytes = 2000000;
        };
        convex = {
          type = "http_server";
          address = "127.0.0.1:${toString ports.vectorIngest}";
          decoding.codec = "json";
          framing.method = "newline_delimited";
        };
        vector_metrics.type = "internal_metrics";
      };
      transforms = {
        journald_shaped = {
          type = "remap";
          inputs = ["journald"];
          # Containers on Docker's journald driver (messages/compose.yaml)
          # come from the journal, which keeps a position across Vector
          # restarts; the docker source leaves them out. They look like any
          # other container's output.
          source = ''
            .host = "black"
            if exists(.CONTAINER_NAME) {
              .source = "docker"
              .stream = .CONTAINER_NAME
            } else {
              .source = "journald"
              .stream = .SYSLOG_IDENTIFIER || ._SYSTEMD_UNIT || "kernel"
            }
          '';
        };
        docker_parsed = {
          type = "remap";
          inputs = ["docker"];
          source = ''
            parsed = parse_json(string!(.message)) ?? {}
            line = object(parsed) ?? {}
            .log = string(line.log) ?? string!(.message)
            .output = line.stream
            .dtime = line.time
            m = parse_regex(string!(.file), r'/containers/(?P<id>[0-9a-f]{64})/') ?? {}
            .cid = string(m.id) ?? ""
            del(.message)
          '';
        };
        docker_shaped = {
          type = "remap";
          inputs = ["docker_parsed"];
          source = ''
            .host = "black"
            .source = "docker"
            id = string(.cid) ?? ""
            del(.cid)
            # Docker's json-file driver splits a line longer than 16 KiB into
            # records without the trailing newline. They are not joined
            # (rotated files are read side by side, so joining could mix up
            # lines); each part is marked partial and keeps its timestamp.
            text = string(.log) ?? ""
            if !ends_with(text, "\n") { .partial = true }
            # Only Docker's record terminator; the line itself stays as written.
            .message = replace(text, r'\r?\n$', "")
            .timestamp = parse_timestamp(string(.dtime) ?? "", "%+") ?? now()
            del(.log)
            del(.dtime)
            row = get_enrichment_table_record("containers", {"id": id}) ?? {}
            if exists(row.name) {
              .stream = row.name
            } else {
              .stream = slice(id, 0, 12) ?? "unknown"
            }
            .compose_project = row.project
            .compose_service = row.service
            .container_id = id
            del(.file)
          '';
        };
        convex_shaped = {
          type = "remap";
          inputs = ["convex"];
          source = ''
            .host = "black"
            .source = "convex-function"
            .stream = .deployment
            seconds = to_float(.convexTimestamp) ?? 0.0
            if seconds > 0 {
              .timestamp = from_unix_timestamp!(to_int(seconds * 1000), unit: "milliseconds")
            }
            del(.convexTimestamp)
            .message = string(.identifier) ?? "function"
            if is_string(.error) { .message = .message + ": " + string!(.error) }
          '';
        };
        # VictoriaLogs takes events up to 2 MB, measured as sent
        # (compose-services nixos/hosts/history/stores.nix): a bigger one keeps what identifies it
        # and the start of its message, and says so.
        history_guard = {
          type = "remap";
          inputs = ["journald_shaped" "docker_shaped" "convex_shaped"];
          source = ''
            if length(encode_json(.)) > 1500000 {
              kept = {}
              for_each(["host", "source", "stream", "timestamp", "output", "container_id", "compose_project", "compose_service", "_SYSTEMD_UNIT", "deployment", "kind", "udfType", "identifier", "executionId", "requestId"]) -> |_index, key| {
                value = get(., [key]) ?? null
                if value != null { kept = set!(kept, [key], value) }
              }
              kept.message = truncate(to_string(.message) ?? "", 100000)
              kept.cut = "event over 1.5 MB; message shortened, other fields dropped"
              . = kept
            }
          '';
        };
      };
      sinks = {
        history = {
          type = "elasticsearch";
          inputs = ["history_guard"];
          endpoints = ["http://${history.host}:${toString history.victorialogs}/insert/elasticsearch/"];
          api_version = "v8";
          compression = "gzip";
          healthcheck.enabled = false;
          query = {
            _msg_field = "message";
            _time_field = "timestamp";
            _stream_fields = "host,source,stream";
          };
          # Full: the newest events are dropped and counted
          # (vector_buffer_discarded_events_total), the sources keep reading.
          buffer = {
            type = "disk";
            max_size = logsBufferBytes;
            when_full = "drop_newest";
          };
          # Sources move on (the journal's checkpoint, the pollers' cursors)
          # only once an event is in this sink's disk buffer.
          acknowledgements.enabled = true;
        };
        metrics = {
          type = "prometheus_exporter";
          inputs = ["vector_metrics"];
          address = "0.0.0.0:${toString ports.vectorMetrics}";
        };
      };
    };
  };

  systemd.services =
    {
      vector.after = ["docker.service"];
      vector.wants = ["docker.service"];
      vector.serviceConfig = {
        # The journal, and Docker's log files (root's): read-only access to
        # every file, nothing else of root's.
        SupplementaryGroups = ["systemd-journal"];
        AmbientCapabilities = lib.mkForce ["CAP_DAC_READ_SEARCH"];
        CapabilityBoundingSet = ["CAP_DAC_READ_SEARCH"];
        ExecStartPre = "+${containersTable}/bin/vector-containers --starting";
        Slice = "metrics.slice";
        MemoryMax = "192M";
        CPUQuota = "25%";
      };

      vmagent-history = {
        description = "Ship black's metrics to the history host";
        wantedBy = ["multi-user.target"];
        after = ["black-metrics.service" "network-online.target"];
        wants = ["network-online.target"];
        serviceConfig = {
          ExecStart = lib.escapeShellArgs [
            "${pkgs.victoriametrics}/bin/vmagent"
            "-httpListenAddr=:${toString ports.vmagent}"
            "-promscrape.config=${scrapeConfig}"
            "-remoteWrite.url=http://${history.host}:${toString history.victoriametrics}/api/v1/write"
            "-remoteWrite.tmpDataPath=/var/lib/vmagent-history"
            "-remoteWrite.maxDiskUsagePerURL=${metricsBufferBytes}"
            # Measured on 2026-12-15 against 46,800 series: about 60 MB
            # steady and a 124 MB peak with these, 199 MB without.
            "-promscrape.streamParse"
            # The history host ends silent series after a minute instead
            # (compose-services nixos/hosts/history/stores.nix, -search.maxStalenessInterval).
            "-promscrape.noStaleMarkers"
            "-memory.allowedBytes=64MiB"
            "-loggerLevel=WARN"
          ];
          Environment = "GOMEMLIMIT=100MiB";
          # As root ("+"): the key file is root's.
          ExecStartPre = "+${copyKey}";
          User = "vmagent-history";
          Group = "vmagent-history";
          RuntimeDirectory = "vmagent-history";
          RuntimeDirectoryMode = "0700";
          StateDirectory = "vmagent-history";
          Restart = "always";
          RestartSec = 10;
          Slice = "metrics.slice";
          MemoryMax = "160M";
          CPUQuota = "25%";
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
        };
      };
    }
    // {
      vector-containers = {
        description = "Refresh Vector's container name table";
        # The journal source must be reading before the map lines go out.
        after = ["vector.service"];
        serviceConfig = {
          Type = "oneshot";
          Slice = "metrics.slice";
          ExecStart = "${containersTable}/bin/vector-containers";
        };
      };

      # Idempotent; a switch that changes it (the quota) runs it again.
      history-backup-garage = {
        description = "Garage bucket, quota and key for the history host's backups";
        wantedBy = ["multi-user.target"];
        # convex-provision assigns Garage's layout on a fresh black; buckets
        # need it.
        after = ["garage.service" "convex-provision.service"];
        requires = ["garage.service"];
        wants = ["convex-provision.service"];
        path = [config.virtualisation.docker.package pkgs.gawk pkgs.coreutils];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          UMask = "0077";
        };
        script = ''
          g() { docker exec garage /garage "$@"; }
          bucket=${history.backup.bucket}
          g bucket info "$bucket" >/dev/null 2>&1 || g bucket create "$bucket"
          g key info "$bucket" >/dev/null 2>&1 || g key create "$bucket" >/dev/null
          # Read and write (restic prunes), no bucket administration.
          g bucket allow --read --write "$bucket" --key "$bucket" >/dev/null
          g bucket set-quotas --max-size ${history.backup.quota} "$bucket" >/dev/null
          # For the history host only (compose-services nixos/hosts/history/README.md, "Install").
          file=${backupKeyFile}
          if [ ! -s "$file" ]; then
            info=$(g key info "$bucket" --show-secret)
            {
              echo "AWS_ACCESS_KEY_ID=$(awk '/^Key ID:/ {print $3}' <<<"$info")"
              echo "AWS_SECRET_ACCESS_KEY=$(awk '/^Secret key:/ {print $3}' <<<"$info")"
            } > "$file.tmp"
            mv "$file.tmp" "$file"
          fi
        '';
      };

      # Garage listens on loopback only (garage/compose.yaml); this hands
      # the history host's connections to it. The socket listens on every
      # interface, and the firewall admits it on tailscale0 (trusted) only;
      # the tailnet policy lets only tag:history reach the port.
      history-backup-garage-proxy = {
        description = "Garage S3 for the history host's backups, over the tailnet";
        after = ["garage.service"];
        requires = ["garage.service"];
        serviceConfig = {
          ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd 127.0.0.1:3900";
          DynamicUser = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          MemoryMax = "32M";
        };
      };

      vmagent-history-key = {
        description = "Restart vmagent-history for a changed metrics key";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${config.systemd.package}/bin/systemctl try-restart vmagent-history.service";
        };
      };

      "function-logs-failed@" = failureAlert;
      "function-logs-recovered@" = recoveredAlert;
    }
    // lib.mergeAttrsList (map pollerService shipped);

  # A new container's first lines may carry its short id until this runs.
  systemd.timers.vector-containers = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "30s";
      AccuracySec = "1s";
    };
  };

  systemd.sockets.history-backup-garage-proxy = {
    wantedBy = ["sockets.target"];
    listenStreams = [(toString history.backup.garageProxyPort)];
  };

  systemd.paths.vmagent-history-key = {
    wantedBy = ["multi-user.target"];
    pathConfig.PathChanged = keyFile;
  };

  users.users.vmagent-history = {
    isSystemUser = true;
    group = "vmagent-history";
  };
  users.groups.vmagent-history = {};

  networking.firewall = {
    tailnetRefusedTCPPorts = map toString [ports.vectorMetrics ports.vmagent];
    extraCommands = ''
      ip46tables -I nixos-fw -i metrics0 -p tcp -m multiport --dports ${toString ports.vectorMetrics},${toString ports.vmagent} -j nixos-fw-accept
    '';
  };
}
