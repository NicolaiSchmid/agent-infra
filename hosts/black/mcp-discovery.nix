# MCP discovery for June production, answered without Convex: nginx returns
# the three requests every MCP client sends when it connects and that need no
# backend, ahead of June's routes (priority 5000; routes-api's routes sit
# around 1000, the metrics deny at 100000):
# - GET and DELETE on the MCP path: 405, `Allow: POST`, no body (June's MCP
#   is stateless and offers no SSE stream);
# - GET on the RFC 9728 metadata path: the metadata.
# The MCP path is /mcp, on mcp.junepartner.com `/` (rewritten to Convex's /mcp
# by traefik/dynamic/june-mcp-root.yml), the metadata path the RFC's
# /.well-known/oauth-protected-resource plus it (`/` adds nothing).
# Everything else on these hosts, POST above all, still goes to Convex.
# Each answer used to cost a Convex HTTP action (~0.24 s floor, ~10,000 a
# week in 2026-12). Plan and numbers: NicolaiSchmid/june,
# .plans/2026-12-28-mcp-host-and-discovery.md.
#
# The metadata copies resourceMetadata() in june's
# apps/june/convex/mcpHttp.ts byte for byte; its authorization server is
# June's AUTHKIT_DOMAIN (June's Convex environment). When either changes,
# change authkitOrigin or the body here. The status pager compares this answer
# with Convex's own on june-prod-site.convex.modusservice.com, which this
# router leaves alone, and reports a drift in its daily digest.
#
# The access log carries time, method, host, path, status and user agent;
# never the client address or any credential. The error log keeps only
# `crit` and worse: below that nginx writes the full request line, query
# string included, for every rejected request. Both reach history with every
# container's output (history-shipping.nix), stream mcp-discovery-nginx-1.
{stateDir}: {
  config,
  lib,
  pkgs,
  ...
}: let
  # June production's public HTTP-action hosts and the path of the MCP
  # endpoint on each, one router per host so a host without DNS cannot hold
  # up the others' certificates. They must stay within June's claims in
  # routes.nix.
  hosts = [
    {
      host = "apis.junepartner.com";
      path = "/mcp";
    }
    {
      host = "june-http.convex.modusservice.com";
      path = "/mcp";
    }
    {
      host = "mcp.junepartner.com";
      path = "/";
    }
  ];
  authkitOrigin = "https://miraculous-value-31.authkit.app";

  metadataPath = path: "/.well-known/oauth-protected-resource${lib.removeSuffix "/" path}";
  metadata = path: ''{"resource":"https://$host${path}","authorization_servers":["${authkitOrigin}"],"bearer_methods_supported":["header"],"scopes_supported":[]}'';
  # One server block per MCP path, for the hosts that use it.
  server = path: ''
    server {
      listen 8080;
      server_name ${lib.concatMapStringsSep " " (h: h.host) (lib.filter (h: h.path == path) hosts)};

      location = ${path} {
        add_header Allow POST always;
        return 405 $no_body;
      }

      location = ${metadataPath path} {
        default_type application/json;
        add_header Cache-Control "public, max-age=3600" always;
        return 200 '${metadata path}';
      }

      location / {
        return 404 $no_body;
      }
    }
  '';
  nginxConf = pkgs.writeText "mcp-discovery-nginx.conf" ''
    worker_processes 1;
    pid /tmp/nginx.pid;
    error_log /dev/stderr crit;

    events {
      worker_connections 256;
    }

    http {
      log_format discovery '$time_iso8601 $request_method $host $uri $status "$http_user_agent"';
      access_log /dev/stdout discovery;
      server_tokens off;
      # `return 405 ""` would still send nginx's HTML error page; a variable
      # that is empty at run time sends no body, as Convex does.
      map "" $no_body {
        default "";
      }
      client_max_body_size 1k;
      client_body_temp_path /tmp/client_body;
      proxy_temp_path /tmp/proxy;
      fastcgi_temp_path /tmp/fastcgi;
      uwsgi_temp_path /tmp/uwsgi;
      scgi_temp_path /tmp/scgi;

      # Traefik sends only the hosts above; anything else is a mistake. The
      # container's health check comes here too (no Host header), unlogged,
      # so it never counts as discovery traffic.
      server {
        listen 8080 default_server;

        location = /healthz {
          access_log off;
          return 200 $no_body;
        }

        location / {
          return 404 $no_body;
        }
      }

      ${lib.concatMapStrings server (lib.unique (map (h: h.path) hosts))}
    }
  '';

  router = i: {
    host,
    path,
  }: let
    name = "mcp-discovery-${toString i}";
  in [
    "traefik.http.routers.${name}.rule=Host(`${host}`) && ((Path(`${path}`) && (Method(`GET`) || Method(`DELETE`))) || (Path(`${metadataPath path}`) && Method(`GET`)))"
    "traefik.http.routers.${name}.entrypoints=websecure"
    "traefik.http.routers.${name}.priority=5000"
    "traefik.http.routers.${name}.tls.certresolver=letsencrypt"
    "traefik.http.routers.${name}.service=mcp-discovery"
  ];

  # Compose reads JSON as YAML; generated so the routers follow `hosts`.
  composeFile = pkgs.writeText "mcp-discovery-compose.json" (builtins.toJSON {
    name = "mcp-discovery";
    services.nginx = {
      image = "nginx:1.30.8-alpine@sha256:8eb04fe3b385090e9aa02961f77398ad09b6bf33ab07f6669a5bb7acce22c0d3";
      restart = "unless-stopped";
      logging = {
        driver = "journald";
        options.tag = "{{.Name}}";
      };
      oom_score_adj = 1000;
      read_only = true;
      tmpfs = ["/tmp"];
      volumes = ["${nginxConf}:/etc/nginx/nginx.conf:ro"];
      networks = ["traefik-public"];
      mem_limit = "32m";
      memswap_limit = "32m";
      cpus = 0.25;
      pids_limit = 16;
      healthcheck = {
        test = ["CMD" "wget" "-q" "-O" "/dev/null" "http://127.0.0.1:8080/healthz"];
        interval = "30s";
        start_period = "5s";
      };
      labels =
        [
          "traefik.enable=true"
          "traefik.instance=main"
          "traefik.docker.network=traefik-public"
          "traefik.http.services.mcp-discovery.loadbalancer.server.port=8080"
        ]
        ++ lib.concatLists (lib.imap0 router hosts);
    };
    networks.traefik-public.external = true;
  });

  dir = "${stateDir}/mcp-discovery";
  docker = "${config.virtualisation.docker.package}/bin/docker";
  compose = "${docker} compose --project-directory ${dir} -f ${composeFile}";
in {
  # For CI (scripts/mcp-discovery.test.sh): the rendered compose file.
  system.build.mcpDiscoveryCompose = composeFile;

  systemd.tmpfiles.rules = ["d ${dir} 0700 root root -"];

  systemd.services.mcp-discovery = {
    description = "nginx answering June's MCP discovery requests";
    wantedBy = ["multi-user.target"];
    after = ["docker.service" "traefik.service"];
    requires = ["docker.service"];
    wants = ["traefik.service"];
    reloadIfChanged = true;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${compose} up -d --wait --remove-orphans";
      ExecReload = "${compose} up -d --wait --remove-orphans";
      ExecStop = "${compose} down";
    };
  };
}
