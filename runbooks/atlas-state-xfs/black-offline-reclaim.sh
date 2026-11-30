#!/usr/bin/env bash
# One-shot offline repack: shut atlas down, repack the rest of both images at
# full speed (state from the saved cursor to the end, then root), start atlas.
# atlas is always started again (EXIT trap), also on errors or after MAXMIN.
# The 5-min reclaim timer stays stopped afterwards (it would stall t3code
# while the migration copy lowers free space below 100 GiB).
set -u
export PATH=/run/current-system/sw/bin
st=/var/lib/atlas-vm-reclaim; LOG=/root/offline-reclaim.log; MAXMIN=${MAXMIN:-75}
exec >>$LOG 2>&1
log(){ echo "$(date +%T) $*"; }
free(){ df -h --output=avail / | tail -1 | tr -d " "; }
start0=$(cat $st/cursor); s0=${start0#* }
log "begin; free $(free); cursor $start0"
systemctl stop atlas-vm-reclaim.timer
systemctl kill -s CONT atlas-vm-reclaim-full2 2>/dev/null; systemctl stop atlas-vm-reclaim-full2 atlas-vm-reclaim.service 2>/dev/null
log "shutting down atlas"; virsh shutdown atlas
for i in $(seq 1 60); do [ "$(virsh domstate atlas)" = "shut off" ] && break; sleep 5; done
if [ "$(virsh domstate atlas)" != "shut off" ]; then log "atlas did not shut down within 5 min; aborting, atlas left running"; exit 1; fi
finish(){ log "starting atlas"; virsh start atlas; log "atlas $(virsh domstate atlas); free $(free); cursor $(cat $st/cursor)"; }
trap finish EXIT
log "atlas off"; t0=$(date +%s); deadline=$((t0 + MAXMIN*60))
while [ "$(date +%s)" -lt $deadline ]; do
  STATE_DIRECTORY=$st bash /root/vm-reclaim-full.sh || { log "reclaim rc=$?"; break; }
  c=$(cat $st/cursor); log "cursor $c; free $(free); $(( $(date +%s) - t0 ))s"
  if [ "${c% *}" = 0 ] && [ "${c#* }" -lt "$s0" ]; then log "pass complete"; break; fi
done
