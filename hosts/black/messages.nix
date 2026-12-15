# Personal messages for June: the user's own Signal and WhatsApp accounts,
# linked as a device named "June" through the mautrix bridges, into a private
# Synapse that is the only copy of the messages (June repository,
# .plans/2026-12-02-personal-messaging-accounts.md, step 3, D1-D3).
# Operations: runbooks/black-messages.md. Containers: messages/compose.yaml.
#
# - Synapse: no federation, no key servers, no registration, no room
#   directory. Postgres, not SQLite: black's other stores are SQLite, but
#   Synapse supports SQLite for testing only, and a year of WhatsApp history
#   with large groups is the write-heavy, full-text-searched load it warns
#   about.
# - The bridges: OCI images pinned by digest, not the NixOS modules, whose
#   26.05 packages trail upstream by five months (messages/compose.yaml).
#   Their own state is SQLite in their data directories.
# - One application service "june" (users @june_.*) whose as_token June uses
#   to act as its users and which the bridges use for double puppeting. It
#   has no URL: June receives no transactions.
#
# State: /var/lib/messages, on black's btrfs RAID1, outside
# /var/lib/client-data, so the product backups (storage-box.nix) never see
# it. No backup job: the homeserver is the only copy and stays on black (D3).
# Secrets are generated once on black into /var/lib/messages/secrets (root,
# 0600), never in the repository; `messages-admin convex-env` hands June's
# share to its Convex deployment.
{
  config,
  pkgs,
  lib,
  ...
}: let
  # The Matrix server name (MESSAGES_SERVER_NAME). Not federated and not
  # public, so it only labels user and room IDs; no DNS name resolves it.
  serverName = "messages.junepartner.com";
  # The server name in the WhatsApp bridge's direct-media mxc:// URIs. It is
  # never resolved either: June downloads these URIs through the gateway,
  # which sends this server name's download path to the bridge.
  whatsappMediaServer = "whatsapp.${serverName}";
  # The only way in (messages/compose.yaml): nginx on the network
  # messages-june-prod, which June's production Convex backend joins
  # (convex.nix). June's MESSAGES_HOMESERVER_URL.
  juneNetwork = "messages-june-prod";
  gatewayUrl = "http://messages-gateway:8008";
  stateDir = "/var/lib/messages";
  secrets = "${stateDir}/secrets";
  # Configuration rendered with its secrets, read by the containers.
  runDir = "${stateDir}/run";
  dataDir = "${stateDir}/data";
  # Loopback ports for the operator CLI.
  ports = {
    synapse = 13290;
    signal = 13291;
    whatsapp = 13292;
  };
  # The images' users.
  uid = {
    postgres = 70;
    synapse = 991;
    bridge = 1337;
  };
  escapedServer = lib.replaceStrings ["."] ["\\."] serverName;
  json = name: value: pkgs.writeText name (builtins.toJSON value);

  synapseConfig = json "homeserver.yaml" {
    server_name = serverName;
    public_baseurl = "${gatewayUrl}/";
    pid_file = "/data/homeserver.pid";
    # Client API only; no federation listener, so no /_matrix/federation and
    # no /_matrix/key.
    listeners = [
      {
        port = 8008;
        bind_addresses = ["0.0.0.0"];
        type = "http";
        tls = false;
        x_forwarded = true;
        resources = [
          {
            names = ["client"];
            compress = false;
          }
        ];
      }
    ];
    media_store_path = "/data/media_store";
    max_upload_size = "100M";
    signing_key_path = "/secrets/signing.key";
    log_config = "/config/log.yaml";
    report_stats = false;
    enable_metrics = false;
    # Federation off: talk to no other server, trust no key server.
    federation_domain_whitelist = [];
    trusted_key_servers = [];
    suppress_key_server_warning = true;
    allow_public_rooms_over_federation = false;
    allow_public_rooms_without_auth = false;
    # No public room directory.
    room_list_publication_rules = [{action = "deny";}];
    enable_room_list_search = false;
    # Registration off: June registers its users through its appservice.
    enable_registration = false;
    # Nobody logs in with a password; the operator's admin token comes from
    # shared-secret registration on loopback (messages-admin).
    password_config.enabled = false;
    url_preview_enabled = false;
    presence.enabled = false;
    require_auth_for_profile_requests = true;
    limit_profile_requests_to_users_who_share_rooms = true;
    app_service_config_files = [
      "/secrets/june-registration.yaml"
      "/secrets/signal-registration.yaml"
      "/secrets/whatsapp-registration.yaml"
    ];
  };
  # Console only, info and above; request lines (user and room IDs) stay out.
  synapseLogConfig = json "synapse-log.yaml" {
    version = 1;
    formatters.precise.format = "%(asctime)s - %(name)s - %(lineno)d - %(levelname)s - %(request)s - %(message)s";
    filters.context = {
      "()" = "synapse.logging.context.LoggingContextFilter";
      request = "";
    };
    handlers.console = {
      class = "logging.StreamHandler";
      formatter = "precise";
      filters = ["context"];
    };
    loggers = {
      "synapse.storage.SQL".level = "WARNING";
      "synapse.access.http.8008".level = "WARNING";
    };
    root = {
      level = "INFO";
      handlers = ["console"];
    };
    disable_existing_loggers = false;
  };

  # The application service June acts through. Tokens are filled in on black.
  juneRegistration = json "june-registration.json" {
    id = "june";
    # June receives no transactions (Synapse accepts a null url).
    url = null;
    sender_localpart = "june";
    rate_limited = false;
    namespaces = {
      users = [
        {
          regex = "@june_.*:${escapedServer}";
          exclusive = true;
        }
      ];
      aliases = [];
      rooms = [];
    };
  };

  bridges = {
    signal = {
      port = 29328;
      network = {
        # The linked device's name on the user's phone (default "mautrix-signal").
        device_name = "June";
      };
    };
    whatsapp = {
      port = 29318;
      network = {
        # The linked device's name on the user's phone (default "Mautrix-WhatsApp bridge").
        os_name = "June";
        # Typing from Matrix never marks the account online (default, pinned).
        send_presence_on_typing = false;
        # Delivery receipts only as WhatsApp sends them for any linked device (default, pinned).
        force_active_delivery_receipts = false;
        history_sync = {
          # About a year of history at link time instead of about three months.
          request_full_sync = true;
          # Never ask the phone for every expired media file ahead of time; June
          # asks for one when the user opens it (direct media, below).
          media_requests.auto_request_media = false;
        };
        # A direct-media download of a file WhatsApp no longer holds asks the
        # phone to re-upload it and waits up to 30 s (default, pinned). June
        # passes com.beeper.interactive_download_request=true on every download.
        direct_media_auto_request = true;
      };
      # WhatsApp media is not copied into Synapse: each media message carries
      # an mxc:// URI under whatsappMediaServer, signed with the bridge's key,
      # and the bridge fetches the file from WhatsApp when it is downloaded
      # (June repository, .plans/2026-12-03-messages-files.md, F4).
      directMedia = {
        enabled = true;
        server_name = whatsappMediaServer;
        # Proxy the file; never redirect June to WhatsApp's CDN.
        allow_proxy = true;
        # server_key: messages-prepare fills in secrets/whatsapp-media-signing.key.
      };
    };
  };
  bridgeRegistration = name: b:
    json "${name}-registration.json" {
      id = name;
      url = "http://messages-${name}:${toString b.port}";
      sender_localpart = "${name}-appservice";
      rate_limited = false;
      namespaces = {
        users = [
          {
            regex = "^@${name}bot:${escapedServer}$";
            exclusive = true;
          }
          {
            regex = "^@${name}_.*:${escapedServer}$";
            exclusive = true;
          }
        ];
        aliases = [];
        rooms = [];
      };
      # No receipts or typing reach the bridges, so they can never forward one.
      "de.sorunome.msc2409.push_ephemeral" = false;
      receive_ephemeral = false;
    };
  # Everything not set here takes the bridge's built-in default (-n merges
  # the file over its example config in memory).
  bridgeConfig = name: b:
    json "${name}-config.json" ({
        inherit (b) network;
        homeserver = {
          address = "http://messages-synapse:8008";
          domain = serverName;
          software = "standard";
        };
        appservice = {
          address = "http://messages-${name}:${toString b.port}";
          public_address = null;
          hostname = "0.0.0.0";
          inherit (b) port;
          id = name;
          bot.username = "${name}bot";
          # Matches the registration: no receipts or typing from Matrix.
          ephemeral_events = false;
          username_template = "${name}_{{.}}";
        };
        database = {
          type = "sqlite3-fk-wal";
          uri = "file:/data/mautrix-${name}.db?_txlock=immediate";
        };
        bridge = {
          # The homeserver's own users may use the bridge, as users; nobody else, nobody as admin.
          permissions.${serverName} = "user";
        };
        matrix = {
          # No delivery receipts posted into Matrix rooms for bridged sends.
          delivery_receipts = false;
          # Not federated.
          federate_rooms = false;
        };
        provisioning = {
          # Only the shared secret (June) authenticates, never a Matrix token.
          allow_matrix_auth = false;
          debug_endpoints = false;
        };
        backfill = {
          # History at link time, and catch-up after a restart.
          enabled = true;
          # Up to 1000 messages per chat at link time.
          max_initial_messages = 1000;
        };
        encryption = {
          # Off, so Synapse can search the rooms server-side; nothing is federated.
          allow = false;
          default = false;
          require = false;
        };
        double_puppet = {
          servers = {};
          allow_discovery = false;
          # secrets.<server name> = "as_token:<june token>", filled in on black.
          secrets = {};
        };
        logging = {
          # Info and above to stdout (the journal); no file writer, no message bodies.
          min_level = "info";
          writers = [
            {
              type = "stdout";
              format = "json";
            }
          ];
        };
      }
      // lib.optionalAttrs (b ? directMedia) {direct_media = b.directMedia;});

  docker = "${config.virtualisation.docker.package}/bin/docker";
  # The gateway's routes; everything else answers 404. Docker's resolver
  # looks each upstream up per request, so a recreated container is found
  # again without restarting nginx.
  gatewayConfig = pkgs.writeText "nginx.conf" ''
    worker_processes 1;
    pid /tmp/nginx.pid;
    error_log stderr warn;
    events { worker_connections 256; }
    http {
      access_log off;
      client_body_temp_path /tmp/body;
      proxy_temp_path /tmp/proxy;
      fastcgi_temp_path /tmp/fastcgi;
      uwsgi_temp_path /tmp/uwsgi;
      scgi_temp_path /tmp/scgi;
      resolver 127.0.0.11 valid=10s ipv6=off;
      # Files June sends are at most 20 MiB (June repository,
      # .plans/2026-12-03-messages-files.md, F2).
      client_max_body_size 25m;
      # A QR login waits on the bridge; a direct-media download waits up to
      # 30 s for the phone.
      proxy_read_timeout 300s;
      proxy_send_timeout 300s;
      proxy_http_version 1.1;
      server {
        listen 8008;
        set $synapse http://messages-synapse:8008;
        set $signal http://messages-signal:${toString bridges.signal.port};
        set $whatsapp http://messages-whatsapp:${toString bridges.whatsapp.port};
        location = /health { return 200; }
        location = /_matrix/media/v3/upload {
          limit_except POST { deny all; }
          proxy_pass $synapse;
        }
        # Direct media: downloads of the WhatsApp bridge's own mxc:// URIs.
        # No token; the bridge signs each media ID, so only a URI it handed
        # out resolves.
        location ^~ /_matrix/client/v1/media/download/${whatsappMediaServer}/ {
          limit_except GET { deny all; }
          proxy_pass $whatsapp;
        }
        location ^~ /_matrix/client/ { proxy_pass $synapse; }
        location ^~ /bridges/signal/_matrix/provision/ {
          rewrite ^/bridges/signal(/.*)$ $1 break;
          proxy_pass $signal;
        }
        location ^~ /bridges/whatsapp/_matrix/provision/ {
          rewrite ^/bridges/whatsapp(/.*)$ $1 break;
          proxy_pass $whatsapp;
        }
        location / { return 404; }
      }
    }
  '';
  envFile = pkgs.writeText "messages.env" ''
    MESSAGES_GATEWAY_CONFIG=${gatewayConfig}
    MESSAGES_DATA_DIR=${dataDir}
    MESSAGES_RUN_DIR=${runDir}
    MESSAGES_SYNAPSE_CONFIG=${synapseConfig}
    MESSAGES_SYNAPSE_LOG_CONFIG=${synapseLogConfig}
    MESSAGES_SYNAPSE_TEMPLATES=${builtins.baseNameOf juneRegistration},${builtins.baseNameOf (bridgeRegistration "signal" bridges.signal)},${builtins.baseNameOf (bridgeRegistration "whatsapp" bridges.whatsapp)}
    MESSAGES_SIGNAL_TEMPLATE=${builtins.baseNameOf (bridgeConfig "signal" bridges.signal)}
    MESSAGES_WHATSAPP_TEMPLATE=${builtins.baseNameOf (bridgeConfig "whatsapp" bridges.whatsapp)}
    MESSAGES_SYNAPSE_PORT=${toString ports.synapse}
    MESSAGES_SIGNAL_PORT=${toString ports.signal}
    MESSAGES_WHATSAPP_PORT=${toString ports.whatsapp}
  '';
  # convex.nix creates it too, whichever stack starts first; a create that
  # loses that race still finds the network.
  ensureJuneNetwork = "${pkgs.bash}/bin/sh -c '${docker} network inspect ${juneNetwork} >/dev/null 2>&1 || ${docker} network create --internal ${juneNetwork} >/dev/null 2>&1 || ${docker} network inspect ${juneNetwork} >/dev/null'";
  compose = "${docker} compose --project-directory ${stateDir} -f ${./messages/compose.yaml} --env-file ${envFile}";

  # Secrets once, then every configuration file that carries one, owned by
  # the container user that reads it. Runs before every start and reload.
  prepare = pkgs.writeShellApplication {
    name = "messages-prepare";
    runtimeInputs = [pkgs.openssl pkgs.jq pkgs.coreutils];
    text = ''
      umask 077
      secret() {
        [ -s "${secrets}/$1" ] && return
        openssl rand -hex 32 | tr -d '\n' > "${secrets}/$1.tmp"
        mv "${secrets}/$1.tmp" "${secrets}/$1"
      }
      for name in postgres-password synapse-macaroon synapse-form synapse-registration \
        june-as-token june-hs-token signal-as-token signal-hs-token signal-provisioning \
        whatsapp-as-token whatsapp-hs-token whatsapp-provisioning; do
        secret "$name"
      done
      # Signing keys: "ed25519 <version> <unpadded base64 seed>". Synapse's,
      # and the WhatsApp bridge's direct-media key, which signs every media
      # URI it hands out: a new key would orphan all of them, so the bridge
      # never generates its own (it cannot write its config back).
      signing_key() {
        [ -s "${secrets}/$1" ] && return
        printf 'ed25519 a_%s %s\n' "$(openssl rand -hex 3)" "$(openssl rand 32 | base64 -w0 | tr -d =)" > "${secrets}/$1.tmp"
        mv "${secrets}/$1.tmp" "${secrets}/$1"
      }
      signing_key synapse-signing.key
      signing_key whatsapp-media-signing.key

      # Data directories, owned by the container user that writes them; here
      # rather than tmpfiles, so a wiped data directory comes back on start.
      install -d -m 0711 ${dataDir}
      install -d -m 0700 -o ${toString uid.postgres} -g ${toString uid.postgres} ${dataDir}/postgres
      install -d -m 0700 -o ${toString uid.synapse} -g ${toString uid.synapse} ${dataDir}/synapse
      install -d -m 0700 -o ${toString uid.bridge} -g ${toString uid.bridge} ${dataDir}/signal ${dataDir}/whatsapp

      # put <owner uid> <target> < content: replace through a rename.
      put() {
        cat > "$2.tmp"
        chown "$1:$1" "$2.tmp"
        chmod 0400 "$2.tmp"
        mv -f "$2.tmp" "$2"
      }
      s() { jq -Rs 'rtrimstr("\n")' "${secrets}/$1"; }
      tokens() { jq --argjson as "$(s "$1-as-token")" --argjson hs "$(s "$1-hs-token")" '.as_token = $as | .hs_token = $hs' "$2"; }

      install -d -m 0700 -o ${toString uid.postgres} -g ${toString uid.postgres} ${runDir}/postgres
      put ${toString uid.postgres} ${runDir}/postgres/password < ${secrets}/postgres-password

      install -d -m 0700 -o ${toString uid.synapse} -g ${toString uid.synapse} ${runDir}/synapse
      jq -n --argjson pg "$(s postgres-password)" --argjson mac "$(s synapse-macaroon)" \
        --argjson form "$(s synapse-form)" --argjson reg "$(s synapse-registration)" '{
          database: {name: "psycopg2", args: {user: "synapse", password: $pg, database: "synapse",
            host: "messages-postgres", cp_min: 2, cp_max: 5}},
          macaroon_secret_key: $mac, form_secret: $form, registration_shared_secret: $reg}' |
        put ${toString uid.synapse} ${runDir}/synapse/secrets.yaml
      put ${toString uid.synapse} ${runDir}/synapse/signing.key < ${secrets}/synapse-signing.key
      tokens june ${juneRegistration} | put ${toString uid.synapse} ${runDir}/synapse/june-registration.yaml
      ${lib.concatStrings (lib.mapAttrsToList (name: b: ''
          tokens ${name} ${bridgeRegistration name b} | put ${toString uid.synapse} ${runDir}/synapse/${name}-registration.yaml
          install -d -m 0700 -o ${toString uid.bridge} -g ${toString uid.bridge} ${runDir}/${name}
          jq --argjson as "$(s ${name}-as-token)" --argjson hs "$(s ${name}-hs-token)" \
            --argjson prov "$(s ${name}-provisioning)" --argjson june "$(s june-as-token)" \
            ${lib.optionalString (b ? directMedia) ''--argjson media "$(s ${name}-media-signing.key)" ''}'
              .appservice.as_token = $as | .appservice.hs_token = $hs
              | .provisioning.shared_secret = $prov
              | .double_puppet.secrets[${builtins.toJSON serverName}] = "as_token:" + $june
              ${lib.optionalString (b ? directMedia) "| .direct_media.server_key = $media"}' \
            ${bridgeConfig name b} | put ${toString uid.bridge} ${runDir}/${name}/config.yaml
        '')
        bridges)}
    '';
  };

  # The operator CLI: hands June its configuration, shows and removes bridge
  # logins, erases a user's data. runbooks/black-messages.md.
  admin = pkgs.writeShellApplication {
    name = "messages-admin";
    runtimeInputs = with pkgs; [curl jq openssl coreutils];
    text = ''
      synapse=http://127.0.0.1:${toString ports.synapse}
      declare -A bridge_port=(${lib.concatStrings (lib.mapAttrsToList (name: _: "[${name}]=${toString ports.${name}} ") bridges)})
      usage() {
        cat >&2 <<'EOF'
      usage: messages-admin convex-env
             messages-admin logins <user id>
             messages-admin unlink <user id> [signal|whatsapp]
             messages-admin erase <user id> --yes
      EOF
        exit 2
      }
      provision() { # <bridge> <method> <path> <user id>
        curl -fsS -X "$2" -H "Authorization: Bearer $(cat "${secrets}/$1-provisioning")" \
          --get --data-urlencode "user_id=$4" "http://127.0.0.1:''${bridge_port[$1]}/_matrix/provision$3"
      }
      user_arg() {
        [[ "''${1:-}" =~ ^@[^:]+:${escapedServer}$ ]] || { echo "expected a user ID like @june_example:${serverName}" >&2; exit 2; }
      }
      # An admin access token for the operator user, registered once through
      # the shared secret on loopback (password login is off).
      admin_token() {
        local file=${secrets}/synapse-admin-token
        if [ ! -s "$file" ]; then
          local nonce password mac
          nonce=$(curl -fsS "$synapse/_synapse/admin/v1/register" | jq -r .nonce)
          password=$(openssl rand -hex 32)
          mac=$(printf '%s\0%s\0%s\0admin' "$nonce" operator "$password" | openssl dgst -sha1 -hmac "$(cat ${secrets}/synapse-registration)" | awk '{print $NF}')
          (umask 077
            jq -n --arg nonce "$nonce" --arg password "$password" --arg mac "$mac" \
              '{nonce: $nonce, username: "operator", password: $password, admin: true, mac: $mac}' |
              curl -fsS -X POST -H 'content-type: application/json' --data-binary @- "$synapse/_synapse/admin/v1/register" |
              jq -r .access_token | tr -d '\n' > "$file.tmp"
            mv "$file.tmp" "$file")
        fi
        cat "$file"
      }
      api() { # <method> <path> [body]
        curl -fsS -X "$1" -H "Authorization: Bearer $(admin_token)" -H 'content-type: application/json' \
          ''${3:+--data-binary "$3"} "$synapse$2"
      }
      uri() { jq -rn --arg v "$1" '$v|@uri'; }

      case "''${1:-}" in
        convex-env)
          # Sets June's five MESSAGES_* variables in june-prod through its
          # admin API on loopback; prints only their names.
          port=${toString (import ./convex/deployments.nix).deployments.june-prod.cloudPort}
          jq -n --arg server ${serverName} --arg url ${gatewayUrl} \
            --rawfile token ${secrets}/june-as-token \
            --rawfile signal ${secrets}/signal-provisioning \
            --rawfile whatsapp ${secrets}/whatsapp-provisioning '{changes: [
              {name: "MESSAGES_SERVER_NAME", value: $server},
              {name: "MESSAGES_HOMESERVER_URL", value: $url},
              {name: "MESSAGES_APPSERVICE_TOKEN", value: $token},
              {name: "MESSAGES_SIGNAL_PROVISIONING_SECRET", value: $signal},
              {name: "MESSAGES_WHATSAPP_PROVISIONING_SECRET", value: $whatsapp}]}' |
            curl -fsS -X POST -H "Authorization: Convex $(cat /var/lib/client-data/secrets/convex-june-prod-admin-key)" \
              -H 'content-type: application/json' --data-binary @- \
              "http://127.0.0.1:$port/api/update_environment_variables" >/dev/null
          echo "convex-june-prod: set MESSAGES_SERVER_NAME, MESSAGES_HOMESERVER_URL, MESSAGES_APPSERVICE_TOKEN, MESSAGES_SIGNAL_PROVISIONING_SECRET, MESSAGES_WHATSAPP_PROVISIONING_SECRET"
          ;;
        logins)
          user_arg "''${2:-}"
          for b in "''${!bridge_port[@]}"; do
            echo "$b:"
            provision "$b" GET /v3/whoami "$2" | jq -r '.logins // [] | if length == 0 then "  no login" else .[] | "  \(.id)  \(.state.state_event // "unknown")  \(.name // "")" end'
          done
          ;;
        unlink)
          user_arg "''${2:-}"
          for b in ''${3:-''${!bridge_port[@]}}; do
            [ -n "''${bridge_port[$b]:-}" ] || usage
            provision "$b" GET /v3/whoami "$2" | jq -r '.logins // [] | .[].id' | while read -r login; do
              provision "$b" POST "/v3/logout/$(uri "$login")" "$2" >/dev/null
              echo "$b: logged out $login"
            done
          done
          ;;
        erase)
          user_arg "''${2:-}"
          [ "''${3:-}" = --yes ] || { echo "erase deletes every room $2 was in, with its media, and deactivates $2; add --yes" >&2; exit 2; }
          "$0" unlink "$2"
          # Every room the user has a membership event in, joined or not.
          from=0
          rooms=()
          while :; do
            page=$(api GET "/_synapse/admin/v1/rooms?limit=500&from=$from")
            mapfile -t -O "''${#rooms[@]}" rooms < <(jq -r '.rooms[].room_id' <<<"$page")
            from=$(jq -r '.next_batch // empty' <<<"$page")
            [ -n "$from" ] || break
          done
          for room in "''${rooms[@]}"; do
            api GET "/_synapse/admin/v1/rooms/$(uri "$room")/state" |
              jq -e --arg u "$2" 'any(.state[]; .type == "m.room.member" and .state_key == $u)' >/dev/null || continue
            # Media the bridges uploaded into the room, then the room itself.
            api GET "/_synapse/admin/v1/room/$(uri "$room")/media" | jq -r '.local[]' | while read -r mxc; do
              api DELETE "/_synapse/admin/v1/media/${serverName}/''${mxc##*/}" >/dev/null
            done
            id=$(api DELETE "/_synapse/admin/v2/rooms/$(uri "$room")" '{"purge": true, "block": false}' | jq -r .delete_id)
            while :; do
              status=$(api GET "/_synapse/admin/v2/rooms/delete_status/$id" | jq -r .status)
              case "$status" in complete) break ;; failed) echo "purge of $room failed" >&2; exit 1 ;; esac
              sleep 1
            done
            echo "purged $room"
          done
          api DELETE "/_synapse/admin/v1/users/$(uri "$2")/media" >/dev/null
          api POST "/_synapse/admin/v1/deactivate/$(uri "$2")" '{"erase": true}' >/dev/null
          echo "deactivated and erased $2"
          ;;
        *) usage ;;
      esac
    '';
  };

  # Hourly: each June user's bytes of files on the homeserver, as an absolute
  # reading into June's usage ledger (June repository,
  # .plans/2026-12-03-messages-storage-metering.md). A file counts once per
  # user: referenced by an event in a room the user is joined to, or uploaded
  # by the user. WhatsApp direct media is never stored, so it never counts.
  usage = pkgs.writeShellApplication {
    name = "messages-usage";
    runtimeInputs = with pkgs; [curl jq coreutils];
    text = ''
      port=${toString (import ./convex/deployments.nix).deployments.june-prod.cloudPort}
      observed=$(($(date +%s) * 1000))
      users=$(${docker} exec -i messages-postgres-1 psql -U synapse -d synapse -At -v ON_ERROR_STOP=1 <<'SQL'
      with june as (
        select c.room_id, c.state_key as user_id
        from current_state_events c join room_memberships m using (event_id)
        where c.type = 'm.room.member' and m.membership = 'join' and c.state_key like '@june\_%'
      ), files as (
        select june.user_id, l.media_id, l.media_length
        from june
        join events e on e.room_id = june.room_id and e.contains_url
        join event_json j using (event_id)
        join local_media_repository l
          on l.media_id = split_part((j.json::jsonb)->'content'->>'url', '/', 4)
        where (j.json::jsonb)->'content'->>'url' like 'mxc://${serverName}/%'
        union
        select user_id, media_id, media_length from local_media_repository
        where user_id like '@june\_%'
      )
      select coalesce(json_agg(json_build_object('matrixUserId', user_id, 'bytes', bytes)), '[]')
      from (select user_id, sum(media_length)::bigint as bytes from files group by user_id) per_user;
      SQL
      )
      jq -n --argjson users "$users" --argjson at "$observed" \
        '{path: "messagesUsage:report", format: "json", args: {users: $users, observedAt: $at}}' |
        curl -fsS -X POST -H "Authorization: Convex $(cat /var/lib/client-data/secrets/convex-june-prod-admin-key)" \
          -H 'content-type: application/json' --data-binary @- \
          "http://127.0.0.1:$port/api/mutation" | jq -e '.status == "success"' >/dev/null
      echo "reported $(jq length <<<"$users") users"
    '';
  };
