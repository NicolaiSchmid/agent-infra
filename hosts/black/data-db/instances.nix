# The self-hosted libSQL servers (sqld) for June's user-created databases
# ("data-db"): one server per June deployment, many databases on each, one
# sqld namespace per database, created and deleted at runtime by that
# deployment's Convex through sqld's admin API. Read by data-db.nix (one
# server per entry), convex.nix (which Convex backend joins which server's
# network) and storage-box.nix (off-host series). Operations:
# runbooks/black-data-db.md.
#
# Per entry:
# - convex: the Convex deployment (convex/deployments.nix) that uses it; only
#   that backend joins the server's private network;
# - port, adminPort: loopback ports of the data API (8080) and the admin API
#   (9090), for the backup and health timers and SSH tunnels;
# - memory: hard limit of the container (sqld idles near 10 MB; it keeps up
#   to 100 namespaces loaded, sqld's default).
{
  instances = {
    june-prod = {
      convex = "june-prod";
      port = 13270;
      adminPort = 13272;
      memory = "512m";
    };
    june-dev = {
      convex = "june-dev";
      port = 13271;
      adminPort = 13273;
      memory = "128m";
    };
  };
}
