#!/usr/bin/env bash
set -euo pipefail
umask 077
state=${HOVOD_STATE:-/Users/Shared/hovod}
envfile=${HOVOD_ENV:-$state/private/runtime.env}
service_user=${HOVOD_USER:-_hovod}
export HOVOD_STATE="$state" HOVOD_USER="$service_user"
mode=${1:?service name required}
shift

if [ "$mode" = init ]; then
  if [ -L "$state" ] || [ -L "$state/private" ] || [ -L "$envfile" ]; then
    echo "Refusing symlinked Hovod state/secrets" >&2; exit 1
  fi
  mkdir -p "$state/private" "$state/tailscale"
  if [ "$(id -u)" = 0 ]; then
    if [ -e "$envfile" ] && [ "$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_uid)' "$envfile")" != 0 ]; then
      echo "Refusing a runtime env not owned by root" >&2; exit 1
    fi
    chown root:wheel "$state" "$state/private" "$state/tailscale"
  fi
  chmod 711 "$state"
  chmod 700 "$state/private" "$state/tailscale"
  for dir in mysql redis garage garage/meta garage/data uploads work home; do
    mkdir -p "$state/$dir"
    chmod 700 "$state/$dir"
    if [ "$(id -u)" = 0 ]; then chown "$service_user" "$state/$dir"; fi
  done
  if [ ! -e "$envfile" ]; then
    # Atomic, never overwrite a partial/existing installation's secrets.
    temp=$(mktemp "$state/private/runtime.env.XXXXXX")
    trap 'rm -f "$temp"' EXIT
    rand() { openssl rand -hex 32; }
    db_password=$(rand)
    redis_password=$(rand)
    cat > "$temp" <<ENV
DB_PASSWORD=$db_password
DB_ADMIN_PASSWORD=$(rand)
DATABASE_URL=mysql://hovod:$db_password@127.0.0.1:${HOVOD_DB_PORT:-3307}/hovod
REDIS_PASSWORD=$redis_password
REDIS_URL=redis://:$redis_password@127.0.0.1:${HOVOD_REDIS_PORT:-6380}
JWT_SECRET=$(rand)
API_KEY_SECRET=$(rand)
GARAGE_RPC_SECRET=$(rand)
S3_ACCESS_KEY_ID=GK$(openssl rand -hex 12)
S3_SECRET_ACCESS_KEY=$(rand)
S3_ENDPOINT=http://127.0.0.1:${HOVOD_S3_PORT:-3900}
S3_REGION=garage
S3_BUCKET=hovod-vod
S3_FORCE_PATH_STYLE=true
S3_PUBLIC_ACL=false
AWS_REQUEST_CHECKSUM_CALCULATION=WHEN_REQUIRED
APP_URL=https://hovod.takaya-buri.ts.net
CORS_ORIGIN=https://hovod.takaya-buri.ts.net
S3_PUBLIC_ENDPOINT=https://hovod.takaya-buri.ts.net
S3_PUBLIC_BASE_URL=https://hovod.takaya-buri.ts.net/vod
HOST=127.0.0.1
PORT=${HOVOD_API_PORT:-3905}
UPLOAD_DIR=$state/uploads
WORK_DIR=$state/work
NODE_ENV=production
REGISTRATION_ENABLED=true
AI_ENABLED=false
HOVOD_VIDEO_ENCODER=videotoolbox
WORKER_CONCURRENCY=2
FFMPEG_THREADS=4
DB_POOL_SIZE=10
ENV
    chmod 600 "$temp"
    mv "$temp" "$envfile"
    trap - EXIT
  fi
  chmod 600 "$envfile"
  exit
fi

if [ "${HOVOD_DROPPED:-0}" != 1 ] && [ "$mode" != tailscaled ] && [ "$mode" != serve ]; then
  set -a
  . "$envfile"
  set +a
