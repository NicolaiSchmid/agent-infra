#!/usr/bin/env bash
# Delete perishable data (never copied to XFS) from the OLD ext4 image, then fstrim.
export PATH=/run/current-system/sw/bin
O=/mnt/atlas-old; log(){ echo "$(date +%T) $* old_used=$(df -B1G --output=used $O|tail -1|tr -d " ")G black_free=$(df -B1G --output=avail /|tail -1|tr -d " ")G"; }
mountpoint -q $O || exit 1
log start
for d in $O/nicolai/.local/share/pnpm/store $O/nicolai/.local/share/pnpm/package-manager-store $O/nicolai/.bun/install/cache $O/nicolai/.npm $O/t3code/runtime/db-backup; do [ -e "$d" ] && { rm -rf "$d"; log "removed $d"; }; done
find $O/nicolai/.cache -mindepth 1 -maxdepth 1 ! -name tesseract-ocr -print0 | xargs -0 -r -P8 -n1 rm -rf; log "removed .cache/*"
find $O/tmp -mindepth 1 -maxdepth 1 -print0 | xargs -0 -r -P8 -n1 rm -rf; log "removed tmp/*"
fstrim -v $O; log "trim 1"
find $O -xdev \( -name node_modules -o -name .next -o -name .turbo \) -type d -prune -print0 | xargs -0 -r -P8 -n4 rm -rf; log "removed node_modules/.next/.turbo"
fstrim -v $O; log "trim 2 done"
