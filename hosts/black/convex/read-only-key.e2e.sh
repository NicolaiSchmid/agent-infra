#!/usr/bin/env bash
# Starts a Convex image (default: convex/compose.yaml's; CI passes every
# image black runs, deployments.nix overrides included) with a throwaway
# instance secret, mints a read-only key (read-only-key.py) and checks what
# the backend lets it do: the log stream the pollers read is allowed, writes
# and new exports are refused, and the reads a read-only key keeps
# (environment variables, existing exports) still answer, so the residual
# in runbooks/convex-scoped-keys.md stays true. Needs docker and a python3
# with `cryptography`. No real key or secret is involved.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
image=${1:-$(sed -n 's/^ *image: *\(ghcr.io\/convex\/convex-backend.*\)/\1/p' "$here/compose.yaml")}
echo "image: $image"
work=$(mktemp -d)
name=convex-read-only-key-e2e-$$
port=${PORT:-38211}
trap 'docker rm -f "$name" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
secret=$(python3 -c 'import os; print(os.urandom(32).hex())')
printf 'INSTANCE_SECRET=%s\n' "$secret" > "$work/env"
docker run --rm --entrypoint ./generate_key "$image" ro-test "$secret" 2>/dev/null > "$work/full"
python3 "$here/read-only-key.py" ro-test "$work/env" > "$work/ro"
python3 "$here/read-only-key.py" --check ro-test "$work/env" "$work/ro"
if python3 "$here/read-only-key.py" --check ro-test "$work/env" "$work/full" 2>/dev/null; then
  echo "a full key passed --check" >&2; exit 1
fi
docker run -d --name "$name" -p "127.0.0.1:$port:3210" -e INSTANCE_NAME=ro-test -e INSTANCE_SECRET="$secret" -e DISABLE_BEACON=true "$image" >/dev/null
url=http://127.0.0.1:$port
for _ in $(seq 120); do curl -fsS -o /dev/null "$url/version" 2>/dev/null && break; sleep 1; done

failures=0
expect() { # expect <status> <key file> <what> <curl args...>
  local want=$1 keyfile=$2 what=$3; shift 3
  local got
  got=$(curl -sS -m 90 -o "$work/body" -w '%{http_code}' -H "Authorization: Convex $(cat "$work/$keyfile")" -H 'Convex-Client: npm-cli-1.32.0' "$@")
  if [ "$got" = "$want" ]; then echo "ok   $keyfile $what: $got"; else echo "FAIL $keyfile $what: $got, want $want: $(head -c 200 "$work/body")"; failures=$((failures + 1)); fi
}
latest='{"path":"_system/cli/exports:getLatest","args":{},"format":"json"}'
# One export through the full key, as the backup job makes it.
expect 200 full "request export" -X POST "$url/api/export/request/zip?includeStorage=true"
for _ in $(seq 60); do
  curl -fsS -X POST -H "Authorization: Convex $(cat "$work/full")" -H 'content-type: application/json' -d "$latest" "$url/api/query" > "$work/latest"
  python3 -c 'import json,sys; sys.exit(json.load(open(sys.argv[1]))["value"]["state"] != "completed")' "$work/latest" && break
  sleep 2
done
ts=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["value"]["start_ts"])' "$work/latest")

# What the poller needs: allowed.
expect 200 ro "stream function logs" "$url/api/stream_function_logs?cursor=0"
# Refused to a read-only key.
expect 403 ro "request export (CreateBackups)" -X POST "$url/api/export/request/zip?includeStorage=true"
expect 403 ro "write environment variables" -X POST -H 'content-type: application/json' -d '{"changes":[{"name":"E2E","value":"1"}]}' "$url/api/update_environment_variables"
expect 403 ro "snapshot import (ImportBackups)" -X POST "$url/api/import/start_upload"
# The residual: still readable with a read-only key.
expect 200 ro "list environment variables" "$url/api/v1/list_environment_variables"
expect 200 ro "download existing export" "$url/api/export/zip/$ts"
expect 200 ro "system query" -X POST -H 'content-type: application/json' -d "$latest" "$url/api/query"
# Convex answers 200 with an error in the body too: the query must succeed
# and return the export made above.
python3 -c 'import json,sys; b=json.load(open(sys.argv[1])); sys.exit(not (b.get("status") == "success" and str(b["value"]["start_ts"]) == sys.argv[2]))' "$work/body" "$ts" \
  || { echo "FAIL ro system query did not return the export: $(head -c 200 "$work/body")"; failures=$((failures + 1)); }
# A mutation through a read-only key answers 200 with an error body.
expect 200 ro "run mutation (refused in body)" -X POST -H 'content-type: application/json' -d '{"path":"_system/frontend/clearTablePage","args":{},"format":"json"}' "$url/api/mutation"
grep -q 'do not have permission' "$work/body" || { echo "FAIL ro mutation not refused: $(head -c 200 "$work/body")"; failures=$((failures + 1)); }
[ "$failures" = 0 ] || { echo "$failures check(s) failed" >&2; exit 1; }
echo "read-only key behaves as documented"