fi
export HOME="$state/home" TMPDIR="$state/work"
# launchd starts the launcher as root so secrets stay root:wheel 0600. Drop
# all supplementary groups and uid before executing any database/app code.
if [ "$(id -u)" = 0 ] && [ "${HOVOD_DROPPED:-0}" != 1 ] && [ "$mode" != tailscaled ] && [ "$mode" != serve ]; then
  export HOVOD_DROPPED=1
  exec python3 -c 'import os,pwd,sys; u=pwd.getpwnam(os.environ["HOVOD_USER"]); os.setgroups([]); os.setgid(u.pw_gid); os.setuid(u.pw_uid); os.execv(sys.argv[1],sys.argv[1:])' "$HOVOD_RUNTIME" "$mode" "$@"
fi
# The recursive invocation inherits secrets but cannot re-open the root env.
wait_tcp() {
  python3 - "$1" <<'PY'
import socket, sys, time
for _ in range(120):
    try:
        with socket.create_connection(('127.0.0.1', int(sys.argv[1])), timeout=1): break
    except OSError: time.sleep(1)
else: raise SystemExit('dependency did not start')
PY
}
garage_cmd() { garage -c "$state/garage/config.toml" "$@"; }
case "$mode" in
  mariadb)
    if [ ! -d "$state/mysql/mysql" ]; then
      mariadb-install-db --no-defaults --datadir="$state/mysql" \
        --auth-root-authentication-method=normal --skip-test-db >/dev/null
    fi
    if [ ! -f "$state/mysql/.configured" ]; then
      mariadbd --no-defaults --datadir="$state/mysql" --socket="$state/mysql/mysql.sock" \
        --pid-file="$state/mysql/mysql.pid" --skip-networking &
      db_pid=$!
      trap 'kill -TERM "$db_pid" 2>/dev/null || true; wait "$db_pid" || true' EXIT
      for _ in {1..120}; do
        mariadb-admin --no-defaults --socket="$state/mysql/mysql.sock" -u root ping --silent >/dev/null 2>&1 && break
        kill -0 "$db_pid"
        sleep 1
      done
      # The temp socket sits in a 0700 directory; TCP stays disabled until auth
      # is configured. Credentials go through stdin, never SQL argv/logs.
      # A crash after ALTER USER but before the marker leaves initialized
      # credentials. Authenticate with them on retry, otherwise use the fresh
      # socket-only server's empty initial password.
      if MYSQL_PWD="$DB_ADMIN_PASSWORD" mariadb --no-defaults --socket="$state/mysql/mysql.sock" -u root -e 'SELECT 1' >/dev/null 2>&1; then
        export MYSQL_PWD="$DB_ADMIN_PASSWORD"
      else
        export MYSQL_PWD=''
      fi
      mariadb --no-defaults --socket="$state/mysql/mysql.sock" -u root <<SQL
CREATE DATABASE IF NOT EXISTS hovod;
CREATE USER IF NOT EXISTS 'hovod'@'127.0.0.1' IDENTIFIED BY '$DB_PASSWORD';
GRANT ALL PRIVILEGES ON hovod.* TO 'hovod'@'127.0.0.1';
DELETE FROM mysql.global_priv WHERE User = 'root' AND Host <> 'localhost';
FLUSH PRIVILEGES;
ALTER USER 'root'@'localhost' IDENTIFIED BY '$DB_ADMIN_PASSWORD';
SQL
      kill -TERM "$db_pid"
      wait "$db_pid"
      trap - EXIT
      unset MYSQL_PWD
      touch "$state/mysql/.configured"
    fi
    exec mariadbd --no-defaults --datadir="$state/mysql" --socket="$state/mysql/mysql.sock" \
      --pid-file="$state/mysql/mysql.pid" --bind-address=127.0.0.1 --port="${HOVOD_DB_PORT:-3307}" \
      --skip-name-resolve --innodb-buffer-pool-size=512M --max-connections=60
    ;;
  redis)
    cat > "$state/redis/redis.conf" <<CONF
bind 127.0.0.1
port ${HOVOD_REDIS_PORT:-6380}
protected-mode yes
requirepass $REDIS_PASSWORD
dir $state/redis
appendonly yes
save 300 10
CONF
    exec redis-server "$state/redis/redis.conf"
    ;;
  garage)
    cat > "$state/garage/config.toml" <<CONF
