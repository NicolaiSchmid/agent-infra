#!/usr/bin/env bash
# Install node_modules on the new disk for every pnpm checkout that has them on
# the old one (the build sweep removes them after 7 idle days, so these are the
# active ones). Runs in a private mount namespace with the new disk bind-mounted
# at /srv/agents-state, so pnpm records the final paths (store, virtual store)
# and nothing has to be relinked after the switch. Run after a presync.
set -uo pipefail
S=/srv/agents-state; NEW=${NEW:-/mnt/state-new}; D=/root/migrate; LOG=$D/preinstall.log
mountpoint -q "$NEW" || { echo "$NEW not mounted"; exit 1; }
find $S/t3code/worktrees $S/workspace -maxdepth 4 -name node_modules -prune -type d -printf '%h\n' 2>/dev/null |
  sort -u | while read -r d; do [ -f "$d/pnpm-lock.yaml" ] && [ -d "$NEW${d#$S}" ] && echo "$d"; done > $D/preinstall.list
echo "$(date -Is) preinstall: $(wc -l < $D/preinstall.list) checkouts" >> $LOG
exec unshare -m --propagation private bash -c '
  mount --bind "$1" "$2" || exit 1
  ok=0; fail=0
  while read -r d; do
    [ -d "$d/node_modules/.pnpm" ] && { ok=$((ok+1)); continue; }   # done in an earlier run
    t=$(date +%s)
    if timeout 900 runuser -l nicolai -c "cd \"$d\" && CI=1 pnpm install --frozen-lockfile --prefer-offline --reporter=silent" \
         > /dev/null 2>> "$3/preinstall-errors.log"; then ok=$((ok+1)); r=ok; else fail=$((fail+1)); r=FAIL; fi
    echo "$(date +%T) $r $(( $(date +%s) - t ))s $d" >> "$3/preinstall.log"
  done < "$3/preinstall.list"
  echo "$(date -Is) preinstall done: ok=$ok fail=$fail" >> "$3/preinstall.log"
' _ "$NEW" "$S" "$D"
