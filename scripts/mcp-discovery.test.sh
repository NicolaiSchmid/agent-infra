#!/usr/bin/env bash
# Serves black's rendered MCP discovery config (hosts/black/mcp-discovery.nix)
# with its pinned nginx image and checks every answer against what June's
# Convex returns (apps/june/convex/mcpHttp.ts in NicolaiSchmid/june).
# Usage: scripts/mcp-discovery.test.sh <rendered compose JSON>
set -euo pipefail
compose=$1
image=$(jq -r .services.nginx.image "$compose")
conf=$(jq -r '.services.nginx.volumes[0] | split(":")[0]' "$compose")
name=mcp-discovery-test-$$
docker run -d --rm --name "$name" --read-only --tmpfs /tmp -p 127.0.0.1::8080 \
  -v "$conf:/etc/nginx/nginx.conf:ro" "$image" >/dev/null
trap 'docker stop "$name" >/dev/null' EXIT
port=$(docker port "$name" 8080/tcp | head -1 | sed 's/.*://')
base=http://127.0.0.1:$port
for _ in $(seq 50); do curl -fs -o /dev/null "$base/healthz" && break; sleep 0.2; done

fail=0
check() { # description, expected, actual
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected [$2], got [$3]"; fail=1; fi
}
hosts=$(jq -r '.services.nginx.labels[] | select(test("routers.*rule=")) | capture("Host\\(`(?<h>[^`]+)`\\)").h' "$compose" | sort | tr '\n' ' ')
# Every June production host must have its router; an empty list would
# otherwise skip every check below.
check "routed hosts" "apis.junepartner.com june-http.convex.modusservice.com mcp.junepartner.com " "$hosts"
for host in $hosts; do
  # The MCP endpoint's path on each host; mcp.junepartner.com serves it at `/`.
  case $host in mcp.junepartner.com) path=/ meta_path=/.well-known/oauth-protected-resource ;;
    *) path=/mcp meta_path=/.well-known/oauth-protected-resource/mcp ;;
  esac
  meta=$(curl -s -H "Host: $host" "$base$meta_path")
  check "$host metadata" \
    "{\"resource\":\"https://$host$path\",\"authorization_servers\":[\"https://miraculous-value-31.authkit.app\"],\"bearer_methods_supported\":[\"header\"],\"scopes_supported\":[]}" "$meta"
  check "$host metadata headers" "application/json|public, max-age=3600" \
    "$(curl -s -o /dev/null -w '%{content_type}|%header{cache-control}' -H "Host: $host" "$base$meta_path")"
  for method in GET DELETE; do
    check "$host $method $path" "405|POST|0" \
      "$(curl -s -o /dev/null -w '%{http_code}|%header{allow}|%{size_download}' -X "$method" -H "Host: $host" "$base$path")"
  done
done
# On the root host the /mcp forms are Convex's, never nginx's.
check "mcp.junepartner.com /mcp" "404" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: mcp.junepartner.com' "$base/mcp")"
check "unknown host" "404" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: example.com' "$base/.well-known/oauth-protected-resource/mcp")"
check "health check" "200|0" "$(curl -s -o /dev/null -w '%{http_code}|%{size_download}' "$base/healthz")"
check "other path" "404" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: apis.junepartner.com' "$base/health")"
exit $fail
