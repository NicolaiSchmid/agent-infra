# black's metrics for the MODUS status checker (june repository,
# .plans/2026-12-15-latency-monitoring.md, step 4): one OpenTelemetry
# Collector (metrics/compose.yaml, metrics/otelcol.yaml) that scrapes the
# production Convex backends' Prometheus endpoints (through nginx,
# metrics/rewrite.conf) and black's own host figures, served as
# https://metrics.modusservice.com/metrics behind a bearer key. Operations:
# runbooks/black-metrics.md.
#
# - Every metric; technical state only, never client data: the label
#   denylist and the cardinality guard in otelcol.yaml.
# - The key: <stateDir>/metrics/key/token, generated once (64 hex
#   characters), readable only by root and the collector's user;
#   `black-metrics-key` prints it for the checker's BLACK_METRICS_KEY.
# - metrics.slice, outside client-data.slice: a hard ceiling of its own, so
#   the collector cannot add to the Convex backends' memory pressure. Shared
#   with the history shippers (history-shipping.nix). Each part has its own
#   limit (collector 896m, network sidecar 64m, two nginx 32m each, vmagent 160M,
#   Vector 192M, two log pollers 128M each); measured use is far below their
#   sum, so the slice sits under it. Sizing: runbooks/black-metrics.md,
#   "Series count and resources".
# - The Convex backend containers' pids count and limit (docker_stats in
#   otelcol.yaml) through nginx in front of the Docker socket, GET only and
#   only the paths the receiver reads (metrics/docker-api.conf). Decided by
#   Nicolai Schmid on 2026-12-29.
# - Port 13302: the network sidecar in the host's namespace
#   (metrics/otelcol-hostnet.yaml), accepted only from the project's
#   metrics0 bridge and refused on the tailnet.
{stateDir}: {
  config,
  pkgs,
  ...
}: let
  hostname = "metrics.modusservice.com";
  # The collector image's user (otel/opentelemetry-collector-contrib).
  collectorUid = 10001;
  dir = "${stateDir}/metrics";
  keyDir = "${dir}/key";
  keyFile = "${keyDir}/token";
  envFile = pkgs.writeText "black-metrics.env" ''
    METRICS_CONFIG=${./metrics/otelcol.yaml}
    METRICS_KEY_DIR=${keyDir}
    METRICS_PORT=13300
    METRICS_HOST=${hostname}
    METRICS_REWRITE_CONFIG=${./metrics/rewrite.conf}
    METRICS_REWRITE_INCLUDE=${./metrics/vmhistogram.conf}
    METRICS_HOSTNET_CONFIG=${./metrics/otelcol-hostnet.yaml}
    METRICS_DOCKER_API_CONFIG=${./metrics/docker-api.conf}
    METRICS_DOCKER_GID=${toString config.users.groups.docker.gid}
    METRICS_MEMORY=896m
  '';
  hostnetPort = 13302;
  docker = "${config.virtualisation.docker.package}/bin/docker";
  compose = "${docker} compose -p black-metrics --project-directory ${dir} -f ${./metrics/compose.yaml} --env-file ${envFile}";

  printKey = pkgs.writeShellApplication {
    name = "black-metrics-key";
    runtimeInputs = [pkgs.gnused];
    text = ''
      # The key on the file's first line: the one the checker should send
      # (one key per line; runbooks/black-metrics.md, "Rotate the key").
      key=$(sed -n '1{s/[[:space:]].*//;p;q}' ${keyFile})
      printf '%s' "$key"
    '';
  };
in {
  systemd.slices.metrics = {
    description = "Metrics collector for the status checker";
    sliceConfig = {
      MemoryMax = "1280M";
      MemoryHigh = "1280M";
      MemorySwapMax = "0";
      CPUQuota = "75%";
      CPUWeight = 10;
      IOWeight = 10;
    };
  };

  systemd.tmpfiles.rules = ["d ${dir} 0700 root root -"];

  networking.firewall = {
    # The tailnet is a trusted interface on black; this port is not for it.
    tailnetRefusedTCPPorts = [(toString hostnetPort)];
    extraCommands = ''
      ip46tables -I nixos-fw -i metrics0 -p tcp --dport ${toString hostnetPort} -j nixos-fw-accept
    '';
  };

  environment.systemPackages = [printKey];

  systemd.services.black-metrics = {
    description = "OpenTelemetry Collector for the status checker";
    wantedBy = ["multi-user.target"];
    # Traefik creates traefik-public; the Convex backends are scraped by name.
    after = ["docker.service" "traefik.service" "metrics.slice"];
    requires = ["docker.service" "metrics.slice"];
    reloadIfChanged = true;
    path = [pkgs.openssl pkgs.coreutils];
    preStart = ''
      # The collector runs as ${toString collectorUid}: it may enter the key's
      # directory and read the key, nothing else under ${dir}.
      install -d -m 0750 -o root -g ${toString collectorUid} ${keyDir}
      if [ ! -s ${keyFile} ]; then
        umask 077
        openssl rand -hex 32 > ${keyFile}.tmp
        mv ${keyFile}.tmp ${keyFile}
      fi
      chown root:${toString collectorUid} ${keyFile}
      chmod 0440 ${keyFile}
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = "5min";
      ExecStart = "${compose} up -d --wait --remove-orphans";
      ExecReload = "${compose} up -d --wait --remove-orphans";
      ExecStop = "${compose} down";
    };
  };
}
