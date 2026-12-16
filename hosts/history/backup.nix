# Nightly backup of both stores with restic, encrypted on this host, into
# the bucket history-backups on black's Garage, over the tailnet (ports.nix,
# backup; black's side: hosts/black/history-shipping.nix). Black holds only
# ciphertext: the repository password lives on this host and in the
# operator's password manager, never in the repository or on black. Black
# already holds the source of every metric and log, so the backup adds no
# new party.
#
# One run, one restic snapshot of both stores, taken from their own
# instant snapshots (hard links, no extra disk space):
# - VictoriaMetrics: /snapshot/create; its data/small, data/big and
#   data/indexdb are symlinks into the store, so each target is bind-mounted
#   under a fixed path instead of being archived as a link;
# - VictoriaLogs: one snapshot per day partition, from one call, each
#   bind-mounted as partitions/<day>.
# The fixed paths (/run/history-backup/stage, in the unit's own mount
# namespace) let restic compare every file with the previous run and read
# only new or changed parts; --ignore-ctime, because a fresh hard link
# changes a file's ctime, not its content. Restic deduplicates, so a run
# uploads what changed since the last one.
#
# Kept: 14 daily and 8 weekly complete snapshots (tagged `complete` only
# when restic read every file), pruned each night; a metadata check
# on Sundays. Each run records its finish in VictoriaMetrics as
# history_backup_last_success_timestamp_seconds{store=...} and the
# bucket's size as history_backup_repository_bytes, which the Garage quota
# bounds. Restore: runbooks/history-host.md, "Restore".
{pkgs, ...}: let
  ports = import ./ports.nix;
  vmUrl = "http://127.0.0.1:${toString ports.victoriametrics}";
  vlUrl = "http://127.0.0.1:${toString ports.victorialogs}";
  stage = "/run/history-backup/stage";
  # restic against this repository, for the nightly run and for an
  # operator on the host (runbooks/history-host.md, "Backups", "Restore"):
  # the Garage key from its file, the password by file, Garage's path-style
  # buckets and region name.
  historyRestic = pkgs.writeShellApplication {
    name = "history-restic";
    runtimeInputs = [pkgs.restic];
    text = ''
      set -a
      # shellcheck source=/dev/null
      . ${ports.backupEnv}
      set +a
      export RESTIC_REPOSITORY="s3:http://${ports.backup.blackHost}:${toString ports.backup.garageProxyPort}/${ports.backup.bucket}"
      export RESTIC_PASSWORD_FILE=${ports.resticPasswordFile}
      export RESTIC_CACHE_DIR=/var/cache/history-backup
      export AWS_DEFAULT_REGION=${ports.backup.region}
      exec restic -o s3.bucket-lookup=path -o s3.region=${ports.backup.region} "$@"
    '';
  };
  stamp = metric: value: ''
    curl -fsS --data-binary "${metric} ${value}" ${vmUrl}/api/v1/import/prometheus
  '';

  backup = pkgs.writeShellApplication {
    name = "history-backup";
    runtimeInputs = [historyRestic pkgs.rclone pkgs.curl pkgs.jq pkgs.coreutils pkgs.util-linux];
    text = ''
      vm_snapshot=
      vl_snapshots=()
      # The stores' snapshots go on every exit; the bind mounts vanish with
      # the unit's mount namespace. snapshotsMaxAge (stores.nix) drops what a
      # killed run leaves.
      release() {
        if [ -n "$vm_snapshot" ]; then
          curl -fsS "${vmUrl}/snapshot/delete?snapshot=$vm_snapshot" >/dev/null || true
        fi
        for s in "''${vl_snapshots[@]}"; do
          curl -fsS -X POST "${vlUrl}/internal/partition/snapshot/delete?path=$s" >/dev/null || true
        done
      }
      # What the bucket holds, as the quota counts it: packs, indexes and
      # unused space in packs alike (restic's own stats count only what
      # snapshots reference).
      record_size() {
        size=$(
          set -a
          # shellcheck source=/dev/null
          . ${ports.backupEnv}
          set +a
          RCLONE_CONFIG=/dev/null RCLONE_S3_PROVIDER=Other RCLONE_S3_ENV_AUTH=true \
            RCLONE_S3_ENDPOINT=http://${ports.backup.blackHost}:${toString ports.backup.garageProxyPort} \
            RCLONE_S3_REGION=${ports.backup.region} RCLONE_S3_FORCE_PATH_STYLE=true \
            rclone size --json :s3:${ports.backup.bucket} | jq -er '.bytes'
        )
        ${stamp "history_backup_repository_bytes" "$size"}
      }
      # The size also after a failed run: a run over the quota is when it
      # matters most.
      trap 'release; record_size || true' EXIT

      # The repository must exist (restic init is an install step): a
      # missing or unreachable one fails here, before any snapshot.
      history-restic cat config >/dev/null
      # Locks a killed run left behind; never a live one.
      history-restic unlock

      vm_snapshot=$(curl -fsS -X POST ${vmUrl}/snapshot/create |
        jq -er 'if .status == "ok" and (.snapshot | type == "string" and length > 0) then .snapshot else error("snapshot failed") end')
      snapshot=/var/lib/private/victoriametrics/snapshots/$vm_snapshot
      for part in data/small data/big data/indexdb metadata; do
        mkdir -p "${stage}/victoriametrics/$part"
        mount --bind "$(readlink -e "$snapshot/$part")" "${stage}/victoriametrics/$part"
      done

      # Every day partition in one call. An empty store is not a backup: the
      # freshness check must see it.
      response=$(curl -fsS -X POST ${vlUrl}/internal/partition/snapshot/create)
      jq -e 'type == "array" and length > 0 and all(.[]; type == "string" and startswith("/"))' <<<"$response" >/dev/null ||
        { echo "unexpected or empty log snapshot response" >&2; exit 1; }
      mapfile -t vl_snapshots < <(jq -r '.[]' <<<"$response")
      for s in "''${vl_snapshots[@]}"; do
        [ -d "$s" ] || { echo "log snapshot $s is not a directory" >&2; exit 1; }
        # <store>/partitions/<day>/snapshots/<name>
        day=$(basename "$(dirname "$(dirname "$s")")")
        [[ "$day" =~ ^[0-9]{8}$ ]] || { echo "log snapshot $s: no day partition" >&2; exit 1; }
        mkdir -p "${stage}/victorialogs/partitions/$day"
        mount --bind "$s" "${stage}/victorialogs/partitions/$day"
      done

      # restic saves a snapshot even when it could not read every file (exit
      # 3): only a run that exits 0 tags its snapshot `complete`, and only
      # complete snapshots are kept by the policy and restored.
      summary=$(history-restic backup --json --ignore-ctime --host history --tag nightly ${stage} |
        jq -c 'select(.message_type == "summary")')
      id=$(jq -er '.snapshot_id' <<<"$summary")
      history-restic tag --add complete "$id" >/dev/null
      release
      vm_snapshot=
      vl_snapshots=()

      # Incomplete snapshots of earlier, failed runs go; complete ones by the
      # policy.
      incomplete=$(history-restic snapshots --json --host history --tag nightly |
        jq -r '.[] | select((.tags // []) | index("complete") | not) | .id')
      if [ -n "$incomplete" ]; then
        # shellcheck disable=SC2086
        history-restic forget $incomplete
      fi
      history-restic forget --host history --tag complete --keep-daily 14 --keep-weekly 8 --prune
      if [ "$(date -u +%u)" = 7 ]; then history-restic check; fi

      now=$(date +%s)
      ${stamp ''history_backup_last_success_timestamp_seconds{store=\"victoriametrics\"}'' "$now"}
      ${stamp ''history_backup_last_success_timestamp_seconds{store=\"victorialogs\"}'' "$now"}
    '';
  };
in {
  systemd.services.history-backup = {
    description = "Back up both history stores into black's Garage (restic)";
    # Go collects before the unit's MemoryMax.
    environment.GOMEMLIMIT = "640MiB";
    # Requisite, not Requires: a backup runs only against stores that are
    # up, and never starts one, which may be stopped for a restore.
    after = ["victoriametrics.service" "victorialogs.service" "network-online.target" "tailscaled.service"];
    requisite = ["victoriametrics.service" "victorialogs.service"];
    wants = ["network-online.target"];
    unitConfig.ConditionPathExists = ports.readyMarker;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${backup}/bin/history-backup";
      # Its own mount namespace for the bind mounts under /run/history-backup.
      PrivateMounts = true;
      RuntimeDirectory = "history-backup";
      RuntimeDirectoryMode = "0700";
      CacheDirectory = "history-backup";
      CacheDirectoryMode = "0700";
      Nice = 10;
      IOSchedulingClass = "idle";
      MemoryMax = "768M";
      TimeoutStartSec = "6h";
    };
  };

  systemd.timers.history-backup = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnCalendar = "*-*-* 02:30 UTC";
      Persistent = true;
    };
  };

  # For restores and checks (runbooks/history-host.md, "Restore").
  environment.systemPackages = [backup historyRestic];
}
