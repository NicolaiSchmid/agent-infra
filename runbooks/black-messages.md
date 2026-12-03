# Personal messages on black (Synapse, mautrix-signal, mautrix-whatsapp)

June reads and sends a user's own Signal and WhatsApp messages through the
mautrix bridges, linked to the user's phone as a device named "June". The
bridges write every message into a private Synapse homeserver on black,
which is the only copy: nothing is mirrored into Convex and nothing is
backed up off black. Plan and decisions: `.plans/2026-12-02-personal-messaging-accounts.md`
in NicolaiSchmid/june (step 3, D1-D3).

Declared in `hosts/black/messages.nix` (configuration, secrets, operator CLI)
and `hosts/black/messages/compose.yaml` (containers, routes, limits).

## What runs

`messages.service` starts compose project `messages` in `messages.slice`
(1536M hard, no swap):

| Container | Image | Inside Docker | Loopback |
|---|---|---|---|
| `messages-postgres-1` | postgres 18.7 | `messages-postgres:5432` | none |
| `messages-synapse-1` | Synapse 1.166.0 | `messages-synapse:8008` | `127.0.0.1:13290` |
| `messages-signal-1` | mautrix-signal v0.2611.0 | `messages-signal:29328` | `127.0.0.1:13291` |
| `messages-whatsapp-1` | mautrix-whatsapp v0.2611.0 | `messages-whatsapp:29318` | `127.0.0.1:13292` |
| `messages-gateway-1` | nginx 1.30.8 | `messages-gateway:8008` on `messages-june-prod` | none |

Not public since 2026-12-03: no Traefik route, no DNS name. June's
production Convex backend is the only client. It joins the internal Docker
network `messages-june-prod` (`hosts/black/convex.nix`) and reaches the
gateway as `http://messages-gateway:8008`, June's `MESSAGES_HOMESERVER_URL`.
The gateway passes only these paths:

| Path | Goes to |
|---|---|
| `/_matrix/client/` | Synapse's client API |
| `/_matrix/media/v3/upload` (POST) | Synapse's media upload, for files June sends into a chat |
| `/_matrix/client/v1/media/download/whatsapp.messages.junepartner.com/` (GET) | mautrix-whatsapp's direct media (below), ahead of the client API path |
| `/bridges/signal/_matrix/provision/` | mautrix-signal's provisioning API, prefix stripped |
| `/bridges/whatsapp/_matrix/provision/` | mautrix-whatsapp's provisioning API, prefix stripped |

Everything else answers 404: no `/_synapse/admin`, no federation or key
endpoints, no appservice ports. Synapse has federation, key servers,
registration, password login and the room directory off. The server name is
`messages.junepartner.com`; it only labels user and room IDs and resolves
nowhere. The bridges reach Signal and WhatsApp through the network `egress`,
where nothing listens; Postgres and Synapse have no route out.

Application services registered with Synapse:

- `june`: user namespace `@june_.*`, exclusive, no URL. June registers its
  users and acts as them with this as_token. The bridges use the same token
  for double puppeting, so messages the user sent from the phone appear as
  the user.
- `signal` and `whatsapp`: the bridges, each with its bot and ghost
  namespace. They receive no receipts or typing from Matrix, so they can
  never forward one to the user's contacts.

Logs go to the journal at info and above, never to a file:
`journalctl CONTAINER_NAME=messages-signal-1` (and so on). The bridges log
request lines and user IDs, never message bodies.

## Where data lives

All under `/var/lib/messages`, on black's btrfs RAID1:

| Path | Holds |
|---|---|
| `data/postgres/` | Synapse's database: every room, event and message |
| `data/synapse/media_store/` | Media the Signal bridge uploaded, files June sent, and WhatsApp media bridged before direct media (2026-12-03) |
| `data/signal/`, `data/whatsapp/` | Each bridge's SQLite: link keys, chat and message ID mapping, WhatsApp's history-sync buffer |
| `secrets/` | Every secret, generated on the first start (root, 0600) |
| `run/` | Configuration rendered with its secrets for the containers (0400, owned by the container user) |

There is no backup job, and `/var/lib/messages` is outside
`/var/lib/client-data`, which the Storage Box backups read. Black's disks
are not encrypted at rest (open since the 2026-12-02 audit).

## WhatsApp direct media

The WhatsApp bridge does not copy media into Synapse. Each WhatsApp media
message carries an `mxc://whatsapp.messages.junepartner.com/<id>` URI; the ID
is signed with `secrets/whatsapp-media-signing.key`, and a download fetches
the file from WhatsApp through the user's login. When WhatsApp no longer holds
the file, a download with `com.beeper.interactive_download_request=true` asks
the user's phone to re-upload it and waits up to 30 seconds; the phone must
be online. Without the parameter the bridge does the same
(`direct_media_auto_request`); with `=false` it answers
`COM.BEEPER.MEDIA_RELOAD_NEEDED`. The server name is never resolved: nothing
federates, and the gateway sends that download path to the bridge. The route takes no token: only a URI the bridge handed out resolves,
and June takes each URI from an event it read as the user. Plan: June
repository, `.plans/2026-12-03-messages-files.md`, F4.

Never replace the signing key: every URI already bridged is signed with it
and would stop resolving. Missing-media notices bridged before direct media
have no such URI; the phone is the only place to open those.

