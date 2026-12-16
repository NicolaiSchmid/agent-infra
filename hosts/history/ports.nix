# The history host's tailnet address, ports and backup target, read by its
# own configuration and by black's side (hosts/black/history-shipping.nix).
{
  host = "history.takaya-buri.ts.net";
  # Read-only queries for agents (query.nix); the store ports below are for
  # black's writers only, the node exporter for black's collector (tailnet
  # policy, runbooks/history-host.md).
  query = 8427;
  victoriametrics = 8428;
  victorialogs = 9428;
  nodeExporter = 9100;
  # The VPS's only disk, which disko formats whole: OS and history alike.
  # Check it against the install image before the install
  # (runbooks/history-host.md, "Install").
  osDisk = "/dev/vda";
  # Backups (backup.nix): a restic repository, encrypted on this host, in a
  # bucket of black's Garage, reached over the tailnet through a proxy on
  # black (hosts/black/history-shipping.nix, history-backup-garage). The
  # bucket has a size quota, so the history can never fill black's disk
  # (96 % full on 2026-12-15): a backup over it fails, visibly
  # (runbooks/history-host.md, "Backups"). Raised by commit as black frees
  # space; it fills sooner once more sources ship to the history host.
  backup = {
    blackHost = "black.takaya-buri.ts.net";
    garageProxyPort = 3910;
    bucket = "history-backups";
    quota = "20GiB";
    region = "garage";
  };
  # The Garage key (AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY) and the restic
  # repository password, root only, put there at install; the password also
  # lives in the operator's password manager and nowhere else
  # (runbooks/history-host.md, "Install", "Restore").
  backupEnv = "/var/lib/history-backup/garage.env";
  resticPasswordFile = "/var/lib/history-backup/restic-password";
  # Without the ready marker the stores do not start and backups do not
  # run, so a freshly installed, empty host never takes writes and never
  # adds empty snapshots to the backup before a restore is done
  # (runbooks/history-host.md, "Install", "Restore").
  readyMarker = "/var/lib/private/.history-ready";
}
