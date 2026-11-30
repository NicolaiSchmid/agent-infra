#!/usr/bin/env bash
# First copy of the t3code worktrees, deduplicated as it goes: each worktree
# starts as a reflink clone of the previous one of the same project (no data
# written), then `rsync --checksum` rewrites only the files whose content
# differs and deletes the extra ones. Identical files stay shared XFS extents.
# Afterwards presync.sh keeps them current (size+mtime match, so it skips them).
# Resumable: finished worktrees are listed in $D/seed-done.
set -uo pipefail
S=/srv/agents-state/t3code/worktrees; NEW=${NEW:-/mnt/state-new}; N=$NEW/t3code/worktrees
D=/root/migrate; DONE=$D/seed-done; LOG=$D/seed.log
mountpoint -q "$NEW" || { echo "$NEW not mounted"; exit 1; }
touch $DONE
# Directory skeleton (projects + worktree dirs) with owners and modes.
rsync -dlptgoD /srv/agents-state/ "$NEW/"; rsync -dlptgoD /srv/agents-state/t3code/ "$NEW/t3code/"
rsync -a --include='/*/' --include='/*/*/' --exclude='*' $S/ $N/
RS=(rsync -aHAX --numeric-ids --inplace --delete --filter='-p node_modules/' --filter='-p .next/' --filter='-p .turbo/')
echo "$(date -Is) seed start $(df -h --output=used,avail $NEW | tail -1)" >> $LOG
for proj in $S/*/; do
  p=$(basename "$proj"); prev=
  # Newest first: the most similar neighbours are usually adjacent in time.
  while read -r wt; do
    w=$(basename "$wt"); dst=$N/$p/$w
    if grep -qxF "$p/$w" $DONE; then prev=$dst; continue; fi
    t=$(date +%s)
    if [ -n "$prev" ]; then
      cp -a --reflink=always "$prev/." "$dst/" 2>/dev/null
      "${RS[@]}" --checksum "$wt/" "$dst/"; rc=$?
    else
      "${RS[@]}" "$wt/" "$dst/"; rc=$?
    fi
    if [ $rc -eq 0 ] || [ $rc -eq 24 ]; then echo "$p/$w" >> $DONE; prev=$dst; else echo "$(date +%T) rc=$rc $p/$w" >> $LOG; fi
  done < <(ls -dt "$proj"*/ 2>/dev/null | sed 's:/$::')
  echo "$(date +%T) $p done $(df -h --output=used,avail $NEW | tail -1)" >> $LOG
done
echo "$(date -Is) seed done" >> $LOG
