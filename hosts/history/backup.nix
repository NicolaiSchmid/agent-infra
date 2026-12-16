# Nightly backups of both stores to IONOS Cloud Object Storage in Berlin,
# the Cube's own site (june repository, infra/cloud/observability/ionos:
# bucket, its writer and the bucket policy). The key belongs to an IONOS
# user that can reach this one bucket and nothing else; it lives on the data
# disk (ports.nix, backupEnv), root only, put there at install
# (runbooks/history-host.md, "Install").
#
# - VictoriaMetrics: vmbackup from an instant snapshot into
#   victoriametrics/latest, incremental (only changed parts upload). Once
#   a week (the week's first good run, normally Sunday's) also a
#   server-side copy into victoriametrics/weekly/<ISO week>;
#   the eight newest weekly copies are kept.
# - VictoriaLogs: one snapshot per day partition, uploaded with rclone as
#   a new generation victorialogs/partitions/<YYYYMMDD>/<gen>, named by
#   victorialogs/complete/<YYYYMMDD> once whole; newest first, every
#   partition that changed since the last good run (late logs land in old
#   ones).
# - Overwritten and deleted objects stay recoverable for 14 days (bucket
#   versioning with a lifecycle rule).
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
  remote = ":s3:${ports.backupBucket}";
  vmbackupS3 = "-customS3Endpoint=${ports.s3Endpoint}";
  environment = {
    # vmbackup reads AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY from the
    # environment file; rclone the same through env_auth.
    AWS_REGION = ports.s3Region;
    RCLONE_S3_PROVIDER = "IONOS";
    RCLONE_S3_ENDPOINT = ports.s3Endpoint;
    RCLONE_S3_REGION = ports.s3Region;
    RCLONE_S3_ENV_AUTH = "true";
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
        ${vmbackupS3} \
        -dst=s3://${ports.backupBucket}/victoriametrics/latest
      # One weekly copy per ISO week, made by the first good run of the week
      # (normally Sunday's; a run missed then is caught up on any later day).
      week=$(date +%G-W%V)
      weeks=$(rclone lsf --dirs-only ${remote}/victoriametrics/weekly/)
      have_week=
      if grep -qx "$week/" <<<"$weeks"; then
        listing=$(rclone lsf "${remote}/victoriametrics/weekly/$week/")
        if grep -qx backup_complete.ignore <<<"$listing"; then have_week=1; fi
      fi
      if [ -z "$have_week" ]; then
        vmbackup \
          -storageDataPath=/var/lib/private/victoriametrics \
          -snapshot.createURL=${vmUrl}/snapshot/create \
          ${vmbackupS3} \
          -origin=s3://${ports.backupBucket}/victoriametrics/latest \
          -dst="s3://${ports.backupBucket}/victoriametrics/weekly/$week"
      fi
      # Every night, so a cleanup that failed is done the next night: keep
      # the eight newest complete copies (vmbackup writes
      # backup_complete.ignore last); an incomplete one from an earlier
      # interrupted run does not count and is removed.
      weeks=$(rclone lsf --dirs-only ${remote}/victoriametrics/weekly/)
      kept=0
      for old in $(printf '%s\n' "$weeks" | sort -r); do
        prefix="${remote}/victoriametrics/weekly/''${old%/}"
        # An assignment: a failed listing stops the run (errexit) before
        # anything is purged.
        listing=$(rclone lsf "$prefix/")
        if grep -qx backup_complete.ignore <<<"$listing"; then
          kept=$((kept + 1))
          [ "$kept" -le 8 ] && continue
        fi
        rclone purge "$prefix"
      done
      ${stamp "victoriametrics"}
    '';
  };

  backupLogs = pkgs.writeShellApplication {
    name = "history-backup-victorialogs";
    runtimeInputs = [pkgs.rclone pkgs.curl pkgs.jq pkgs.coreutils pkgs.findutils];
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
      # Newest first, and only partitions changed since their last complete
      # upload (late logs from Vector's buffer change old ones): the work
      # stays proportional to what changed, and today's logs never wait
      # behind years of unchanged ones.
      # Progress per partition, on the data disk, so a run cut short or a
      # replaced VM continues where the last run stopped: days/<day> carries
      # the time of the snapshot its last complete upload came from.
      progress=/var/lib/private/.history-backup
      mkdir -p "$progress/days"
      synced=0
      # Generations other than the current one, for days whose switch was
      # not followed by a cleanup.
      pending="$progress/victorialogs-prune"
      touch "$pending"
      prune() {
        # Never without the generation to keep.
        [ -n "$2" ] || { echo "prune $1: no current generation" >&2; exit 1; }
        gens=$(rclone lsf --dirs-only "${remote}/victorialogs/partitions/$1/")
        for other in $gens; do
          [ "''${other%/}" = "$2" ] || rclone purge "${remote}/victorialogs/partitions/$1/''${other%/}"
        done
        grep -vx "$1" "$pending" > "$pending.tmp" || true
        mv "$pending.tmp" "$pending"
      }
      complete=$(rclone lsf ${remote}/victorialogs/complete/)
      while read -r day; do
        [ -n "$day" ] || continue
        if grep -qx "$day" <<<"$complete"; then
          current=$(rclone cat "${remote}/victorialogs/complete/$day")
          [[ "$current" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || { echo "$day: bad generation marker" >&2; exit 1; }
          prune "$day" "$current"
        else
          # Cut short before its first switch: nothing of it is complete, so
          # every generation goes; it is uploaded again below.
          # A missing prefix lists as empty; a failed listing fails the run
          # and keeps the day pending.
          gens=$(rclone lsf --dirs-only "${remote}/victorialogs/partitions/$day/")
          for other in $gens; do
            rclone purge "${remote}/victorialogs/partitions/$day/''${other%/}"
          done
          grep -vx "$day" "$pending" > "$pending.tmp" || true
          mv "$pending.tmp" "$pending"
        fi
      done < <(sort -u "$pending")
      # Assignments, so a failing find fails the run (errexit) before the
      # watermark moves.
      days=$(find "$partitions" -mindepth 1 -maxdepth 1 -type d -printf '%f\n')
      days=$(printf '%s\n' "$days" | sort -r)
      # What the backup has complete (listed above); a day missing there is
      # uploaded again even if it did not change.
      for day in $days; do
        dir="$partitions/$day"
        if [ -e "$progress/days/$day" ] && grep -qx "$day" <<<"$complete"; then
          # Merges remove parts while find walks; that is not an error.
          changed=$(find "$dir" -ignore_readdir_race -newer "$progress/days/$day" -print -quit)
          if [ -z "$changed" ]; then
            synced=$((synced + 1))
            continue
          fi
        fi
        # Each upload is a new generation under partitions/<day>/<gen>;
        # complete/<day> names the generation to restore and moves to the new
        # one only after it is whole, so the previous one stays restorable
        # until then. Files the previous generation already has are copied
        # inside Object Storage (--copy-dest), not uploaded again.
        old_gen=
        if grep -qx "$day" <<<"$complete"; then
          old_gen=$(rclone cat "${remote}/victorialogs/complete/$day")
          [[ "$old_gen" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || old_gen=
        fi
        gen=$(date -u +%Y%m%dT%H%M%SZ)
        taken=$(date +%s)
        snapshot=$(curl -fsS -X POST "${vlUrl}/internal/partition/snapshot/create?partition_prefix=$day" |
          jq -er 'if (type == "array" and length == 1 and (.[0] | type == "string" and length > 0)) then .[0] else error("unexpected snapshot response") end')
        [[ "$snapshot" == /* && -d "$snapshot" ]] || { echo "$day: snapshot $snapshot is not a directory" >&2; exit 1; }
        # Noted before the upload, cleared after the cleanup, so a run cut
        # short anywhere in between is cleaned up by the next one.
        echo "$day" >> "$pending"
        if [ -n "$old_gen" ]; then
          rclone copy --copy-dest "${remote}/victorialogs/partitions/$day/$old_gen" "$snapshot" "${remote}/victorialogs/partitions/$day/$gen"
        else
          rclone copy "$snapshot" "${remote}/victorialogs/partitions/$day/$gen"
        fi
        printf '%s' "$gen" | rclone rcat "${remote}/victorialogs/complete/$day"
        # Changes after the snapshot are newer than this and go next time.
        touch -d "@$taken" "$progress/days/$day"
        prune "$day" "$gen"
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
    unitConfig.ConditionPathExists = ports.readyMarker;
    wants = ["network-online.target"];
    serviceConfig = {
      Type = "oneshot";
      # The backup key; a missing file fails the run, and the freshness
      # check sees it.
      EnvironmentFile = ports.backupEnv;
      ExecStart = "${script}/bin/${script.name}";
      Nice = 10;
      IOSchedulingClass = "idle";
      TimeoutStartSec = "6h";
    };
  };
in {
  systemd.services.history-backup-victoriametrics = unit "Back up VictoriaMetrics to Object Storage" ["victoriametrics.service"] backupMetrics;
  # VictoriaMetrics too: the run records its success there.
  systemd.services.history-backup-victorialogs = unit "Back up VictoriaLogs partitions to Object Storage" ["victorialogs.service" "victoriametrics.service"] backupLogs;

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
