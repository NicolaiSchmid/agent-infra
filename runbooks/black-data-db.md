# June data databases on black (sqld)

June's data databases are the databases its users and its agent create at
runtime: one SQLite database per database row in June, owned by a user, a
project or an organization. Each June deployment has one libSQL server
(sqld) on black; every database is an sqld namespace on it, which the
deployment's Convex creates and deletes through sqld's admin API. Decided by
Nicolai Schmid on 2026-12-15 (June repository,
`.plans/2026-12-15-databases-on-black.md`, which holds the June side: the
`databases` table, access rules, the sqld client and the agent tools).

Declared in `hosts/black/data-db.nix`, `hosts/black/data-db/` (template and
instances) and the network join in `hosts/black/convex.nix`. It is modelled
on the executor database (`runbooks/black-executor-db.md`), which holds one
database per server. State lives under `/var/lib/client-data`, so it moves
with the rest of the stack (`runbooks/black-client-data-demo.md`, "Move to a
dedicated server").

## What runs

| Instance | Used by | Data API inside Docker | Admin API inside Docker | Loopback (data / admin) | Memory |
|---|---|---|---|---|---|
| `june-prod` | `convex-june-prod` | `http://data-db-june-prod:8080` | `http://data-db-june-prod:9090` | `127.0.0.1:13270` / `13272` | 512m |
| `june-dev` | `convex-june-dev` | `http://data-db-june-dev:8080` | `http://data-db-june-dev:9090` | `127.0.0.1:13271` / `13273` | 128m |

Both instances run in `datadb.slice` (704M hard, no swap), outside
`client-data.slice` and `executordb.slice`. sqld keeps at most 100
namespaces loaded at once (its default) and loads the others on demand.

The server runs `sqld --enable-namespaces --disable-default-namespace` in
standalone mode (no gRPC replication listener): a request without a known
namespace fails instead of landing in a shared database.

Per instance:

- `data-db-<name>.service` starts the compose project. On first start it
  creates the internal network `data-db-<name>`, the Ed25519 key
  `secrets/data-db-<name>-jwt.key` and the admin key
  `secrets/data-db-<name>-admin.key`. Every start rewrites
  `secrets/data-db-<name>-admin.env` (the admin key as
  `LIBSQL_ADMIN_AUTH_KEY`, which Compose hands to the server) from the key
  file.
- `data-db-<name>-health.timer` runs every 5 minutes: `/health` on the data
  port, then `/health` on the admin port with the admin key. The admin port
  answers 401 without the key, so this proves both listeners and the key.
- `data-db-<name>-backup.timer` runs daily at 03:45 (plus up to 15
  minutes), after the executor database's 03:15. It dumps every namespace
  into `garage:data-db-<name>-backups/daily/<UTC time>/<ns>.sql.gz`, with a
  `SHA256SUMS` index per run (written even when there are no namespaces),
  kept 30 days, the newest run always kept. The same dumps then go off-host
  into the Storage Box Borg repository as one archive per run, series
  `data-db-<name>` (see [Off-host copy](#off-host-copy-storage-box)).
- A failed health or backup run starts `data-db-failed@<unit>`. That unit
  writes a fixed journal line and reports `data-db firing` with the unit
  name to June's prod deployment (`scripts/june-alert.py`, every instance,
  june-dev's included). Once June accepted "firing", the unit leaves a stamp
  in `/var/lib/data-db-alerts/<unit>.firing`; the next successful run starts
  `data-db-recovered@<unit>` (`OnSuccess=`), which reports `resolved` and
  removes the stamp. Without a stamp a success sends nothing.
- June must accept the check name `data-db` in `hostedRuns/alerts:report`
  (`apps/june/convex/hostedRuns/alerts.ts`, `protocol.ts`,
  `alertDelivery.ts`, beside `executor-db`). Until it does the report fails,
  `data-db-failed@` ends failed and only the journal line remains. Test by
  hand (sends one real alert, then resolves it on the next health run
  within 5 minutes):
  `systemctl start data-db-failed@data-db-june-prod-health.service`.

Network boundary:

- The server is on two networks. One is the internal `data-db-<name>`,
  shared only with its one Convex backend, which reaches both ports there.
  The other is its compose default network, which exists only to publish
  the two loopback ports.
- There is no Traefik label and no public port. Convex Cloud previews
  cannot reach it, as with the executor database.
- Every data request, `/dump` included, needs a JWT signed with the
  instance's key; only `/health` on the data port answers without one. Every
  admin request, `/health` and `/metrics` included, needs the admin key.

## sqld facts this stack relies on

Checked on 2026-12-15 against
`ghcr.io/tursodatabase/libsql-server:v0.24.33` (the pinned digest) with
`--enable-namespaces --disable-default-namespace` and an admin key:

- **Admin auth:** `Authorization: Basic <admin key>`, the raw key, not
  base64 (the scheme is case-insensitive). No header, the key bare,
  `Bearer <key>` or `Basic <base64 of key>` all answer 401.
- **Create / delete:** `POST /v1/namespaces/<ns>/create` with
  `content-type: application/json` and body `{}` answers 200 (without the
  content type 415). Creating an existing namespace answers
  400 `{"error":"Namespace `<ns>` already exists"}`. `DELETE
  /v1/namespaces/<ns>` answers 200; deleting a missing one answers
  404 `{"error":"Namespace `<ns>` doesn't exist"}`. sqld accepts names
  with capitals, dots and underscores and even `default`; June should
  restrict its own names (lowercase letters, digits, `-`).
- **Listing:** v0.24.33 has no endpoint that lists namespaces
  (`GET /v1/namespaces` answers 200 with an empty body; `/metrics` keeps a
  deleted namespace's series). sqld keeps one directory per namespace in
  `<SQLD_DB_PATH>/dbs/`, here
  `/var/lib/client-data/data-db/<name>/data/dbs/<ns>`; a delete removes the
  directory and nothing else lives there. `GET /v1/namespaces/<ns>/stats`
  (admin) answers 200 for an existing namespace and 404 otherwise. The
  backup lists the directory and confirms each name with `stats`.
- **Data API:** the `x-namespace: <ns>` header selects the database on
  `/v2/pipeline` and `/dump`. Without it sqld takes the namespace from the
  first label of the `Host` header (`127` for `127.0.0.1`), which with the
  default namespace disabled fails with 404. A token scoped to another
  namespace answers 404 "doesn't exist", not 403, so it does not reveal
  which namespaces exist.
- **Tokens:** a global token `{"a":"ro"}` or `{"a":"rw"}` opens every
  namespace (`ro` refuses writes with 403). A token
  `{"p":{"rw":{"ns":["<ns>"]}},"exp":…}` (or `ro`) opens only that
  namespace. `exp` is enforced with about 60 seconds of leeway (expired by
  30 s still accepted, by 90 s refused).
- **`/dump`** with `x-namespace` and a global `ro` token returns the
  namespace's SQL (`PRAGMA foreign_keys=OFF;` … `COMMIT;`), also for an
  empty namespace and after a restart.
- **June's signing:** `DATA_DB_SIGNING_KEY` is the private key as PKCS#8
  DER in standard base64 (64 characters, one line). Node's
  `createPrivateKey({key: Buffer.from(b64, 'base64'), format: 'der', type:
  'pkcs8'})` then `sign(null, Buffer.from('<header>.<payload>'), key)`,
  base64url-encoded, gives a token sqld accepts, header
  `{"alg":"EdDSA","typ":"JWT"}`.
- **Restore:** a dump replays into a freshly created namespace through
  `/v2/pipeline` with `{"type":"sequence","sql":<dump>}` and
  `x-namespace`.

## Point June at it (rollout)

After the switch that adds this stack, on black:

```bash
ssh root@black
systemctl status data-db-june-dev data-db-june-prod   # active (exited), container healthy
data-db-convex-env june-dev
data-db-convex-env june-prod
```

`data-db-convex-env <name>` writes four variables into that instance's
Convex deployment through the admin API on loopback and prints only their
names:

| Variable | Value |
|---|---|
| `DATA_DB_URL` | `http://data-db-<name>:8080` |
| `DATA_DB_ADMIN_URL` | `http://data-db-<name>:9090` |
| `DATA_DB_ADMIN_KEY` | the admin key (`secrets/data-db-<name>-admin.key`) |
| `DATA_DB_SIGNING_KEY` | the Ed25519 private key, PKCS#8 DER, standard base64, one line |

June's Convex signs its own short-lived token for one namespace per call
with the signing key; it never holds a global token. Changing a Convex env
var takes effect on the next function call; there is no deploy. Run it
again after a key rotation.

## Tokens for operators

```bash
ssh root@black
data-db-token june-prod ro 600   # read-only, every namespace, 10 minutes
```

A token from `data-db-token` opens every namespace of the instance; give it
an expiry. Tokens and keys never go into Git, PR text or chat. To query
from Atlas, tunnel the loopback ports:
`ssh -N -L 23270:127.0.0.1:13270 -L 23272:127.0.0.1:13272 root@black`.

```bash
ssh root@black
admin() { curl -fsS -H @<(printf 'Authorization: Basic %s\n' "$(cat /var/lib/client-data/secrets/data-db-june-prod-admin.key)")" "$@"; }
ls /var/lib/client-data/data-db/june-prod/data/dbs          # the namespaces
admin http://127.0.0.1:13272/v1/namespaces/<ns>/stats | jq '{rows_read_count, rows_written_count, storage_bytes_used}'
jq -n '{requests: [{type: "execute", stmt: {sql: "select name from sqlite_master"}}]}' |
  curl -fsS -H "Authorization: Bearer $(data-db-token june-prod ro 600)" -H 'x-namespace: <ns>' \
    -H 'content-type: application/json' --data-binary @- http://127.0.0.1:13270/v2/pipeline | jq -c '.results[0]'
```

## Rotate the keys

A token signed by the key stays valid until its `exp` or until the key
changes; Convex's tokens live 5 minutes. To revoke the signing key or the
admin key of an instance (either or both):

```bash
ssh root@black
cd /var/lib/client-data/secrets
mv data-db-june-prod-jwt.key{,.old}       # and/or: mv data-db-june-prod-admin.key{,.old}
systemctl restart data-db-june-prod        # new key(s), new public half and admin env file
data-db-convex-env june-prod               # Convex gets the new keys
rm data-db-june-prod-jwt.key.old data-db-june-prod-admin.key.old 2>/dev/null
```

Convex calls between the restart and the env update fail with 401. That is
a few seconds; do it outside working hours for `june-prod`.

## Off-host copy (Storage Box)

After the Garage upload, the backup unit hands the run's dump directory to
`product-backup-data-db <name> <directory>` (`hosts/black/storage-box.nix`).
It uses the same repository, writer key, age recipient and lock as the
Convex and executor database backups
([storage-box-product-recovery.md](storage-box-product-recovery.md)).
`scripts/storage-box/backup.py data-db`:

- checks every dump (whole gzip, ends in `COMMIT;`) and refuses a file that
  is not `<ns>.sql.gz`;
- seals `dumps/<ns>.sql.gz` for every namespace, `recovery.tar` (only
  `secrets/data-db-<name>-jwt.key` and `secrets/data-db-<name>-admin.key`,
  so the keys in Convex's backed-up environment keep working after a host
  restore) and `manifest.json` into `payload.tar.age`, encrypted to the
  operator's public recipient. Black cannot decrypt it;
- writes archive `data-db-<name>-<nanoseconds>`, then the receipt
  `/var/lib/product-backup/data-db-<name>.json`. The receipt names each
  namespace with the size and SHA256 of its dump. No table names, no
  content. A server without namespaces still archives the keys and writes a
  receipt.

A namespace whose dump fails is left out of both copies; the others are
still uploaded and archived, and the backup unit then fails and reports
`data-db firing`. A failed off-host step still lets the Garage retention
run, then fails the unit the same way. The hourly `product-backup-health`
check also expects both receipts and reports `product-backup` when one is
missing or older than 36 hours. Retention on the history host (30 days,
newest always kept) treats both series as current (`current` in
nunc-immo/compose-services `nixos/hosts/history/storage-box-retention`;
[Retention](storage-box-product-recovery.md#retention-30-days)).

```bash
ssh root@black
jq '{archive, dump_bytes, namespaces: (.namespaces | length), completed_at: (.completed_at | todate)}' \
  /var/lib/product-backup/data-db-june-prod.json
```

To restore from the Storage Box (black's disks lost): on the recovery
machine that holds the age identity, `borg extract` the archive, decrypt
`payload.tar.age` and unpack it into a private directory. Check each dump's
SHA256 against `manifest.json`, put `recovery.tar`'s keys back into
`secrets/`, start the empty server and replay every namespace as below.

## Restore a namespace

A dump is plain SQL (`PRAGMA`, `BEGIN`, `CREATE … IF NOT EXISTS`, `INSERT`,
`COMMIT`). Restore one namespace into a fresh namespace of the same name;
the keys are unchanged, so June keeps working:

```bash
ssh root@black
ns=<namespace>
admin() { curl -fsS -H @<(printf 'Authorization: Basic %s\n' "$(cat /var/lib/client-data/secrets/data-db-june-prod-admin.key)")" "$@"; }
nix shell nixpkgs#rclone                  # rclone is not on black's PATH
set -a; . /var/lib/client-data/secrets/data-db-june-prod-backup.env; set +a
export RCLONE_CONFIG_GARAGE_TYPE=s3 RCLONE_CONFIG_GARAGE_PROVIDER=Other \
  RCLONE_CONFIG_GARAGE_ENDPOINT=http://127.0.0.1:3900 RCLONE_CONFIG_GARAGE_REGION=garage \
  RCLONE_CONFIG_GARAGE_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID" RCLONE_CONFIG_GARAGE_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY"
umask 077; mkdir -p /root/data-db-restore && cd /root/data-db-restore
latest=$(rclone lsf --dirs-only garage:data-db-june-prod-backups/daily | sort | tail -n 1)
rclone copyto "garage:data-db-june-prod-backups/daily/${latest}$ns.sql.gz" dump.sql.gz && gunzip dump.sql.gz
admin -X DELETE "http://127.0.0.1:13272/v1/namespaces/$ns" || true   # 404 when it is already gone
admin -X POST -H 'content-type: application/json' -d '{}' "http://127.0.0.1:13272/v1/namespaces/$ns/create"
jq -Rs '{requests: [{type: "sequence", sql: .}]}' dump.sql |
  curl -fsS -H "Authorization: Bearer $(data-db-token june-prod rw 600)" -H "x-namespace: $ns" \
    -H 'content-type: application/json' --data-binary @- http://127.0.0.1:13270/v2/pipeline | jq -c '.results[0].type'   # "ok"
cd / && rm -r /root/data-db-restore
```

To restore a whole server, stop it, move
`/var/lib/client-data/data-db/<name>` aside, start it empty and repeat the
create and replay for every dump of the run. To test a backup without
touching the live server, use a throwaway sqld as in the executor
database's restore drill (`runbooks/black-executor-db.md`), started with
`--enable-namespaces` and an admin key, its own name, port and keys.

## Moving hosts

Copy `/var/lib/client-data/data-db/` and the `data-db-*` files in
`secrets/` with the rest of the data directory. Ports, memory and the
Convex pairing are in `data-db/instances.nix`; nothing in the template
names black.

## Known gaps

- The backups are daily. Losing black's disks loses up to a day of changes
  to every database.
- The namespace list comes from sqld's data directory, because v0.24.33 has
  no listing endpoint. A sqld upgrade must keep that layout or bring an
  endpoint; check the backup's namespace count against June's `databases`
  table after one.
- Decrypting an off-host archive needs the operator's age identity, which
  stays off black and Atlas.
- Alerts depend on June prod answering and on June accepting the `data-db`
  check; until then a failure stays in the journal
  (`journalctl -u 'data-db-failed@*'`) and no one is paged.
- No size limit per namespace yet; June meters usage from day one
  (`.plans/2026-12-15-databases-on-black.md`, "Deferred").
