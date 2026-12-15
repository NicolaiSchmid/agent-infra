# Nightly backups of both stores to Azure Blob in the same region (june
# repository, infra/cloud/observability/azure: storage account and
# container). Authenticated as the VM's managed identity, which holds Storage
# Blob Data Contributor on that one container; the account accepts no shared
# keys and only the VM's subnet, so there is no backup secret on the host.
#
# - VictoriaMetrics: vmbackup from an instant snapshot into
#   victoriametrics/latest, incremental (only changed parts upload). On
#   Sundays also a server-side copy into victoriametrics/weekly/<ISO week>;
#   the eight newest weekly copies are kept.
# - VictoriaLogs: one snapshot per day partition, synced with rclone into
#   victorialogs/partitions/<YYYYMMDD>, every partition every night (late
#   logs land in old ones; unchanged files are skipped by size and time).
# - Deleted blobs stay recoverable for 14 days (container soft delete).
# - Each run records its finish in VictoriaMetrics as
#   history_backup_last_success_timestamp_seconds{store=...}.
# Restore: runbooks/history-host.md, "Restore".
{
  config,
  pkgs,
  ...
}: let
  ports = import ./ports.nix;
  vm = config.services.victoriametrics.package;
  vmUrl = "http://127.0.0.1:${toString ports.victoriametrics}";
  vlUrl = "http://127.0.0.1:${toString ports.victorialogs}";
  remote = ":azureblob:${ports.backupContainer}";
  environment = {
    # vmbackup: Azure's default credential chain, which on the VM is its
    # managed identity.
    AZURE_STORAGE_ACCOUNT_NAME = ports.storageAccount;
    AZURE_USE_DEFAULT_CREDENTIAL = "true";
    # rclone: the same identity (env_auth includes the managed identity).
    RCLONE_AZUREBLOB_ACCOUNT = ports.storageAccount;
    RCLONE_AZUREBLOB_ENV_AUTH = "true";
    RCLONE_CONFIG = "/dev/null";
  };
  stamp = store: ''
    curl -fsS --data-binary "history_backup_last_success_timestamp_seconds{store=\"${store}\"} $(date +%s)" \
      ${vmUrl}/api/v1/import/prometheus
  '';

  backupMetrics = pkgs.writeShellApplication {
    name = "history-backup-victoriametrics";
    runtimeInputs = [vm pkgs.rclone pkgs.curl pkgs.coreutils];
    text = ''
      vmbackup \
        -storageDataPath=/var/lib/private/victoriametrics \
        -snapshot.createURL=${vmUrl}/snapshot/create \
        -dst=azblob://${ports.backupContainer}/victoriametrics/latest
      if [ "$(date +%u)" = 7 ]; then
        week=$(date +%G-W%V)
        vmbackup \
          -storageDataPath=/var/lib/private/victoriametrics \
          -snapshot.createURL=${vmUrl}/snapshot/create \
          -origin=azblob://${ports.backupContainer}/victoriametrics/latest \
          -dst="azblob://${ports.backupContainer}/victoriametrics/weekly/$week"
        rclone lsf --dirs-only ${remote}/victoriametrics/weekly/ | sort -r | tail -n +9 |
          while read -r old; do
            rclone purge "${remote}/victoriametrics/weekly/$old"
          done
      fi
      ${stamp "victoriametrics"}
    '';
  };

  backupLogs = pkgs.writeShellApplication {
    name = "history-backup-victorialogs";
    runtimeInputs = [pkgs.rclone pkgs.curl pkgs.jq pkgs.coreutils];
    text = ''
      partitions=/var/lib/private/victorialogs/partitions
      curl -fsS ${vlUrl}/health >/dev/null
      [ -d "$partitions" ] || { echo "no $partitions" >&2; exit 1; }
      snapshot=
      release() {
        curl -fsS -X POST "${vlUrl}/internal/partition/snapshot/delete?path=$snapshot" >/dev/null
        snapshot=
      }
      # On failure, release the snapshot still held; the run fails anyway.
      trap '[ -z "$snapshot" ] || release || true' EXIT
      # Every partition, every night: late logs (Vector's buffer after an
      # outage) land in old partitions, and rclone compares size and
      # modification time, so an unchanged partition costs one listing.
      synced=0
      for dir in "$partitions"/*/; do
        [ -d "$dir" ] || continue
        day=$(basename "$dir")
        snapshot=$(curl -fsS -X POST "${vlUrl}/internal/partition/snapshot/create?partition_prefix=$day" | jq -r '.[0]')
        # Two steps, so an interrupted run never leaves a backup whose
        # parts.json names parts that are not there: first every new part
        # (the previous parts.json and its parts stay), then the metadata,
        # and only then deletions of parts the partition no longer has.
        rclone copy --exclude '**/parts.json' "$snapshot" "${remote}/victorialogs/partitions/$day"
        rclone sync --delete-after "$snapshot" "${remote}/victorialogs/partitions/$day"
        release
        synced=$((synced + 1))
      done
      # An empty store is not a backup: the freshness check must see it.
      [ "$synced" -gt 0 ] || { echo "no log partitions to back up" >&2; exit 1; }
      ${stamp "victorialogs"}
    '';
  };

  # Requisite, not Requires: a backup runs only against stores that are up,
  # and never starts one, which may be stopped for a restore.
  unit = description: stores: script: {
    inherit description environment;
    after = stores ++ ["network-online.target"];
    requisite = stores;
    wants = ["network-online.target"];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${script}/bin/${script.name}";
      Nice = 10;
      IOSchedulingClass = "idle";
      TimeoutStartSec = "6h";
    };
  };
in {
  systemd.services.history-backup-victoriametrics = unit "Back up VictoriaMetrics to Azure Blob" ["victoriametrics.service"] backupMetrics;
  # VictoriaMetrics too: the run records its success there.
  systemd.services.history-backup-victorialogs = unit "Back up VictoriaLogs partitions to Azure Blob" ["victorialogs.service" "victoriametrics.service"] backupLogs;

  systemd.timers = {
    history-backup-victoriametrics = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = "*-*-* 02:30 UTC";
        Persistent = true;
      };
    };
    history-backup-victorialogs = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = "*-*-* 03:30 UTC";
        Persistent = true;
      };
    };
  };

  # vmrestore and rclone for restores (runbooks/history-host.md, "Restore").
  environment.systemPackages = [backupMetrics backupLogs vm pkgs.rclone];
}
