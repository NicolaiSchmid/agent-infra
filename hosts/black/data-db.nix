# Self-hosted libSQL (sqld) for June's user-created databases ("data-db"):
# one server per June deployment, each database an sqld namespace that the
# deployment's Convex creates and deletes at runtime through the admin API
# (June repository, .plans/2026-12-15-databases-on-black.md). Modelled on
# executor-db.nix, which holds one database per server. Operations:
# runbooks/black-data-db.md.
#
# Per instance <name> (data-db/instances.nix), from the template
# data-db/compose.yaml:
# - server in compose project data-db-<name>: data in
#   <stateDir>/data-db/<name> (one directory per namespace under
#   data/dbs/), reached by its one Convex backend on the internal docker
#   network data-db-<name> as http://data-db-<name>:8080 (data) and
#   http://data-db-<name>:9090 (admin; convex.nix joins the backend to it),
#   and by the host on 127.0.0.1:<port> and :<adminPort>; never on Traefik;
# - secrets/data-db-<name>-jwt.key (Ed25519, root, 0600) and
#   secrets/data-db-<name>-admin.key (random), each generated once; the
#   server gets the public half and the admin key. `data-db-token <name>`
#   signs a global token; `data-db-convex-env <name>` writes the URLs, the
#   admin key and the signing key into the Convex deployment's environment
#   (operator-run, never by a unit), so Convex signs its own short-lived
#   token per namespace;
# - data-db-<name>-backup.timer: daily, a SQL dump of every namespace into
#   the Garage bucket data-db-<name>-backups (daily/<UTC time>/<ns>.sql.gz),
#   kept 30 days (newest run always kept), and the same dumps into the
#   Storage Box repository as archive series data-db-<name> (storage-box.nix;
#   receipt /var/lib/product-backup/data-db-<name>.json, checked hourly);
# - data-db-<name>-health.timer: every 5 minutes, /health and an
#   authenticated admin call; a failure of either timer reports the data-db
#   check to June (scripts/june-alert.py), and its next success resolves it.
# All instances share datadb.slice, outside client-data.slice and
# executordb.slice, so neither a demo deployment nor the integration
# registry competes with them for memory.
{stateDir}: {
  config,
  pkgs,
  lib,
  ...
}: let
  inherit (import ./data-db/instances.nix) instances;
  docker = "${config.virtualisation.docker.package}/bin/docker";
  secrets = "${stateDir}/secrets";

  dataDir = name: "${stateDir}/data-db/${name}";
  # SQLD_DB_PATH (compose.yaml) is data/ inside the mount; sqld keeps one
  # directory per namespace under dbs/.
  namespacesDir = name: "${dataDir name}/data/dbs";
  keyFile = name: "${secrets}/data-db-${name}-jwt.key";
  pubFile = name: "${secrets}/data-db-${name}-jwt.pub";
  adminKeyFile = name: "${secrets}/data-db-${name}-admin.key";
  adminEnvFile = name: "${secrets}/data-db-${name}-admin.env";
  backupSecretsFile = name: "${secrets}/data-db-${name}-backup.env";
  network = name: "data-db-${name}";
  envFile = name: i:
    pkgs.writeText "data-db-${name}.env" ''
      DATADB_NAME=${name}
      DATADB_DATA_DIR=${dataDir name}
      DATADB_JWT_PUB=${pubFile name}
      DATADB_ADMIN_ENV=${adminEnvFile name}
      DATADB_PORT=${toString i.port}
      DATADB_ADMIN_PORT=${toString i.adminPort}
      DATADB_MEMORY=${i.memory}
    '';
  compose = name: i: "${docker} compose -p data-db-${name} --project-directory ${dataDir name} -f ${./data-db/compose.yaml} --env-file ${envFile name i}";
  # curl reads the admin header from a file descriptor, so the key never
  # shows in a process list.
  adminHeader = name: ''-H @<(printf 'Authorization: Basic %s\n' "$(cat ${adminKeyFile name})")'';

  # Signs a global JWT for sqld with an instance's key: `data-db-token <name>
  # [rw|ro] [seconds]`. It opens every namespace of the instance; Convex never
  # gets one (it signs per-namespace tokens itself). Without seconds the token
  # does not expire; it stops working when the key is replaced (runbook:
  # rotate the keys).
  token = pkgs.writeShellApplication {
    name = "data-db-token";
    runtimeInputs = with pkgs; [openssl coreutils];
    text = ''
      name=''${1:?usage: data-db-token <name> [rw|ro] [seconds]}
      access=''${2:-rw}
      case "$access" in rw | ro) ;; *) echo "access must be rw or ro" >&2; exit 2 ;; esac
      case "$name" in ${lib.concatStringsSep " | " (lib.attrNames instances)}) ;; *) echo "unknown instance $name" >&2; exit 2 ;; esac
      key=${secrets}/data-db-$name-jwt.key
      b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
      claims="{\"a\":\"$access\""
      if [ -n "''${3:-}" ]; then claims="$claims,\"exp\":$(( $(date +%s) + $3 ))"; fi
      claims="$claims}"
      header=$(printf '{"alg":"EdDSA","typ":"JWT"}' | b64url)
      payload=$(printf '%s' "$claims" | b64url)
      msg=$(mktemp)
      trap 'rm -f "$msg"' EXIT
      printf '%s.%s' "$header" "$payload" > "$msg"
      signature=$(openssl pkeyutl -sign -rawin -inkey "$key" -in "$msg" | b64url)
      printf '%s.%s.%s\n' "$header" "$payload" "$signature"
    '';
  };

  # Points an instance's Convex deployment at it through the backend's admin
  # API on loopback: DATA_DB_URL, DATA_DB_ADMIN_URL, DATA_DB_ADMIN_KEY and
  # DATA_DB_SIGNING_KEY (the Ed25519 private key, PKCS#8 DER in standard
  # base64, one line; June's Convex signs 5-minute tokens for one namespace
  # with it). Prints only the variable names. The rollout step of the
  # runbook, and again after a key rotation; no unit runs it.
  convexEnv = pkgs.writeShellApplication {
    name = "data-db-convex-env";
    runtimeInputs = with pkgs; [curl jq openssl coreutils];
    text = ''
      name=''${1:?usage: data-db-convex-env <name>}
      case "$name" in
        ${lib.concatStrings (lib.mapAttrsToList (n: i: ''
          ${n}) convex=${i.convex}; port=${toString (import ./convex/deployments.nix).deployments.${i.convex}.cloudPort} ;;
        '')
        instances)}
        *) echo "unknown instance $name" >&2; exit 2 ;;
      esac
      jq -n \
        --arg url "http://data-db-$name:8080" \
        --arg adminUrl "http://data-db-$name:9090" \
        --rawfile adminKey "${secrets}/data-db-$name-admin.key" \
        --arg signingKey "$(openssl pkey -in "${secrets}/data-db-$name-jwt.key" -outform DER | openssl base64 -A)" \
        '{changes: [
          {name: "DATA_DB_URL", value: $url},
          {name: "DATA_DB_ADMIN_URL", value: $adminUrl},
          {name: "DATA_DB_ADMIN_KEY", value: ($adminKey | rtrimstr("\n"))},
          {name: "DATA_DB_SIGNING_KEY", value: $signingKey}
        ]}' |
        curl -fsS -X POST -H @<(printf 'Authorization: Convex %s\n' "$(cat ${secrets}/convex-$convex-admin-key)") \
          -H 'content-type: application/json' --data-binary @- \
          "http://127.0.0.1:$port/api/update_environment_variables" >/dev/null
      echo "convex-$convex: set DATA_DB_URL=http://data-db-$name:8080, DATA_DB_ADMIN_URL=http://data-db-$name:9090, DATA_DB_ADMIN_KEY and DATA_DB_SIGNING_KEY"
    '';
  };

  health = name: i:
    pkgs.writeShellApplication {
      name = "data-db-${name}-health";
      runtimeInputs = with pkgs; [curl coreutils];
      text = ''
        curl -fsS --max-time 10 "http://127.0.0.1:${toString i.port}/health" >/dev/null
        # The admin API answers /health only with the admin key (401
        # without), so this proves the key and the admin listener.
        curl -fsS --max-time 10 ${adminHeader name} "http://127.0.0.1:${toString i.adminPort}/health" >/dev/null
      '';
    };

  backup = name: i:
    pkgs.writeShellApplication {
      name = "data-db-${name}-backup";
      runtimeInputs = with pkgs; [curl rclone gzip coreutils gnugrep gnused findutils];
      text = ''
        url=http://127.0.0.1:${toString i.port}
        admin=http://127.0.0.1:${toString i.adminPort}
        set -a
        # shellcheck source=/dev/null
        . ${backupSecretsFile name}
        set +a
        export RCLONE_CONFIG_GARAGE_TYPE=s3 RCLONE_CONFIG_GARAGE_PROVIDER=Other \
          RCLONE_CONFIG_GARAGE_ENDPOINT=http://127.0.0.1:3900 RCLONE_CONFIG_GARAGE_REGION=garage \
          RCLONE_CONFIG_GARAGE_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID" \
          RCLONE_CONFIG_GARAGE_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY"
        dest=garage:data-db-${name}-backups/daily
        run=$(date -u +%Y-%m-%dT%H%M%SZ)

        umask 077
        work=$(mktemp -d)
        trap 'rm -rf "$work"' EXIT
        mkdir "$work/dumps"
        # sqld writes data/ at its first start; without it the listing below
        # would silently find nothing.
        [ -d ${dataDir name}/data/metastore ] || { echo "no sqld data in ${dataDir name}" >&2; exit 1; }
        # The namespaces: sqld keeps one directory per namespace and has no
        # listing endpoint in v0.24.33 (runbook). The admin API confirms each
        # one; a 404 is a namespace deleted since the listing.
        failed=0 count=0
        while IFS= read -r -d "" ns; do
          if ! [[ "$ns" =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]*$ ]]; then
            echo "skipped a namespace directory with an unexpected name" >&2
            failed=1
            continue
          fi
          code=$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' ${adminHeader name} "$admin/v1/namespaces/$ns/stats") || code=000
          case "$code" in
            200) ;;
            404) echo "$ns: deleted since the listing"; continue ;;
            *) echo "$ns: admin API answered $code" >&2; failed=1; continue ;;
          esac
          # sqld's /dump: one consistent SQL text of the namespace, the same
          # format a restore replays (runbook: restore).
          dump="$work/dumps/$ns.sql"
          if curl -fsS --max-time 600 -H "Authorization: Bearer $(${token}/bin/data-db-token ${name} ro 900)" -H "x-namespace: $ns" "$url/dump" -o "$dump" &&
            tail -n 1 "$dump" | grep -qx 'COMMIT;'; then
            gzip -9 "$dump"
            count=$((count + 1))
          else
            echo "$ns: dump failed or does not end in COMMIT" >&2
            rm -f "$dump"
            failed=1
          fi
        done < <(find ${namespacesDir name} -mindepth 1 -maxdepth 1 -type d -printf '%f\0' 2>/dev/null | sort -z)

        # The run's index: one sha256sum line per dump. Uploaded even when
        # there are no namespaces, so every run leaves a dated directory.
        (cd "$work/dumps" && find . -name '*.sql.gz' -printf '%f\0' | sort -z | xargs -0 -r sha256sum) > "$work/SHA256SUMS"
        rclone copy "$work/dumps" "$dest/$run"
        rclone copyto "$work/SHA256SUMS" "$dest/$run/SHA256SUMS"
        echo "dumped $count namespaces, $(du -sb "$work/dumps" | cut -f1) bytes (gzip)"
        # Off-host: the same dumps as one archive in the Storage Box
        # repository (storage-box.nix). A namespace that failed above is
        # missing from it and fails the unit below; the others are kept. A
        # failure still lets the Garage retention run, then fails the unit,
        # which alerts.
        offhost_status=0
        ${lib.optionalString config.services.productBackup.enable ''
          ${config.system.build.productBackupDataDbRunner}/bin/product-backup-data-db ${name} "$work/dumps" || offhost_status=$?
        ''}

        # 30 days, the same as the Convex backups (convex.nix); never the
        # newest run. Run directories start with their UTC time.
        cutoff=$(date -u -d '30 days ago' +%Y-%m-%dT%H%M%SZ)
        rclone lsf --dirs-only "$dest" | sed 's:/$::' | sort | head -n -1 | while read -r old; do
          [[ "$old" < "$cutoff" ]] || continue
          rclone purge "$dest/$old"
          echo "removed $old"
        done
        if [ "$failed" != 0 ]; then
          echo "at least one namespace was not backed up" >&2
          exit 1
        fi
        exit "$offhost_status"
      '';
    };

  # Garage bucket and a key with access to only that bucket, for one
  # instance's backups. Idempotent; runs before each backup, so the server
  # itself never waits for Garage.
  provisionBackup = name:
    pkgs.writeShellScript "data-db-${name}-backup-provision" ''
      set -eu
      PATH=${lib.makeBinPath [config.virtualisation.docker.package pkgs.gawk pkgs.coreutils]}
      g() { docker exec garage /garage "$@"; }
      bucket=data-db-${name}-backups
      g bucket info "$bucket" >/dev/null 2>&1 || g bucket create "$bucket"
      g key info "$bucket" >/dev/null 2>&1 || g key create "$bucket" >/dev/null
      g bucket allow --read --write --owner "$bucket" --key "$bucket" >/dev/null
      file=${backupSecretsFile name}
      if [ ! -s "$file" ]; then
        umask 077
        info=$(g key info "$bucket" --show-secret)
        {
          echo "AWS_ACCESS_KEY_ID=$(awk '/^Key ID:/ {print $3}' <<<"$info")"
          echo "AWS_SECRET_ACCESS_KEY=$(awk '/^Secret key:/ {print $3}' <<<"$info")"
        } > "$file.tmp"
        mv "$file.tmp" "$file"
      fi
    '';

  # Black's alerts go to June's prod deployment (scripts/june-alert.py), for
  # every instance: June dedupes the repeats while the health timer keeps
  # failing every 5 minutes, writes the text and alerts its staff. A stamp
  # per unit, written once June accepted "firing", tells the next success to
  # report "resolved"; without one a success sends nothing.
  alertStamps = "/var/lib/data-db-alerts";
  alertUnit = description: script: {
    inherit description script;
    after = ["network-online.target"];
    wants = ["network-online.target"];
    path = [pkgs.python3 pkgs.coreutils];
    serviceConfig = {
      Type = "oneshot";
      UMask = "0077";
    };
    scriptArgs = "%i";
  };
  failureAlert = alertUnit "Report to June that data database unit %i failed" ''
    echo "<2>Data database unit $1 failed; June's databases may be down or not backed up. See runbooks/black-data-db.md" >&2
    python3 ${../../scripts/june-alert.py} june-prod data-db "$1" firing
    mkdir -p ${alertStamps}
    touch "${alertStamps}/$1.firing"
  '';
  recoveredAlert = alertUnit "Report to June that data database unit %i recovered" ''
    stamp="${alertStamps}/$1.firing"
    [ -e "$stamp" ] || exit 0
    python3 ${../../scripts/june-alert.py} june-prod data-db "$1" resolved
    rm -f "$stamp"
  '';

  instanceServices = name: i: {
    "data-db-${name}" = {
      description = "libSQL server for June data databases ${name}";
      wantedBy = ["multi-user.target"];
      after = ["docker.service" "datadb.slice"];
      requires = ["docker.service" "datadb.slice"];
      # Convex joins this server's network; starting it after the server lets
      # it find the network on a fresh host (convex.nix creates it too).
      before = ["convex-${i.convex}.service"];
      reloadIfChanged = true;
      path = [config.virtualisation.docker.package pkgs.openssl pkgs.coreutils];
      preStart = ''
        mkdir -p ${dataDir name}
        docker network inspect ${network name} >/dev/null 2>&1 || docker network create --internal ${network name} >/dev/null
        umask 077
        if [ ! -s ${keyFile name} ]; then
          openssl genpkey -algorithm ed25519 -out ${keyFile name}.tmp
          mv ${keyFile name}.tmp ${keyFile name}
        fi
        if [ ! -s ${adminKeyFile name} ]; then
          openssl rand -hex 32 > ${adminKeyFile name}.tmp
          mv ${adminKeyFile name}.tmp ${adminKeyFile name}
        fi
        # Compose hands the admin key to the server from an env file; the key
        # file stays the one source.
        printf 'LIBSQL_ADMIN_AUTH_KEY=%s\n' "$(cat ${adminKeyFile name})" > ${adminEnvFile name}.tmp
        mv ${adminEnvFile name}.tmp ${adminEnvFile name}
        # The public half is not secret; the server reads it as its own user.
        openssl pkey -in ${keyFile name} -pubout -out ${pubFile name}.tmp
        chmod 0644 ${pubFile name}.tmp
        mv ${pubFile name}.tmp ${pubFile name}
      '';
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = "5min";
        ExecStart = "${compose name i} up -d --wait --remove-orphans";
        ExecReload = "${compose name i} up -d --wait --remove-orphans";
        ExecStop = "${compose name i} down";
      };
    };

    "data-db-${name}-backup" = {
      description = "Dump every data database of ${name} into Garage and the Storage Box";
      after = ["data-db-${name}.service" "garage.service"] ++ lib.optional config.services.productBackup.enable "sops-install-secrets.service";
      requires = ["garage.service"] ++ lib.optional config.services.productBackup.enable "sops-install-secrets.service";
      requisite = ["data-db-${name}.service"];
      unitConfig = {
        OnFailure = ["data-db-failed@%n.service"];
        OnSuccess = ["data-db-recovered@%n.service"];
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStartPre = provisionBackup name;
        ExecStart = "${backup name i}/bin/data-db-${name}-backup";
        # Room to wait for the off-host lock while a Convex backup holds it.
        TimeoutStartSec = "2h";
        Nice = 19;
        IOSchedulingClass = "idle";
      };
    };

    "data-db-${name}-health" = {
      description = "Check data database server ${name} answers and accepts its admin key";
      after = ["data-db-${name}.service"];
      unitConfig = {
        OnFailure = ["data-db-failed@%n.service"];
        OnSuccess = ["data-db-recovered@%n.service"];
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${health name i}/bin/data-db-${name}-health";
        TimeoutStartSec = "1min";
      };
    };
  };
in {
  systemd.slices.datadb = {
    description = "June data databases (sqld) only";
    sliceConfig = {
      # The sum of the instances' container limits (instances.nix) and a
      # little more; hard, without swap.
      MemoryMax = "704M";
      MemoryHigh = "704M";
      MemorySwapMax = "0";
      CPUQuota = "100%";
      CPUWeight = 50;
      IOWeight = 50;
    };
  };

  systemd.tmpfiles.rules = ["d ${stateDir}/data-db 0700 root root -"];

  environment.systemPackages = [token convexEnv];

  systemd.services =
    lib.concatMapAttrs instanceServices instances
    // {
      "data-db-failed@" = failureAlert;
      "data-db-recovered@" = recoveredAlert;
    };

  systemd.timers =
    lib.concatMapAttrs (name: _: {
      "data-db-${name}-backup" = {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = "*-*-* 03:45";
          RandomizedDelaySec = "15min";
          Persistent = true;
        };
      };
      "data-db-${name}-health" = {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnBootSec = "5min";
          OnUnitActiveSec = "5min";
        };
      };
    })
    instances;
}