## Storage metering

`messages-usage.timer` runs `messages-usage` hourly. It sums each June
user's bytes of files on the homeserver (every file referenced in a room
the user is joined to, plus the files the user uploaded, each once) in
Postgres. It reports the absolute readings to `messagesUsage:report` in
`june-prod` through the admin API on loopback. June keeps them as the
`storage.byte_s` meter with operation `messages_media`. A user no longer
reported drops to zero. WhatsApp direct media is not stored, so it never
counts. Plan: June repository, `.plans/2026-12-03-messages-storage-metering.md`.

```sh
systemctl start messages-usage   # one reading now
journalctl -u messages-usage -n 5
```

## Secrets and June's Convex environment

`messages-prepare` (the unit's start and reload step) generates each secret
once into `/var/lib/messages/secrets/`:

| File | Use |
|---|---|
| `june-as-token`, `june-hs-token` | the `june` appservice |
| `signal-as-token`, `signal-hs-token`, `whatsapp-as-token`, `whatsapp-hs-token` | the bridges' appservices |
| `signal-provisioning`, `whatsapp-provisioning` | the bridges' provisioning APIs |
| `postgres-password`, `synapse-macaroon`, `synapse-form`, `synapse-registration`, `synapse-signing.key` | Synapse |
| `whatsapp-media-signing.key` | signs the WhatsApp bridge's direct-media URIs; never replace it |
| `synapse-admin-token` | written by `messages-admin` on first use; the `@operator` admin's token |

After the first start, hand June its five variables:

```sh
messages-admin convex-env
```

It sets `MESSAGES_SERVER_NAME`, `MESSAGES_HOMESERVER_URL`,
`MESSAGES_APPSERVICE_TOKEN`, `MESSAGES_SIGNAL_PROVISIONING_SECRET` and
`MESSAGES_WHATSAPP_PROVISIONING_SECRET` in `june-prod` through its admin API
on loopback and prints only the names. June's development deployment gets
none of them: this homeserver holds real messages.

The Convex environment is part of June production's off-host recovery
capture (`hosts/black/storage-box.nix`), so these five values reach the
Storage Box with it, encrypted. The messages do not.

To rotate a secret, delete its file, `systemctl restart messages`, and run
`messages-admin convex-env` again if June holds it.

## A user's bridge logins

User IDs are June's, `@june_<id>:messages.junepartner.com`.

```sh
messages-admin logins @june_<id>:messages.junepartner.com
```

prints each bridge's logins with their state (`CONNECTED`,
`BAD_CREDENTIALS`, ...). The same comes from the provisioning API, which is
what June calls:

```sh
curl -fsS -H "Authorization: Bearer $(cat /var/lib/messages/secrets/signal-provisioning)" \
  "http://127.0.0.1:13291/_matrix/provision/v3/whoami?user_id=@june_<id>:messages.junepartner.com"
```

## Unlink a user

```sh
messages-admin unlink @june_<id>:messages.junepartner.com            # both networks
messages-admin unlink @june_<id>:messages.junepartner.com whatsapp   # one network
```

This logs the bridge out: June disappears from the phone's linked devices,
and the bridge deletes that login's keys and WhatsApp history-sync buffer.
The rooms and messages stay in Synapse.

## Delete a user's data

```sh
messages-admin erase @june_<id>:messages.junepartner.com --yes
```

This unlinks both networks, then deletes every room the user has a
membership in (joined or left) with its media, purging the room from the
database. Then it deletes the user's own media and deactivates the user with
erasure. Deactivation does not stop the june appservice from acting as that
user: June derives the ID from the WorkOS user, so if the person links again,
June reuses the same ID and starts from empty rooms (checked 2026-12-03: an
erased `@june_` user could still join a room and send through the appservice).

What it leaves: the ghost users' profiles (contacts' names and avatars),
shared by everyone. While Nicolai is the only user (plan, D6), a full wipe
is cleaner:

```sh
systemctl stop messages
rm -rf /var/lib/messages/data
systemctl start messages
```

The secrets stay, so June's environment stays valid.

## Switch and restart

A switch that changes this stack reloads `messages.service`: Compose
recreates only the containers whose image or configuration changed. It does
not touch dockerd or any other stack. Adding a network to June's production
Convex backend (as the switch of 2026-12-03 did) recreates that container. Restarting the bridges is
safe; they catch up on messages that arrived in the meantime.

Before the first switch:

1. Memory: black's free memory was about 3 GiB on 2026-12-02, and the
   slice ceilings already exceed what `runbooks/june-production-capacity.md`
   asks to leave for black. The slice's measured idle is about 0.5 GiB.

After it:

```sh
systemctl status messages
docker compose -p messages ps
g() { docker exec messages-gateway-1 wget -q -O /dev/null "http://127.0.0.1:8008$1" && echo passed || echo refused; }
g /_matrix/client/versions                    # passed
g /_synapse/admin/v1/server_version           # refused (404)
messages-admin convex-env
```

## Updating the bridges

The images are pinned by digest in `hosts/black/messages/compose.yaml`.
WhatsApp drops outdated web clients, so take each monthly mautrix release
(`v0.YYMM.x`): new tag, new digest, by pull request, then switch. Read the
release notes for config changes first.