metadata_dir = "$state/garage/meta"
data_dir = "$state/garage/data"
db_engine = "lmdb"
replication_factor = 1
rpc_bind_addr = "127.0.0.1:${HOVOD_RPC_PORT:-3901}"
rpc_public_addr = "127.0.0.1:${HOVOD_RPC_PORT:-3901}"
[s3_api]
s3_region = "garage"
api_bind_addr = "127.0.0.1:${HOVOD_S3_PORT:-3900}"
[s3_web]
bind_addr = "127.0.0.1:${HOVOD_WEB_PORT:-3902}"
root_domain = ".web.hovod.invalid"
index = "index.html"
CONF
    exec garage -c "$state/garage/config.toml" server
    ;;
  storage-init)
    wait_tcp "${HOVOD_RPC_PORT:-3901}"
    # Retry until Garage's RPC handler, not just its TCP listener, is ready.
    for _ in {1..120}; do
      garage_cmd status >/dev/null 2>&1 && break
      sleep 1
    done
    if [ ! -e "$state/garage/.initialized" ]; then
      node_id=$(garage_cmd node id 2>/dev/null | cut -d@ -f1)
      # A crash after layout apply but before the marker must be restartable.
      if garage_cmd layout show | grep -q 'Current cluster layout version: 0'; then
        garage_cmd layout assign -z forge -c 60G "$node_id"
        garage_cmd layout apply --version 1
      fi
      garage_cmd bucket info "$S3_BUCKET" >/dev/null 2>&1 || garage_cmd bucket create "$S3_BUCKET"
      # Garage's import CLI takes secrets as argv; suppress its output. The
      # long-lived API/worker receive keys only through their environment.
      garage_cmd key info "$S3_ACCESS_KEY_ID" >/dev/null 2>&1 || \
        garage_cmd key import --yes -n hovod "$S3_ACCESS_KEY_ID" "$S3_SECRET_ACCESS_KEY" >/dev/null
      garage_cmd bucket allow --read --write --owner "$S3_BUCKET" --key "$S3_ACCESS_KEY_ID" >/dev/null
      garage_cmd bucket website --allow "$S3_BUCKET"
      garage_cmd bucket set-quotas --max-size 60G "$S3_BUCKET"
      touch "$state/garage/.initialized"
    fi
    ;;
  api)
    wait_tcp "${HOVOD_DB_PORT:-3307}"
    wait_tcp "${HOVOD_REDIS_PORT:-6380}"
    until [ -f "$state/garage/.initialized" ]; do sleep 1; done
    cd "$HOVOD_APP/apps/api"
    exec node dist/index.js
    ;;
  worker)
    # The API runs migrations before listening; never race worker queries.
    wait_tcp "${HOVOD_API_PORT:-3905}"
    cd "$HOVOD_APP/apps/worker"
    exec node dist/index.js
    ;;
  gateway)
    wait_tcp "${HOVOD_API_PORT:-3905}"
    exec node "$HOVOD_GATEWAY"
    ;;
  tailscaled)
    exec tailscaled --tun=userspace-networking --statedir="$state/tailscale" \
      --socket="$state/tailscale/tailscaled.sock" --port=41642
    ;;
  serve)
    ts() { tailscale --socket="$state/tailscale/tailscaled.sock" "$@"; }
    until ts status --json >/dev/null 2>&1; do sleep 1; done
    if ! ts status --json | jq -e '.BackendState == "Running"' >/dev/null; then
      # The login URL is written to launchd's serve.log. No authkey is needed.
      ts up --hostname=hovod --accept-dns=false --accept-routes=false
    fi
    hostname=$(ts status --json | jq -r '.Self.DNSName | rtrimstr(".")')
    if [ "$hostname" != hovod.takaya-buri.ts.net ]; then
      echo "Unexpected tailnet name $hostname; update APP_URL/S3 URLs before serving" >&2
      exit 1
    fi
    wait_tcp "${HOVOD_GATEWAY_PORT:-3910}"
    ts serve --bg --https=443 "http://127.0.0.1:${HOVOD_GATEWAY_PORT:-3910}"
    ;;
  *) echo "Unknown service: $mode" >&2; exit 2 ;;
esac
