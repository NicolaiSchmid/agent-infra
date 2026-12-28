# Encrypted off-host product recovery

Scope: the six Black Convex deployments, their storage-inclusive snapshot ZIPs,
instance/storage secrets and deployment source, and for June's deployments the
agent source repository and the hosted-workflow bundles the snapshot references
([black-agent-source.md](black-agent-source.md#backup-and-restore)), and since
2026-11-25 the daily SQL dumps of June's executor databases (archive series
`executor-db-<instance>`, [black-executor-db.md](black-executor-db.md#off-host-copy-storage-box)),
and the daily SQL dumps of June's data databases, every namespace of an
instance in one archive (series `data-db-<instance>`,
[black-data-db.md](black-data-db.md#off-host-copy-storage-box)).
This is **not an Atlas VM backup**,
nor full E2B, ClickHouse, Garage, or host disaster recovery. Garage daily copies on
Black are not off-host recovery. No disk deletion or repartition is needed here.

## Activation work — 2026-11-11

The operator selected the existing Mac SSH public key for payload encryption and
supplied `u710483`. This is the parent account, not an assigned subaccount login.
The configured repository therefore uses the parent path. Black's dedicated writer
key must be forced to append-only Borg with `--restrict-to-repository
/home/product-backup/repo`; it must not retain general SSH or file-transfer access.
This replaces the previous subaccount activation dependency with an exact-repository
key restriction on the supplied account. Temporary Atlas parent-account
authorization was revoked after verification. This record also said the Mac
retained maintenance access; that was never true in practice (see
[Access](#access), corrected 2026-12-27).

The four active deployments derive from `hosts/black/convex/deployments.nix`;
retired MODUS archives remain historical recovery material. On 2026-11-11 the
existing remote repository passed a fresh full `borg check --verify-data`.
The configuration now selects age payload encryption to the recorded Mac public
key; this does not change the encryption of historical bootstrap archives.

Recurring encrypted backups are active. All four fresh remote archives contain only
`payload.tar.age`, and a full remote Borg data check passed. The hourly freshness
check passed after those writes. See [activation evidence](storage-box-acceptance-2026-11-11.md).
Independent Mac decryption/key escrow remains unverified, and no external dead-man
monitor has been configured. The hourly host check reports stale archives to June
(see Operations and capacity); it cannot report Black itself being down.
Do not describe those remaining controls as complete.

## Provisioning status (2026-11-04)

Storage Box #692297 (`atlas-backup`, BX11, HEL1-BX570) is provisioned at
`u710483.your-storagebox.de`, with 1 TB reported capacity. Its ED25519 host key
matches the fingerprint in Hetzner's official HTTPS documentation:
`SHA256:XqONwb1S0zuj5A1CDxpOSuD2hnAArV1A3wKY7Z3sdgM`.
The encrypted repository is initialized at parent-account path
`product-backup/repo` using `repokey-blake2`. Initial completed exports for all six
products have been copied off-host, checked with `borg check --verify-data`, and
extracted/verified. All six passed isolated record/blob/config recovery drills; see
[dated acceptance evidence](storage-box-acceptance-2026-11-04.md). They are bootstrap copies; recurring off-host scheduling is
not yet activated. The dedicated subaccount exists according to the operator;
its username and final asymmetric recipient are still needed.

The bootstrap writer key is forced to append-only Borg under
`/home/product-backup`; its unrestricted OpenSSH and RFC4716 entries were removed.
Other pre-existing account keys were preserved. The final subaccount key must be
restricted to its exact repository, and the Atlas parent-account bootstrap key
must be removed after provisioning. (Retention moved off the Mac: it has its own
restricted key, since 2026-12-26 on the history host; see
[Retention](#retention-30-days). Who holds which key today: [Access](#access).)
Black received only the writer key/passphrase, decrypted from SOPS with its host
identity, in root-only runtime files. No host rebuild or product restart occurred.

A disposable remote-repository test found: archive delete exit 0 (logical delete),
compact exit 0 (no data reclamation), full repository delete exit 2. Rolling a copy
back to the last good transaction recovered the deleted fixture with matching
SHA256. This proves the tested restriction, not immutable storage.

## Access

Corrected 2026-12-27. Until then this runbook claimed the Mac held maintenance
access and that the Vaultwarden item `modus-storage-backup` was the account
login. Neither held: the item was stale (renamed under `zz-stale/`), and the
Mac could not connect at all, because the box refused every host outside
Hetzner (External Reachability off, below). The Vaultwarden secure note
`fleet/storage-box/access-map` mirrors this inventory.

**Owner.** Storage Box #692297 (`atlas-backup`) belongs to the Hetzner customer
account `nicolai@wasc.me`, Console project 16665891. It is not under the
"hetzner.com [main]" login (Wasc UG, K0740733819); a search there finds no
Storage Box.

**Settings** (Hetzner Console, the Storage Box's settings):

| Setting | Value | Why |
|---|---|---|
| SSH | on, port 23 | Borg, the retention job, the monthly access check and maintenance run over it |
| SMB, WebDAV | off | nothing uses them |
| External Reachability | **on** since 2026-12-27 | While it is off, only Hetzner-hosted machines can connect (black, Atlas, egress 65.109.71.108); every other host, the Mac and the history host (31.70.200.150) included, gets `Permission denied ()` with no auth method offered, which looks like a key problem but is not. That was the cause of every lockout before 2026-12-27 |

**Account login.** User `u710483` (the parent account), host
`u710483.your-storagebox.de`. Password reset in the Console on 2026-12-27,
stored in Vaultwarden item `fleet/storage-box/parent-account`. Break-glass
only: day-to-day access is by key.

**Keys** in the parent account's `.ssh/authorized_keys`: five, as of the
access check's install (the first four were there on 2026-12-27):

| Key | Fingerprint | Restriction | Private half | Revoke |
|---|---|---|---|---|
| `mac` (RSA 8192) | `SHA256:bqkfML/fKoi1pxLFvbWq2dw2MMeV4zB+15iaQTpN1/s` | none | only on the Mac; also the age restore recipient ([Restore identities](#restore-identities)) | remove its OpenSSH line **and** its RFC4716 block |
| `black-product-backup-writer` (ed25519) | `SHA256:SBOJiginzectSj6BI2sdzug46QW3W3fQJWe3LsWkX6E` | forced `borg-1.4 serve --append-only --restrict-to-repository /home/product-backup/repo`, `restrict` | black, root-only runtime file decrypted from `secrets/product-backup.yaml` (SOPS) | remove its line; Black's backups then fail and page |
| maintenance (ed25519) | `SHA256:Nk6tR0YoQ2DD+pABWnhrA5UzwO6TNkAHr/BUYBszjo4` | none | Vaultwarden item `fleet/storage-box/maintenance-ssh-key` (notes = OpenSSH private key, field `public-key` = its line) only; never pushed to a host (decided 2026-12-27) | remove its line and delete the item |
| `storage-box-retention@history` (ed25519) | `SHA256:IOCb1qUXK1FPVsJZC0Bu3c9kuoMfzWNRVqwRv4xBEis` | forced `borg-1.4 serve --restrict-to-repository /home/product-backup/repo`, `restrict`, **not** append-only | history host `/var/lib/secrets/storage-box/retention-ssh-key`; Vaultwarden `fleet/storage-box` » `retention-ssh-key` | remove its line; the retention job then fails and pages |
| `storage-box-access-check@history` (ed25519) | `SHA256:cv00HzzmgC5yybdstGIvamiLYy5qUOesMjjO3o/VEls`, installed and verified 2026-12-27 (asked for `ls`, the box answered `/home`) | forced `pwd`, `restrict`: prints the working directory, reads no file, writes nothing | history host `/var/lib/secrets/storage-box/access-check-ssh-key`; Vaultwarden `fleet/storage-box` » `access-check-ssh-key` | remove its line; the monthly check then fails and pages |

The two unrestricted keys can rewrite `authorized_keys`, so their holders (the
Mac, anyone with the maintenance key's Vaultwarden item) hold full account
authority, including lifting the writer's append-only restriction. No host
holds an unrestricted key.

**Monthly check.** On the 1st of each month the history host (31.70.200.150,
outside Hetzner) logs in with the access check key, whose forced command is
`pwd` (nunc-immo/compose-services `nixos/hosts/history/storage-box-access-check/`).
A success proves that the box is reachable over SSH from outside Hetzner and
accepts a key login. It does **not** prove that the maintenance key still
works: that key lives only in Vaultwarden, so check it by hand from the Mac
when you rotate or rely on it. The june status pager pages P2 when the check
failed or last succeeded more than 35 days ago, once black's collector keeps
`storage_box_access_check_*` (`hosts/black/metrics/otelcol-hostnet.yaml`;
until then it pages `missing`). A page means work through
"Locked out" below before anything else depends on the box.

Its line, once the key exists (Hetzner's port-23 shell runs a forced
command the way it runs `borg-1.4 serve` for the two Borg keys; `pwd` is
in its command list, and with `restrict` the key gets no forwarding and no
terminal):

```text
command="pwd",restrict ssh-ed25519 <public key> storage-box-access-check@history
```

### Locked out

1. Log in to the Hetzner Console as `nicolai@wasc.me` (second factor by email),
   project 16665891, Storage Box #692297. Check that SSH and External
   Reachability are on: with reachability off, no host outside Hetzner gets in
   however correct its key is.
2. If no working key is left, Reset password there and store the new one in
   `fleet/storage-box/parent-account`.
3. Change `authorized_keys` only by download, edit, upload, compare, one
   operator at a time (say so in the ops channel first). Never
   upload a file you did not just download from the box, and stop if the
   download is empty: uploading it would remove every key, Black's writer
   included.

   The edit runs only when `scp` succeeded and the file is not empty; no diff
   printed means stop. A partial transfer can still be non-empty, so also
   check that `authorized_keys.before` holds every key of the table above
   that should still be there.

   On a fresh box there is nothing to download: log in with the password
   (step 2), create the directory (`ssh -p 23 u710483@u710483.your-storagebox.de
   mkdir .ssh`), run `umask 077; d=$(mktemp -d) && echo "$d"`, write the
   intended lines to `"$d/authorized_keys"` by hand,
   check them with `ssh-keygen -lf` against the table, then upload and
   compare as below.

   ```bash
   umask 077; d=$(mktemp -d)
   scp -P 23 u710483@u710483.your-storagebox.de:.ssh/authorized_keys "$d/authorized_keys" \
     && test -s "$d/authorized_keys" \
     && cp "$d/authorized_keys" "$d/authorized_keys.before" \
     && printf '%s\n' '<the new line>' >> "$d/authorized_keys" \
     && diff "$d/authorized_keys.before" "$d/authorized_keys"
   ssh-keygen -lf "$d/authorized_keys.before"   # one fingerprint per key in the table
   ssh-keygen -lf "$d/authorized_keys"          # the same plus the new key's expected fingerprint
   grep -v '^command=' "$d/authorized_keys"     # only the unrestricted keys (Mac, maintenance) may show
   # The Mac's RFC4716 block, which ssh-keygen -lf skips: must print the Mac's fingerprint.
   sed -n '/^---- BEGIN SSH2 PUBLIC KEY ----$/,/^---- END SSH2 PUBLIC KEY ----$/p' "$d/authorized_keys" \
     | ssh-keygen -i -m RFC4716 -f /dev/stdin | ssh-keygen -lf -
   ```

   Only when the diff shows exactly the intended change, no key is missing,
   and every restricted key's line carries exactly the forced command and
   `restrict` of its Restriction column (above all the writer's
   `--append-only`), upload beside the live file, compare, then move it into
   place (`mv` is in the box's port-23 command list), so a dropped upload
   never truncates the live file:

   ```bash
   b=u710483@u710483.your-storagebox.de; n=.ssh/authorized_keys.$(basename "$d")
   scp -P 23 "$d/authorized_keys" "$b:$n" \
     && scp -P 23 "$b:$n" "$d/authorized_keys.staged" \
     && cmp "$d/authorized_keys" "$d/authorized_keys.staged" \
     && ssh -p 23 "$b" mv "$n" .ssh/authorized_keys \
     && scp -P 23 "$b:.ssh/authorized_keys" "$d/authorized_keys.after" \
     && cmp "$d/authorized_keys" "$d/authorized_keys.after" && rm -rf "$d"
   ```

4. Update the key table here and the note `fleet/storage-box/access-map`.
   Never write an exact Vaultwarden item name into another item's notes:
   `bw get item <name>` also matches text in notes and then fails as ambiguous.

## Provision and activate

Official transport/version reference:
https://docs.hetzner.com/storage/storage-box/access/access-ssh-rsync-borg/
Use Borg 1.x with explicit `--remote-path=borg-1.4`, SSH port 23.

1. Provision a dedicated Storage Box subaccount with access restricted to this
   product repository directory. Record purchased capacity. Enable SSH, disable
   unneeded protocols. Obtain and verify its SSH host key independently.
2. On a trusted recovery workstation generate a dedicated SSH writer key and a
   strong Borg passphrase. Initialize the repository with
   `borg init --encryption=repokey-blake2 --remote-path=borg-1.4 REPOSITORY`.
   Export its key using `borg key export REPOSITORY recovery-key`.
   Store key export, passphrase, account recovery and retention credentials in
   an access-controlled recovery vault **outside Black**; test a second operator
   can obtain them. Repository key plus passphrase are both needed.
3. Install only the writer public key with a forced command
   `command="borg-1.4 serve --append-only --restrict-to-repository /home/REPO",restrict ssh-ed25519 …`
   adapting the actual supported absolute subaccount path after checking it.
   Follow Hetzner's authorized_keys setup on port 23. Verify the command is
   enforced; do not assume an SSH key is restricted merely because it is dedicated.
   Keep the separate retention key (see [Retention](#retention-30-days)) and
   the parent account off Black.
4. In a disposable repository with those same restrictions create two archives,
   attempt archive delete/prune/compact/repository delete with the writer, then
   inspect using retention authority. Record exit codes and recoverability from
   Borg transaction history. Append-only may permit logical deletion while
   retaining segments: it is **not immutable storage**. Reject activation if the
   writer can reclaim old data or escape its repository. Retention authority must
   never compact until unexpected deletions have been investigated.
5. Use private secret input on a trusted machine and SOPS-edit
   `secrets/product-backup.yaml` (never paste secrets into chat or command arguments).
   The encrypted writer key and passphrase are already present. Black's alerts
   need no secret here: they go to June with the june-prod hosted runner key
   (see Operations and capacity). A `product-backup/alert-config` entry left in
   the file is no longer read by Black. Black is an encrypted-file recipient.
   No plaintext secrets belong in Nix/store.
6. Set `services.productBackup.enable = true`, `repository` (SSH URL with
   `:23/./`) and `knownHosts` (verified `[host]:23` key). Evaluate and deploy
   through the normal host change procedure. Run each existing
   `convex-NAME-backup.service` manually, serially. A Borg warning/failure fails
   the service and does not advance the success receipt. Garage upload precedes off-host archiving; remote failure still permits local
   retention to finish and leaves the service failed without advancing off-host success.

No account password is needed for SSH-key operation. The parent account is used
only for bootstrap/retention; do not deliver its authority to Black.

### Optional asymmetric payload encryption

Set `services.productBackup.publicRecipients` to age public keys (`age1…`) or
supported SSH public keys. The writer streams export ZIP + recovery tar + manifest
through age, sealed to every listed recipient, then archives **only
`payload.tar.age`** in the encrypted Borg repository. Any one of the private
identities decrypts it. Borg still uses `repokey-blake2`, but its writer key
alone cannot decrypt the age-protected contents. Private identities stay off
Black and Atlas. Previously created bootstrap Borg-only archives do not gain
this extra layer retroactively.

#### Restore identities

Black seals every payload to two recipients (`hosts/black/storage-box-target.nix`):

| Recipient file | Private identity | Archives it opens |
|---|---|---|
| `hosts/black/storage-box-recipient.pub` | The Mac's SSH key `mac` (`SHA256:bqkfML/fKoi1pxLFvbWq2dw2MMeV4zB+15iaQTpN1/s`), only on the Mac, not in Bitwarden | Every asymmetric archive |
| `hosts/black/storage-box-escrow-recipient.pub` | age X25519 identity, Vaultwarden secure note `fleet/product-backup/restore-age-identity` (`age-keygen` output) | Archives written after the 2026-12-27 switch |

Restore without the Mac: unlock Bitwarden, then decrypt with the note as the
identity file, without writing it to disk:

```bash
age --decrypt -i <(bw get notes fleet/product-backup/restore-age-identity) -o payload.tar payload.tar.age
```

Archives from before 2026-12-27 open only with the Mac key. To rotate the
escrow identity, generate a new one off Black, store it, add its recipient
next to the old one, switch Black, and remove the old recipient only once
every archive sealed to it alone has aged out of retention.

Randomized age ciphertext intentionally prevents cross-snapshot deduplication.
Compression of an already-compressed ZIP offers little benefit. Measure the full
payload size and budget for every retained version. A recovery kit has also been
prepared encrypted to the existing Mac SSH public key; downloading and decrypting
it independently is still required before claiming off-host key escrow.

## Operations and capacity

Hourly health checks fail for each missing or >36h-old successful off-host archive,
including first activation. Every run reports both checks to June's prod deployment
through `scripts/june-alert.py` (`hostedRuns/alerts:report`, authenticated with
`/root/hosted-runner/june-prod-runner.key`): `product-backup` for a missing or stale
archive and `product-backup-bundles` for absent hosted bundles, each `firing` or
`resolved`. June dedupes the hourly repeats, writes the text and alerts its staff.
A failed report also fails the unit. June's side must be deployed first: until
`hostedRuns/alerts:report` exists every run fails on delivery. Test by hand with
`systemctl start product-backup-health` and read `journalctl -u product-backup-health -n 5`
(one `reported … to june-prod` line per check; a healthy run resolves both).
Systemd failure/journal must also be watched by the operator. An external dead-man monitor
is required to detect Black being down (a host cannot alert when powered off).
Do not mark activation complete until that monitor observes daily completion.

Root-only `/var/lib/product-backup/NAME.json` records ZIP compressed/uncompressed
bytes, SHA256 and Borg JSON statistics (original/compressed/deduplicated bytes).
Initial measurement: five available June production daily ZIPs total 430,115,231
bytes; a Borg ZIP-only measurement added 401,504,802 bytes. Three exports were
empty before migration; only the last two are populated, so this is not a steady
week of usage. The latest ZIP is 216,111,361 bytes and added 188,119,049 bytes after
the previous populated ZIP (about 13% reused). Exact duplicate ZIPs added zero
bytes in the measurement. June production is >99.9% of the six initial ZIP bytes.
Age wrapping would forgo that cross-version reuse; 28 versions at the current
ZIP size alone are about 5.64 GiB before recovery metadata and safety headroom.
Do not extrapolate the migration jump as an ordinary daily growth rate.

Continue to at least 7 daily exports per deployment and aggregate actual repository
size using retention credentials. Compressed ZIPs can deduplicate poorly. Size for
30 daily archives per deployment (the retention below) plus 30% headroom using
measured added bytes, not raw database size. Cache and manifests add local space; ZIPs are
hardlinked into a private temporary directory, not copied. Only one Borg job runs
at once; no local history is accumulated.

Retained append-only segments consume capacity until compaction. Alert on
provider quota independently.

## Retention (30 days)

MODUS's AVV Anlage 2 (TOMs, `docs/legal/toms.md` in `NicolaiSchmid/june`) and the
DSFA state that product data is backed up daily, encrypted, and kept 30 days.
Decision 2026-11-19 (Nicolai Schmid): **nothing older than 30 days**, automated, in
both copies: the Storage Box and Black's local Garage copy. A current deployment
always keeps its newest backup, so a stalled backup never deletes its last good copy.
That copy is reported as over-age. This replaces the earlier manual 14 daily /
8 weekly / 6 monthly suggestion (about six months). It also replaces a first proposal
of `--keep-daily 30`, which counts days with a backup: missed days would have kept
june-prod's data about 39 days.

Where it runs: **the history host**, an IONOS SE VPS on the tailnet, as the
systemd timer `storage-box-retention` (nunc-immo/compose-services
`nixos/hosts/history/storage-box-retention/`, daily 12:15 UTC, `Persistent`;
log `journalctl -u storage-box-retention`, state and receipt
`/var/lib/storage-box-retention/`; host side in that folder's README,
"Storage Box retention"). It moved there from Forge on 2026-12-26 (Nicolai
Schmid: running it on a Mac is an anti-pattern); the Forge job was never
activated. It never runs on Black: Black's writer key stays append-only and
Black holds no prune or compact authority or timer. Atlas is excluded too: it
is the agent workstation, and parent-account access was deliberately revoked
there. On the history host the retention key and the Borg passphrase are
root-only pushed secrets (`/var/lib/secrets/storage-box/retention-ssh-key` and
`retention-passphrase`), whose only other copies are in Vaultwarden,
`fleet/storage-box` » `retention-ssh-key` and » `retention-passphrase`
(renamed from the `fleet/storage-box-retention` folder on 2026-12-27; the note
`storage-box-retention recovery note` holds the public key and its
`authorized_keys` line). The key can delete the whole repository, so treat
root on the history host as backup-deletion authority.

The retention key is a separate SSH key on the parent account. Its forced command
is exact-repository but **not** append-only:
`command="borg-1.4 serve --restrict-to-repository /home/product-backup/repo",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDQf4giR4FRoMHkENiYtulRStfp0DIxxY6gLLWSwJjf2 storage-box-retention@history`.

Each run (`retention.py` in that folder) chooses the archives itself and deletes
exactly those with `borg delete`: every archive older than 30 days, checkpoints of
interrupted backups included, except the newest complete archive of each current
series and every archive of a held series (`held`, see [Activate](#activate)).
The current series (`current` in the job) mirror `hosts/black/convex/deployments.nix` and the
executor and data database instances; the flake check `storage-box-retention-series`
fails when they drift. Borg's own `prune --keep-within 30d --keep-last 1` is not
used: Borg counts `--keep-last` only among archives `--keep-within` did not keep,
so it would keep an expired archive beside recent ones. Series come from the
repository, so a retired deployment is deleted entirely once its archives pass
30 days unless it is held; an archive outside the `NAME-<export
timestamp>` scheme fails the run. Each run fails closed:

1. It lists every archive and compares the listing with the baseline of the previous
   run. An archive that disappeared without this job deleting it (for example a
   logical delete through the append-only writer) stops the run before any delete
   or compact: compacting would make such a deletion permanent. Investigate and
   recover from Borg transaction history first. A missing archive that is past the
   30 days by now counts as deleted (by a run that failed partway, or due anyway),
   so a transient failure does not block later runs.
2. On a real run it records the listing as the baseline, then deletes. A dry run
   only prints "Would delete" lines.
3. It lists again. An archive gone that it did not delete (a writer-side delete
   meanwhile) stops the run before the baseline moves; otherwise the survivors
   become the next baseline.
4. It compacts (`--threshold 0`, every segment with freed space, not only those
   past Borg's default 10 %), which is what frees the deleted archives' data on the Storage Box,
   except in dry-run mode and until an earlier real run has set a baseline
   (`armed`; a dry run never does), and only after one more listing still matches
   the baseline. Unguarded is only the moment between that listing and
   `borg compact` taking the repository lock.
5. It writes `last-run.json` (deleted names, survivor count, compaction, survivors
   older than 30 days, held archives listed apart under `held`, and in a dry run
   what it would delete).

Alerts never go through Pushover (decided 2026-11-24). Every run, a killed
one too, writes node exporter textfile metrics on the history host
(`storage_box_retention_{last_run_timestamp_seconds,last_exit_code,last_success_timestamp_seconds,dry_run}`).
Black's hostnet collector reads them with the history host's other metrics
(`hosts/black/metrics/otelcol-hostnet.yaml`, `deployment="history"`), and the
june status pager pages P2 when the last success is older than 26 hours, the
last run failed, the job is still a dry run, or the metrics are missing
(june `apps/status/src/core/backup-retention.ts`). No June key lives on the
history host. A run missed while the history host waits for its disk
passphrase after a reboot follows the unlock.

Memory: the job's unit has `MemoryMax=512M`. The borg client keeps only the
chunk index; `borg compact` runs inside `borg serve` on the Storage Box. On
2026-12-26 the repository held 269 archives, 31 GB in 12,708 unique chunks,
and `borg info` building a fresh cache peaked at 85 MB resident.

Only june-prod holds customer (Kanzlei) data (see below). Its bootstrap archives
from 2026-11-04 were the oldest and went with the first real run on 2026-12-28.

### Activate

Done:

- 2026-12-26: the key was generated on Atlas, stored in Vaultwarden (private
  key, passphrase copied from Black's runtime secret, recovery note) and the
  local copy deleted; the job is deployed on the history host as a dry run.
- 2026-12-27: the key line above is installed on the Storage Box (after
  [Access](#access) was restored). From the history host: a sibling repository
  path answers "Repository path not allowed" (exit 2), the key gets no shell,
  the real repository lists, and `systemctl start storage-box-retention`
  ended `Result=success` as a dry run: it would delete 84 of 286 archives;
  nothing was deleted.

- 2026-12-28: `retention.py` holds series by name (compose-services #199);
  the dry run after it would delete 86 of 294 archives, none held. With
  `dryRun = false` (compose-services #200, approved by Nicolai Schmid), the
  first real run, started by hand at 13:20 UTC, ended `Result=success`:
  86 archives deleted, 208 kept (4 held), none older than 30 days outside
  the held series; compaction deferred to the next run as designed, so the
  deleted data is freed from the 12:15 UTC run of 2026-12-29. The pager's
  `dry_run` metric reads 0.

**Exception, decided 2026-12-27 (Nicolai Schmid):** the retired `modus-dev`
and `modus-prod` series (two archives each, from 2026-11-04; those
deployments are no longer backed up) are kept for now, outside the 30-day
rule. This is a deliberate exception, recorded in june
`docs/legal/nachweise/retention.md`. The job holds them by name (`held` in
compose-services `nixos/hosts/history/storage-box-retention/default.nix`):
never deleted, still covered by the deletion check. Ending the exception is
removing the names there.

To install the key again (a new box, a rotated key), add its line through
[Locked out](#locked-out), step 3. For a rotation, remove the old key's line
in the same edit (the diff shows one line out, one in), update its
Vaultwarden items, the table and the literal line in this section, push the new private key to the history host
(`nix run .#fleet-secrets -- push history storage-box --rotate`)
before the checks below, and confirm that the old key is refused. Then, from Atlas (secrets: compose-services `nix run .#fleet-secrets -- push history`,
already done once; repeat after a reinstall):

```bash
# Restriction check: a sibling path must fail with "Repository path not allowed".
ssh root@history 'BORG_REPO=ssh://u710483@u710483.your-storagebox.de:23/./product-backup/test-repo storage-box-borg borg list'; echo "exit $?"
# The real repository answers.
ssh root@history 'storage-box-borg borg list --last 3'
```

Only while `dryRun = true` (before activation), also run the job once. Once
retention is real this unit deletes and compacts, so for a rotation after
activation the two checks above are the validation and the next daily run
shows in the pager:

```bash
ssh root@history 'systemctl start storage-box-retention; journalctl -u storage-box-retention -n 200 --no-pager; cat /var/lib/storage-box-retention/last-run.json'
```

Review the "Would delete" lines. Then set `dryRun = false` in
`nixos/hosts/history/storage-box-retention/default.nix` by pull request; the
fleet deploys it. The first real run deletes but defers compaction because it
has no baseline yet. Later runs compact after the deletion check. Record the
first real run in the acceptance evidence. To pause, remove the timer from
the module. To delete by hand, run the same unit (`systemctl start
storage-box-retention`); `storage-box-borg borg <command>` on the history host
runs any Borg command with the job's key, and `borg compact` only after the
same check.

### Other copies of product data

Only june-prod holds customer data, checked 2026-11-19 by table names and record counts,
not content. june-dev holds test data, and the modus-gateway deployments hold gateway
usage metadata with no Kanzlei content (see the TOMs). The rules below apply to every
deployment. All of them run in `convex-NAME-backup` on Black (`hosts/black/convex.nix`)
after each successful export.

- Garage `NAME-backups/daily`: the local copy of every backup ZIP, kept as long as
  the off-host copy. ZIPs older than 30 days are deleted; the newest is always kept.
  This is a convenience copy, not off-host recovery. At june-prod's current size
  (about 240 MB a day) it needs about 7 GB.
- Garage `NAME-exports`: Convex's own export objects. Each one is the same ZIP as the
  daily backup. They are deleted after 14 days. On 2026-11-19 nothing had removed
  them; june-prod held 31, with full production exports from 2026-11-03.
- Garage `NAME-snapshot-imports`: upload files of finished snapshot imports, deleted
  after 14 days. On 2026-11-19 this was june-prod's 214 MB production migration
  snapshot (2026-11-03) and june-dev's three test fixtures (2026-10-30).

## Isolated restore acceptance (required before claiming recoverability)

Use a separate disposable host with no production network routes, DNS, webhooks,
email or payment access. Restore using escrowed credentials, not Black's files.
Select an archive, `borg check --verify-data REPOSITORY`, then in a private empty
directory `borg extract REPOSITORY::ARCHIVE`. With asymmetric payloads, decrypt
`payload.tar.age` using the Bitwarden-held private identity and unpack it in that
private directory first. Keep the private identity off Black. Run
`python3 scripts/storage-box/verify-restore.py DIRECTORY` from this repository.
Extract recovery.tar only on that isolated host; it contains live secrets.

For **each of six deployments** start a fresh isolated Convex and Garage using the
archived compose/config and matching pinned backend image (fetch approved images
before blocking egress). Restore instance/storage credentials from recovery.tar,
recreate buckets using archived provisioning configuration, generate/verify admin
access, and import `export.zip` with the matching Convex CLI's
`convex import --replace-all -y` against the isolated deployment. Keep endpoints
loopback-only and never use production URLs or an existing database.

Before the drill record known non-sensitive record IDs/counts and storage file
IDs/SHA256s from the export. After import query those records through the API,
compare counts and fields, fetch referenced blobs through Convex storage URLs and
compare SHA256s. Verify schema/functions deploy from the appropriate product
repository revision (agent-infra is infrastructure source, not product source),
instance secret/admin access, storage credentials and deployment ports/image.
Record source revision, archive ID, export timestamp, integrity result, record/blob
assertions, elapsed recovery time and operator in a private drill receipt. An empty
storage export needs an explicit no-blobs observation, not a fabricated blob test.
Destroy the isolated secrets/state afterwards. Archive integrity alone is not a
successful application restore. The archive checks and synthetic deletion test above have been collected; application-drill evidence must be reported separately.

For an automated data/config drill after archive extraction, use
`python3 scripts/storage-box/drill.py DIRECTORY --cli /path/to/convex/bin/main.js --receipt /path/outside/DIRECTORY/receipt.json`.
Preload the exact archived image. This creates a capped disposable backend on a
Docker internal network, publishes no ports, imports into fresh state, restores
application environment variables, re-exports with storage, and compares every
record plus blob SHA256. `_storage.internalId` is backend-local and is excluded
from record comparison; public IDs, other metadata and bytes must match. No
application source/functions are deployed by this data drill, so it does not
prove custom application behavior or rebuild the original Garage server. Private
receipts include image/config/access results.

Restored copies are deleted after use (MODUS DSFA, section 2.5). Whether the drill
passes or fails, `drill.py` removes the container, its network, the restored
database and the extracted archive DIRECTORY itself. Only a drill that passed and
removed all of it writes the receipt (counts, digests, image, no records,
`restored_copy_removed: true`) to `--receipt`. If anything is left it writes no
receipt, exits non-zero and names what to delete by hand. It refuses a DIRECTORY
that still holds an `exercise-*` directory from an interrupted drill: remove that
drill's `product-restore-*` container and network first. A manual
restore without `drill.py` ends the same way: `docker rm -f -v` the backend, remove
its network, delete the extraction and any decrypted `payload.tar.age` contents, and
record the deletion in the drill receipt.

## After a production restore: delete again what was deleted

MODUS's DSFA section 2.5 requires repeating deletions before the restored
platform is used. **Keep traffic closed until the guard below succeeds.**
This is a proposed operator procedure for june-prod, the deployment with firm
data. The hook is off and the external collector is unprovisioned. Existing
archives lack anchors and cannot pass. An isolated drill, manual comparison
or successful import alone never authorizes reopening.

### Prepare before activating anchored backups

1. Deploy and test June's transactional deletion journal, internal
   `deletionRecovery:anchor` mutation, `deletionRecovery:page` query and matching
   `scripts/deletion-recovery/operator.ts` in isolation first. Confirm the
   journal retains every link for the full 30 days, including concurrent
   deletions during export. Confirm the source reports
   `https://june-prod.convex.modusservice.com`. Test replay and its verification
   on a disposable restore with no external side effects.
2. Provision an independent recovery host outside Black and Atlas. Pin reviewed
   June and agent-infra checkouts at `/opt/june` and `/opt/agent-infra`. Preinstall
   June dependencies, pnpm, Node, age, OpenSSH and Python 3.11+ on the service
   PATH. Synchronize clocks. Give the dedicated `june-recovery` account the
   source admin key in a private runtime file and the verified age recipient
   file from the service below. Treat this account as production admin.
   Escrow the decryption identity separately, off both machines.
3. Maintain an authenticated loopback-only forward from 127.0.0.1:13220
   to Black's 127.0.0.1:13220. Configure a separate pinned SSH alias
   `june-anchor-index` with a dedicated key restricted on Black to
   `restrict,command="cat /var/lib/product-backup/deletion-anchors.json"`.
   Allow that command to read the index. Grant no shell or forwarding to
   this key. The index contains backup identifiers, hashes and anchor IDs.
4. Stage [the service](../scripts/storage-box/june-deletion-collector.service)
   and [timer](../scripts/storage-box/june-deletion-collector.timer) in
   `/etc/systemd/system` on that host. Test the complete path with fixtures,
   including interruption, rotation, identity recovery and the cutover hook.
   Arrange independent alerts for failed runs, missing hourly success for
   two hours and missing expected backups. Measure capacity for up to 30
   daily ledgers plus retries and staging, and verify refresh finishes in
   50 minutes. Each run reads the full journal from each retained anchor.
5. Only after these prerequisites and separate change approval, enable
   `deletionRecovery` in Black's [backup job](../hosts/black/convex.nix).
   Each june-prod backup must obtain a fresh anchor before requesting export.
   Borg success publishes the manifest binding to the index. Verify the
   first anchored backup, then on the external host run
   `systemctl daemon-reload && systemctl start june-deletion-collector.service && systemctl enable --now june-deletion-collector.timer`.
   Confirm all retained anchored archives have matching receipts. A failed
   index publication needs investigation even if Borg created the archive.

Each refresh replaces the receipt only after checking the new ciphertext
digest, time and nondecreasing count. It removes superseded ciphertext and
expires directories at the first run 30 days after backup start, even if SSH
fails. Black trims index metadata on successful backups. The guard rejects
expired backups even if a newest copy survives retention. Investigate missed
runs and remove stale copies after outages. Do not snapshot the collector
state into a longer retention tier.

### Mandatory promotion procedure

Keep the source and restore separate. On the external operator, stop traffic,
workers, scheduled jobs and all other writers to the source. Drain in-flight
transactions and confirm the freeze independently. Keep the source readable.
Use the authenticated extracted manifest of the selected backup. Run from
the pinned June root as the collector account with a new private bundle path.

```bash
cd /opt/june
python3 /opt/agent-infra/scripts/storage-box/deletion_recovery.py freeze \
  13220 /run/june-recovery/source-key /etc/june-recovery/recipient \
  /var/lib/june-deletion "$new_bundle" "$manifest"
```

Record the printed receipt SHA256 directly in the independent incident record
with the archive ID, freeze time, operator and source isolation evidence.
The receipt binds the ciphertext hash, backup and freeze cutoff. Transfer the
bundle separately. A routine hourly copy cannot prove the final interval.
If the source is lost before the final collection, coverage is incomplete,
or any writes resume, **stop**. A new freeze and collection are required.

On an isolated host import that exact verified ZIP as above. Deploy the
reviewed June replay functions, configure the expected source identity as
required by June, and ensure the isolated port has no tunnel to production.
Keep workers, egress and ingress blocked. Reconcile privacy requests, staff
actions, membership and firm removals, external identities, files and other
stores against independent receipts. Repeat outstanding actions safely and
verify the results. Unattributed data or unresolved requests block cutover.

Make the reviewed site-specific cutover executable the only authorized route
to reopen. It receives the isolated port as its last argument and must check
the incident approvals, continued freeze and target identity before routing.
No such routing permission or executable is provisioned here. Run from the
pinned June root with the digest from the incident record, never from the
transferred bundle.

```bash
cd /opt/june
python3 /opt/agent-infra/scripts/storage-box/deletion_recovery.py promote \
  "$isolated_port" "$isolated_key_file" "$bundle" "$identity_file" \
  "$restore_directory" "$recorded_receipt_sha256" /usr/local/sbin/june-cutover
```

The guard verifies the receipt, archive binding, ZIP, ciphertext and coverage,
then calls June replay and invokes cutover only on verified success. Any
failure requires continued isolation and investigation, including checking
for partial changes. Record the result privately. Remove temporary bundles,
keys and disposable restores after use and before the 30-day cutoff.

## Implementation validation

Plan: reuse each completed storage-inclusive export → archive with encrypted
recovery material → publish last-success receipt → alert on stale receipts →
provision/test restrictions → measure a week → isolated application restore.
Local review covered fresh-export selection, fail-closed encryption/success, effective systemd/image and application-environment capture, asymmetric payload packaging,
credential separation, bounded sequential Borg access and product-only scope.
Default and enabled Black derivations evaluated (enabled evaluation used an empty
test-only SOPS file, not activation credentials). Six tests cover valid/invalid exports, failure/success receipts, age round-trip packaging, Pushover delivery failure and stale/missing/future success timestamps. The remote restriction and initial archive checks above passed. Final subaccount scheduling, public-recipient selection and external escrow remain activation gates (Pushover delivery was dropped on 2026-11-24; alerts go to June). No full NixOS switch was made.
