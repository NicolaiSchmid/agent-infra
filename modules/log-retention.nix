# Black's journal mixes operational and security events. Apply the shorter
# window locally. Journald vacuums archived files on rotation, subject to
# activity and disk limits. This is not a per-record deletion deadline.
# Separate history stores and the admin access bucket have their own policies.
{
  lib,
  pkgs,
  ...
}: {
  services.journald.extraConfig = lib.mkAfter ''
    MaxRetentionSec=180day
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
