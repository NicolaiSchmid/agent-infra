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
# count allows 1000. journald's size cap stays as a disk guard; it can delete
# earlier, never later.
{lib, ...}: {
  services.journald.extraConfig = lib.mkAfter ''
    MaxRetentionSec=365day
    MaxFileSec=1day
    SystemMaxFiles=1000
  '';

  # Containers log through dockerd, so journald's per-unit rate limit would
  # count all of them as one unit and drop lines in a burst.
  systemd.services.docker.serviceConfig = {
    LogRateLimitIntervalSec = 0;
  };
}
