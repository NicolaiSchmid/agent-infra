#!/usr/bin/env bash
# Stages a T3 server update the way T3's in-app updater does (pending update in
# runtime/service-state.json), with t3code stopped. On its next start the
# Nix-provided protocol-3 launcher backs up the database (runtime/db-backup/<id>),
# starts the target as a trial, commits when it reports prepared, and otherwise
# restores the backup and returns to the old version (trial timeout 30 min).
# Usage: stage-t3-upgrade.sh <target-version> <runtime-store-path>
set -euo pipefail
export PATH=/run/current-system/sw/bin
V=$1; SRC=$2
B=/srv/agents-state/t3code; R=$B/runtime; S=$R/service-state.json
DB=$B/userdata/statev2.sqlite
test "$(cat "$SRC/.install-complete")" = "$V"; test -x "$SRC/t3"
jq -e '.protocol == 3 and (.update.status? // "") != "pending"' "$S" >/dev/null
FROM=$(jq -r .activeVersion "$S")
[ "$FROM" != "$V" ] || { echo "already on $V"; exit 0; }
systemctl is-active -q t3code && { echo "stop t3code first"; exit 1; }
cp -p "$S" "$R/service-state.json.pre-$V"
if [ ! -e "$R/versions/$V" ]; then
  rm -rf "$R/versions/.stage-$V"; cp -R "$SRC/." "$R/versions/.stage-$V"
  chmod -R u+w "$R/versions/.stage-$V"; chown -R nicolai:users "$R/versions/.stage-$V"
  mv "$R/versions/.stage-$V" "$R/versions/$V"
fi
"$R/versions/$V/t3" --version
jq -n --arg from "$FROM" --arg to "$V" --arg db "$DB" --arg id "$(cat /proc/sys/kernel/random/uuid)" \
  '{protocol:3, activeVersion:$from, update:{id:$id, fromVersion:$from, targetVersion:$to, dbPath:$db, status:"pending"}}' > "$S.new"
chown nicolai:users "$S.new"; chmod 600 "$S.new"; mv "$S.new" "$S"
echo "staged $FROM -> $V:"; cat "$S"
