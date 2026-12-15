# The history host's tailnet address and ports, read by its own
# configuration and by black's shippers (hosts/black/metrics.nix).
{
  host = "history.takaya-buri.ts.net";
  # Read-only queries for agents (query.nix); the store ports below are for
  # black's writers only (tailnet policy, runbooks/history-host.md).
  query = 8427;
  victoriametrics = 8428;
  victorialogs = 9428;
  # Backups (backup.nix), in the june repository's
  # infra/cloud/observability/azure stack (storage_account_name,
  # backup_container_name).
  storageAccount = "modushistorybackup";
  # On the data disk: the stores start, and backups run, only once it
  # exists, so an empty or half-restored disk never takes writes and never
  # overwrites a backup (runbooks/history-host.md, "Install", "Restore").
  readyMarker = "/var/lib/private/.history-ready";
  backupContainer = "history-backups";
}
