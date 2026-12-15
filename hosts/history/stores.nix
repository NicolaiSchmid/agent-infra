# VictoriaMetrics and VictoriaLogs, single-node, at the versions of the
# pinned nixpkgs (flake.lock), with their data on the data disk (disko.nix).
# Kept indefinitely (Nicolai Schmid, 2026-12-15): retention 100 years, the
# longest both accept. No authentication of their own: the tailnet policy is
# the gate, and the firewall admits their ports on tailscale0 only.
#
# The NixOS modules run both with DynamicUser, so their state lives in
# /var/lib/private/<name>, which is the data disk's mount point.
_: let
  ports = import ./ports.nix;
in {
  # The data disk (one ext4 partition labelled history-data, formatted once
  # at installation, never by disko; disko.nix). Growing it: an Azure resize,
  # `growpart`, an online `resize2fs` (runbooks/history-host.md).
  fileSystems."/var/lib/private" = {
    device = "/dev/disk/by-label/history-data";
    fsType = "ext4";
    options = ["noatime"];
  };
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
      # As for VictoriaMetrics: an abandoned backup snapshot goes after a day.
      "-snapshotsMaxAge=1d"
    ];
  };

  systemd.services.victoriametrics.unitConfig = {
    RequiresMountsFor = ["/var/lib/private"];
    ConditionPathExists = ports.readyMarker;
  };
  systemd.services.victorialogs.unitConfig = {
    RequiresMountsFor = ["/var/lib/private"];
    ConditionPathExists = ports.readyMarker;
  };
}
