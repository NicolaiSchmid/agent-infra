# The history host's tailnet address, ports and backup target, read by its
# own configuration and by black's shippers (hosts/black/history-shipping.nix).
{
  host = "history.takaya-buri.ts.net";
  # Read-only queries for agents (query.nix); the store ports below are for
  # black's writers only (tailnet policy, runbooks/history-host.md).
  query = 8427;
  victoriametrics = 8428;
  victorialogs = 9428;
  # The Cube's NVMe volume, the only disk disko formats. Check it against
  # the install image before every install (runbooks/history-host.md,
  # "Install", step 5): the history's volume must never be this one.
  osDisk = "/dev/vda";
  # Backups (backup.nix): the june repository's
  # infra/cloud/observability/ionos stack (backup_bucket, s3_region).
  backupBucket = "modus-history-backups";
  s3Region = "eu-central-3";
  s3Endpoint = "https://s3.eu-central-3.ionoscloud.com";
  # On the data disk, so a new Cube finds them: the backup key
  # (AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY; root, 0600) and the ready
  # marker, without which the stores do not start and backups do not run,
  # so an empty or half-restored disk never takes writes and never
  # overwrites a backup (runbooks/history-host.md, "Install", "Restore").
  backupEnv = "/var/lib/private/.history-backup/s3.env";
  readyMarker = "/var/lib/private/.history-ready";
}
