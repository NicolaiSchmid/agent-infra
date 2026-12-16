# VictoriaMetrics and VictoriaLogs, single-node, at the versions of the
# pinned nixpkgs (flake.lock), on the VPS's one disk (disko.nix).
# Kept indefinitely (Nicolai Schmid, 2026-12-15): retention 100 years, the
# longest both accept. No authentication of their own: the tailnet policy is
# the gate, and the firewall admits their ports on tailscale0 only.
#
# The NixOS modules run both with DynamicUser, so their state lives in
# /var/lib/private/<name>.
#
# Memory: the VPS M+ has 4 GB and zram (configuration.nix). Each store has
# a cache budget and a hard cgroup limit, and queries are bounded in number
# and size, so an agent's oversized query fails with an error (or, at
# worst, restarts that one store) instead of taking the host down. The
# budget for every unit is in runbooks/history-host.md, "Size and cost".
_: let
  ports = import ./ports.nix;
in {
  # systemd wants this directory private.
  systemd.tmpfiles.rules = ["d /var/lib/private 0700 root root -"];

  services.victoriametrics = {
    enable = true;
    listenAddress = ":${toString ports.victoriametrics}";
    retentionPeriod = "100y";
    extraOptions = [
      # A batch vmagent sends twice after a retry carries the same
      # timestamps and is stored once; distinct scrapes, however close,
      # are kept.
      "-dedup.minScrapeInterval=1ms"
      # A series black stops sending (a backend restart, an expired label)
      # ends after a minute instead of repeating its last value for the
      # default lookback; vmagent sends no stale markers (history-shipping.nix).
      "-search.maxStalenessInterval=1m"
      # Year-long range queries from agents: a leap year at 5-minute steps
      # is 105,409 points.
      "-search.maxQueryDuration=5m"
      "-search.maxPointsPerTimeseries=120000"
      # Caches, explicitly, inside the unit's MemoryMax below; the rest is
      # for ingestion and queries.
      "-memory.allowedBytes=512MiB"
      # Four queries at a time, the next waits up to 10 s, then gets an
      # error. Each query may hold at most 256 MiB of intermediate results
      # and touch at most 200,000 series, else it fails with an error
      # naming the limit; black exports fewer series than that
      # (runbooks/black-metrics.md, "Resources").
      "-search.maxConcurrentRequests=4"
      "-search.maxQueueDuration=10s"
      "-search.maxMemoryPerQuery=256MiB"
      "-search.maxUniqueTimeseries=200000"
      # Stop taking writes while 3 GB are left, before the disk is full:
      # vmagent on black buffers and the pager reports the failed sends
      # (runbooks/observability.md, "Delivery"). The early warning at 80 %
      # comes from the node exporter (configuration.nix).
      "-storage.minFreeDiskSpaceBytes=3GB"
      # A backup snapshot left behind by a run that died is dropped after a
      # day (backup.nix runs at most 6 hours).
      "-snapshotsMaxAge=1d"
    ];
  };

  services.victorialogs = {
    enable = true;
    listenAddress = ":${toString ports.victorialogs}";
    extraOptions = [
      # Also the age limit for ingestion: logs that black's Vector buffered
      # through an outage are accepted however late they arrive.
      "-retentionPeriod=100y"
      "-search.maxQueryDuration=5m"
      # The largest line VictoriaLogs takes (default 256 KiB); black's Vector
      # cuts a function log's lines above 1.5 MB (history-shipping.nix).
      "-insert.maxLineSizeBytes=2MB"
      # As for VictoriaMetrics: caches, four queries at a time, 10 s of
      # queueing. VictoriaLogs has no per-query memory limit: GOMEMLIMIT
      # makes Go collect hard before MemoryMax, and MemoryMax is the bound
      # (below); `| limit` and a bounded `_time` keep queries small
      # (runbooks/observability.md).
      "-memory.allowedBytes=320MiB"
      "-search.maxConcurrentRequests=4"
      "-search.maxQueueDuration=10s"
      # After VictoriaMetrics stops at 3 GB, logs stop at 2 GB: the OS
      # keeps its room.
      "-storage.minFreeDiskSpaceBytes=2GB"
      # As for VictoriaMetrics: an abandoned backup snapshot goes after a day.
      "-snapshotsMaxAge=1d"
    ];
  };

  systemd.services.victoriametrics = {
    unitConfig.ConditionPathExists = ports.readyMarker;
    # A query over the limit kills only this store, which restarts
    # (Restart=on-failure from the module); black's vmagent buffers meanwhile.
    # Go collects hard before that (GOMEMLIMIT below MemoryMax).
    environment.GOMEMLIMIT = "1100MiB";
    serviceConfig.MemoryMax = "1280M";
  };
  systemd.services.victorialogs = {
    unitConfig.ConditionPathExists = ports.readyMarker;
    # The only bound on one oversized log query: Go collects hard first, then
    # the kernel ends this store alone, which restarts while Vector buffers;
    # the agent gets a broken connection, never a stalled host.
    environment.GOMEMLIMIT = "760MiB";
    serviceConfig.MemoryMax = "896M";
  };
}
