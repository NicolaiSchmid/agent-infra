#!/usr/bin/env bash
# "go": switch /srv/agents-state from the old ext4 disk to the new XFS disk.
# Tailscale goes down while this runs, so start it detached and reconnect later:
#   sudo systemd-run --unit=migrate-cutover --setenv=PATH=/run/current-system/sw/bin bash /root/migrate/cutover.sh
# Progress: /root/migrate/cutover.log. Any failure rolls back to the old disk.
# DRY=1 runs only the checks.
set -uo pipefail
D=/root/migrate; NEW=/mnt/state-new; S=/srv/agents-state
OLDDEV=/dev/disk/by-partlabel/disk-state-agents-state
NEWDEV=/dev/disk/by-partlabel/disk-state-agents-state-xfs
SYS=$(readlink -f $D/system)            # prebuilt system whose fstab mounts $NEWDEV as xfs
PREV=$(readlink -f /run/current-system)
MNT=$(systemd-escape -p --suffix=mount $S)
exec >>$D/cutover.log 2>&1
log() { echo "$(date +%T) $*"; }
die() { log "ABORT: $*"; exit 1; }
phase=preflight; UNITS=(); CONTAINERS=()

restore_units() {
  systemctl start tailscaled.service
  [ ${#UNITS[@]} -gt 0 ] && systemctl start "${UNITS[@]}"
  [ ${#CONTAINERS[@]} -gt 0 ] && docker start "${CONTAINERS[@]}"
}
rollback() {
  log "ROLLBACK from phase $phase"
  if [ $phase = switch ]; then
    if [ "$(readlink -f /nix/var/nix/profiles/system)" != "$PREV" ]; then
      nix-env -p /nix/var/nix/profiles/system --set "$PREV"
      "$PREV"/bin/switch-to-configuration switch || log "old switch rc=$?"
    fi
    [ "$(findmnt -n -o SOURCE $S)" = "$(readlink -f $OLDDEV)" ] || { umount $S 2>/dev/null; mount $OLDDEV $S; }
    mountpoint -q /var/lib/tailscale || mount --bind $S/tailscale /var/lib/tailscale
  fi
  restore_units
  log "rolled back: $S is $(findmnt -n -o SOURCE,FSTYPE $S)"
}
trap 'rc=$?; if [ $rc -ne 0 ] && [ $phase != preflight ] && [ $phase != done ]; then rollback; fi' EXIT

log "=== cutover start (DRY=${DRY:-0})"
[ -x "$SYS/bin/switch-to-configuration" ] || die "no prebuilt system at $D/system"
grep -Eq "disk-state-agents-state-xfs +$S +xfs" "$SYS/etc/fstab" || die "prebuilt fstab does not mount the xfs disk"
[ "$(findmnt -n -o FSTYPE $S)" = ext4 ] || die "$S is not the old ext4 disk"
[ -e $NEWDEV ] && mountpoint -q $NEW || die "new disk not mounted at $NEW"
age=$(( $(date +%s) - $(cat $D/presync-ok 2>/dev/null || echo 0) ))
[ $age -lt 86400 ] || die "last successful presync is ${age}s old"
log "preflight ok: last presync ${age}s ago, new disk $(df -h --output=used,avail $NEW | tail -1)"
[ "${DRY:-0}" = 1 ] && { log "dry run, stopping here"; exit 0; }

# 1) Live catch-up, still no downtime: makes the final pass small.
systemctl stop migrate-presync.service 2>/dev/null
bash $D/presync.sh || log "catch-up rc=$? (continuing, the final pass copies everything)"

# 2) Stop everything that uses the disk.
phase=stop; T0=$(date +%s); log "--- downtime starts"
mapfile -t UNITS < <(systemctl list-dependencies --reverse --plain --no-legend "$MNT" |
  awk '{print $1}' | grep -Ev "^($MNT|.*\.target|.*\.slice|tailscaled\.service)$" |
  while read -r u; do systemctl is-active -q "$u" && echo "$u"; done)
for t in atlas-build-sweep.timer fstrim.timer atlas-docker-prune.timer agents-process-watch.timer; do
  systemctl is-active -q $t && UNITS+=("$t")
done
for u in t3code.service tailscale-t3code-serve.service tailscaled-t3code.service; do
  systemctl is-active -q $u && [[ " ${UNITS[*]} " != *" $u "* ]] && UNITS+=("$u")
done
mapfile -t CONTAINERS < <(docker ps -q | while read -r c; do
  docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' "$c" | grep -q "$S" && echo "$c"; done)
log "stopping: ${UNITS[*]} containers: ${CONTAINERS[*]:-none}"
[ ${#CONTAINERS[@]} -gt 0 ] && docker stop -t 20 "${CONTAINERS[@]}"
systemctl stop "${UNITS[@]}"
loginctl terminate-user nicolai 2>/dev/null
systemctl stop tailscaled.service    # its logs live on the disk (bind mount)
for sig in TERM KILL; do
  pids=$(fuser -m $S 2>/dev/null); [ -z "${pids// /}" ] && break
  log "kill -$sig $pids"; kill -$sig $pids 2>/dev/null; sleep 10
done
pids=$(fuser -m $S 2>/dev/null); [ -z "${pids// /}" ] || die "still in use: $pids"

# 3) Final pass, nothing is writing now.
phase=sync; log "final sync"
rsync -aHAX --numeric-ids --inplace --delete --stats --filter="merge $D/excludes" $S/ $NEW/ > $D/final-sync.txt 2>&1
rc=$?; [ $rc -eq 0 ] || die "final rsync rc=$rc"
log "final sync done $(( $(date +%s) - T0 ))s into downtime: $(grep -E 'transferred file size' $D/final-sync.txt)"

# 4) Swap the mounts by switching to the prebuilt system (fstab: xfs disk).
phase=switch
umount /var/lib/tailscale && umount $S && umount $NEW || die "umount failed"
nix-env -p /nix/var/nix/profiles/system --set "$SYS" || die "profile"
"$SYS"/bin/switch-to-configuration switch || log "switch rc=$? (checking mounts)"
mountpoint -q $S || systemctl start "$MNT"
[ "$(findmnt -n -o FSTYPE $S)" = xfs ] || die "$S is not xfs after switch"
mountpoint -q /var/lib/tailscale || systemctl start var-lib-tailscale.mount
mountpoint -q /var/lib/tailscale || die "tailscale state not mounted"

# 5) Bring everything back.
restore_units
sleep 15
systemctl is-active -q t3code.service || die "t3code did not start"
phase=done
log "--- downtime ends: $(( $(date +%s) - T0 ))s. $S = $(findmnt -n -o SOURCE,FSTYPE $S)"
mkdir -p /mnt/state-old && mount -o ro $OLDDEV /mnt/state-old && log "old disk read-only at /mnt/state-old"
log "=== cutover done"