in {
  systemd.slices.messages = {
    description = "Personal messages: Synapse, Postgres and the bridges";
    sliceConfig = {
      # Measured idle on 2026-12-02: Synapse 170-290 MiB, the Signal bridge
      # about 90 MiB, the WhatsApp bridge about 60 MiB while syncing. The
      # ceiling leaves room for Postgres and a full sync; hard, without swap.
      MemoryHigh = "1280M";
      MemoryMax = "1536M";
      MemorySwapMax = "0";
      CPUQuota = "150%";
      CPUWeight = 20;
      IOWeight = 20;
    };
  };

  systemd.tmpfiles.rules = [
    "d ${stateDir} 0711 root root -"
    "d ${secrets} 0700 root root -"
    "d ${runDir} 0711 root root -"
  ];

  environment.systemPackages = [admin usage];

  systemd.services.messages-usage = {
    description = "Report each June user's homeserver file bytes to June's usage ledger";
    after = ["messages.service"];
    requires = ["messages.service"];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${usage}/bin/messages-usage";
    };
  };
  systemd.timers.messages-usage = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnCalendar = "hourly";
      RandomizedDelaySec = "5min";
      Persistent = true;
    };
  };

  systemd.services.messages = {
    description = "Personal messages: Synapse and the Signal and WhatsApp bridges";
    wantedBy = ["multi-user.target"];
    after = ["docker.service" "messages.slice"];
    requires = ["docker.service" "messages.slice"];
    reloadIfChanged = true;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = "10min";
      ExecStartPre = ["${prepare}/bin/messages-prepare" ensureJuneNetwork];
      ExecStart = "${compose} up -d --wait --remove-orphans";
      ExecReload = ["${prepare}/bin/messages-prepare" ensureJuneNetwork "${compose} up -d --wait --remove-orphans"];
      ExecStop = "${compose} down";
    };
  };
}
