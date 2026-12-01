#!/usr/bin/env bash
# Live pre-copy of /srv/agents-state onto the new disk mounted at $NEW.
# Safe to run any number of times while atlas is in use; every run only copies
# what changed. Runs under migrate-presync.service (low priority, throttled) and
# is stopped by watchdog.sh if t3code starts waiting on I/O.
set -uo pipefail
NEW=${NEW:-/mnt/state-new}
D=/root/migrate
LOG=$D/presync.log
mountpoint -q "$NEW" || { echo "$(date -Is) $NEW not mounted" >> $LOG; exit 1; }
t=$(date +%s)
echo "$(date -Is) presync start" >> $LOG
# --inplace: the disk is sized tight, never keep a second copy of a big file
# (statev2.sqlite is 42G). Excluded paths on $NEW are never deleted (no
# --delete-excluded), so node_modules installed there by preinstall.sh stay.
rsync -aHAX --numeric-ids --inplace --delete --stats --filter="merge $D/excludes" \
  /srv/agents-state/ "$NEW"/ > $D/presync-last.txt 2>&1
rc=$?
# 24 = files vanished while copying: normal on a live system.
if [ $rc -eq 0 ] || [ $rc -eq 24 ]; then
  echo "$(date -Is) presync ok rc=$rc $(( $(date +%s) - t ))s $(df -h --output=used,avail "$NEW" | tail -1)" >> $LOG
  date +%s > $D/presync-ok
  exit 0
fi
echo "$(date -Is) presync FAILED rc=$rc $(( $(date +%s) - t ))s (see presync-last.txt)" >> $LOG
exit $rc
