# VictoriaMetrics and VictoriaLogs, single-node, at the versions of the
# pinned nixpkgs (flake.lock), with their data on the data disk (disko.nix).
# Kept indefinitely (Nicolai Schmid, 2026-12-15): retention 100 years, the
# longest both accept. No authentication of their own: the tailnet policy is
# the gate, and the firewall admits their ports on tailscale0 only.
#
# The NixOS modules run both with DynamicUser, so their state lives in
# /var/lib/private/<name>; those two directories are bind mounts of the data
# disk.
_: let
  ports = import ./ports.nix;
  onData = name: {
    "/var/lib/private/${name}" = {
      device = "/data/${name}";
      fsType = "none";
      options = ["bind"];
      depends = ["/data"];
    };
  };
in {
  systemd.tmpfiles.rules = [
    "d /var/lib/private 0700 root root -"
    # Created if missing, never re-owned: systemd hands them to each
    # service's dynamic user (StateDirectory), and a switch must not undo it.
    "d /data/victoriametrics - - - -"
    "d /data/victorialogs - - - -"
  ];
  fileSystems = onData "victoriametrics" // onData "victorialogs";

  services.victoriametrics = {
    enable = true;
    listenAddress = ":${toString ports.victoriametrics}";
    retentionPeriod = "100y";
    extraOptions = [
      # One sample per series per scrape interval (black ships every 15 s),
      # so a batch vmagent sends twice after a retry is stored once.
      "-dedup.minScrapeInterval=15s"
      # Year-long range queries from agents: a leap year at 5-minute steps
      # is 105,409 points.
      "-search.maxQueryDuration=5m"
      "-search.maxPointsPerTimeseries=120000"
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
    ];
  };

  systemd.services.victoriametrics.unitConfig.RequiresMountsFor = ["/var/lib/private/victoriametrics"];
  systemd.services.victorialogs.unitConfig.RequiresMountsFor = ["/var/lib/private/victorialogs"];
}
