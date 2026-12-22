# Retention of host logs on every host that holds client data (black today,
# the dedicated June host after the move): 365 days, then deleted
# (decision of Nicolai Schmid, 2026-12-15; evidence in
# docs/legal/nachweise/retention.md in NicolaiSchmid/june). On the host the
# security logs are the journal: SSH logins, sudo, systemd units, the hosted
# runner, and every Docker container, whose log driver is journald.
#
# journald deletes whole journal files only, judged by each file's first entry,
# and each file covers at most one day: an entry is gone 364 to 365 days after
# it was written, never later. Daily files plus
# size-triggered rotations exceed journald's default of 100 files, so the file
# count allows 1000.
#
# The host's journal is a buffer, not the 365-day store: Vector ships it,
# containers included, to the history host (hosts/black/history-shipping.nix), whose
# VictoriaLogs keeps it 365 days. black writes about 0.3 GB of log text a
# day (2026-12-21, mostly june-prod's backend), so 365 days would need
# well over 100 GB. SystemMaxUse makes the buffer's size explicit (journald's
# default on black, 4G, about a week); it can delete earlier, never later.
{
  lib,
  pkgs,
  ...
}: {
  services.journald.extraConfig = lib.mkAfter ''
    MaxRetentionSec=365day
    MaxFileSec=1day
    SystemMaxFiles=1000
    SystemMaxUse=4G
  '';

  # A restarted journald (a switch that changes journald.conf) writes to /run
  # until it is told to flush again; systemd-journal-flush runs only at boot.
  # On black after the 2026-12-15 switch it stayed in /run (memory, lost on
  # reboot, capped at 10% of /run). So a restart flushes again, but only once
  # the boot flush has run: at boot /var (its own subvolume on black) may not
  # be mounted yet, and a flush then would write under the mount point.
  systemd.services.systemd-journald.serviceConfig.ExecStartPost = [
    "-${pkgs.bash}/bin/sh -c '${pkgs.systemd}/bin/systemctl is-active -q systemd-journal-flush.service && exec ${pkgs.systemd}/bin/journalctl --flush'"
  ];

  # Containers log through dockerd, so journald's per-unit rate limit would
  # count all of them as one unit and drop lines in a burst.
  systemd.services.docker.serviceConfig = {
    LogRateLimitIntervalSec = 0;
  };
}
