# The agents' door: vmauth on its own port, passing only query paths of
# both stores, so a reader cannot write, delete or snapshot. The tailnet
# policy grants Atlas and the Mac this port only, and black only the stores'
# own ports, where it writes (runbooks/history-host.md, "Install").
{pkgs, ...}: let
  ports = import ./ports.nix;
  config = (pkgs.formats.yaml {}).generate "vmauth.yaml" {
    unauthorized_user.url_map = [
      {
        src_paths = [
          "/api/v1/query"
          "/api/v1/query_range"
          "/api/v1/series"
          "/api/v1/labels"
          "/api/v1/label/[^/]+/values"
          "/api/v1/export"
          "/api/v1/status/tsdb"
          "/api/v1/metadata"
        ];
        url_prefix = "http://127.0.0.1:${toString ports.victoriametrics}";
      }
      {
        src_paths = ["/select/logsql/.+"];
        url_prefix = "http://127.0.0.1:${toString ports.victorialogs}";
      }
    ];
  };
in {
  systemd.services.vmauth-query = {
    description = "Read-only query access to the history stores";
    wantedBy = ["multi-user.target"];
    after = ["victoriametrics.service" "victorialogs.service"];
    serviceConfig = {
      # At most 16 requests in flight; more wait briefly, then get 429. The stores
      # queue and limit their own share (stores.nix).
      ExecStart = "${pkgs.victoriametrics}/bin/vmauth -auth.config=${config} -httpListenAddr=:${toString ports.query} -maxConcurrentRequests=16 -loggerLevel=WARN";
      DynamicUser = true;
      Restart = "always";
      MemoryMax = "128M";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
    };
  };
}
