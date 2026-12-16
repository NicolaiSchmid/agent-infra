# History host (IONOS SE VPS)

`history` keeps black's metrics (VictoriaMetrics) and logs (VictoriaLogs)
indefinitely, for agents to query over the tailnet
(`runbooks/observability.md`). Decided by Nicolai Schmid: full history of
all metrics and logs, not on black, read only by agents (2026-12-15), on
an IONOS SE VPS (2026-12-16). Logs can carry client content, and IONOS SE's
data processing agreement (v1.4, section 5.4) binds it to § 203 StGB; the
IONOS Cloud GmbH agreement v11/2026 no longer does (june repository, the
bare-metal plan `.plans/2026-12-16-ionos-bare-metal-host.md`, D11). The
legal follow-up is OP-51 in the june repository's
`docs/legal/offene-punkte.md`.

| Part | Where |
|---|---|
| The VPS | ordered once by hand in the Cloud Panel of IONOS SE ("Install"); no OpenTofu: the IONOS SE VPS has no maintained provider (`oneandone` was archived in 2025-09) |
| NixOS | `hosts/history/` here, installed with nixos-anywhere like black |
| Shipping from black, the backup bucket on black's Garage | `hosts/black/history-shipping.nix` |
| Ports, tailnet names, disk, backup target | `hosts/history/ports.nix` |
| Overview, cost, legal | june repository, `docs/infrastructure/observability-history-host.md` |

## Size and cost

VPS M+ from https://www.ionos.de/server/vps (checked 2026-12-16): 2 vCores,
4 GB RAM, 120 GB NVMe, unlimited traffic, one IPv4 address included,
monthly cancellable. Decided by Nicolai Schmid on 2026-12-16: M+ rather
than S+, for breathing room and because the next wave of sources (below)
lands here too, and a VPS+ plan probably cannot change in place.

| Item | Cost |
|---|---|
| VPS M+ | 12 EUR a month incl. VAT, plus 10 EUR setup once |
| IPv4 | included |
| Traffic | included |
| Backups | on black's Garage, no extra cost (black's disk, bounded by the bucket quota) |
| **Total** | **12 EUR a month** |

**Future sources.** The wasc.me, nunc.immo and Attaché deployments are
planned to ship here as well; nothing is built for them. Each needs its
own legal check before its logs ship: wasc.me and Nunc may not be MODUS's
own processing.

**Memory.** Every long-running unit has a hard cgroup limit, and the
stores' queries are bounded in number and size (`hosts/history/stores.nix`,
`query.nix`, `backup.nix`):

| Unit | `MemoryMax` | Inside it |
|---|---|---|
| VictoriaMetrics | 1280M | `GOMEMLIMIT` 1100 MiB; caches 512 MiB; 4 queries at a time, the next waits 10 s; 256 MiB and 200,000 series per query |
| VictoriaLogs | 896M | `GOMEMLIMIT` 760 MiB; caches 320 MiB; 4 queries at a time, the next waits 10 s |
| vmauth (query port) | 128M | 16 requests in flight |
| node exporter | 96M | |
| restic backup, 02:30 UTC | 768M | `GOMEMLIMIT` 640 MiB |
| OS, tailscaled, sshd, journald | none | about 300 MB |

The limits add up to about 3.5 GB with everything at its peak at once;
zram (half the RAM, compressed) is the cushion. Why that is enough:
ingestion is small (metrics every 15 s, about 1 KB of memory per active
series, and the sources' log rate), so the stores' caches only make
queries faster. What can be large is an agent's long-range query. In
VictoriaMetrics it fails with an error naming the limit. VictoriaLogs has
no per-query memory limit: Go collects hard as it nears `GOMEMLIMIT`, and
past `MemoryMax` the kernel ends that one store, which restarts while
black's shippers buffer; the agent sees a broken connection, the host
stays up. Builds never run here: every switch builds on Atlas
(`--build-host localhost`).

Signals for the next size (VPS L+: 4 vCores, 8 GB, 240 GB, 22 EUR a month
incl. VAT on the same page, checked 2026-12-16):

- the disk passes 80 % ("Disk");
- a store restarts after a memory kill (`node_vmstat_oom_kill` rises;
  `systemctl show -p NRestarts victoriametrics victorialogs`);
- swap stays in use (`node_memory_SwapFree_bytes` well below
  `node_memory_SwapTotal_bytes` outside the backup) or memory pressure
  stalls (`node_pressure_memory_stalled_seconds_total` rising);
- ordinary agent queries keep hitting the limits (VictoriaMetrics logs
  `-search.maxMemoryPerQuery` or `-search.maxUniqueTimeseries` errors).

**A larger VPS is a new VPS.** IONOS's help page "Important information on
upgrading your VPS" says "With VPS+ contracts, it is not possible to change
the plan" (checked 2026-12-16), while the same page promises an in-place
upgrade with the disk kept and grown for its regular VPS. Whether the M+
on the product page is such a VPS+ contract is not stated; check in the
Cloud Panel after ordering whether it offers an upgrade. Until that is
known, plan the move as "Move to a new VPS" below.

## Disk

One 120 GB disk for the OS and the history (`hosts/history/disko.nix`);
the OS, its Nix store and two weeks of generations take a few GB, so 80 %
is about 92 GB of history. The earlier estimate for black alone was about
60 GB of metrics and 10 to 20 GB of logs a year, so black alone reaches
80 % in a little over a year; the planned sources shorten that. Measure the
real rate from the first weeks (query below) and order the next size
before 80 %.

- **Visible before 80 %.** The node exporter on the history host
  (`configuration.nix`) is scraped over the tailnet by black's hostnet
  collector (`hosts/black/metrics/otelcol-hostnet.yaml`), so its disk,
  memory and OOM counters are on `https://metrics.modusservice.com/metrics`
  as `deployment="history"` (and in the history itself, through vmagent).
  The june status pager's check on them is a follow-up there
  (`apps/status/src/core/history-delivery.ts`): P2 at 80 %, and a silent
  source when the series is missing. Until it exists, an agent checks:

  ```sh
  curl -s http://history.takaya-buri.ts.net:8427/api/v1/query --data-urlencode \
    'query=1 - node_filesystem_avail_bytes{deployment="history",mountpoint="/"} / node_filesystem_size_bytes{deployment="history",mountpoint="/"}' \
    | jq '.data.result[0].value[1]'
  ```

- **Backstop.** VictoriaMetrics stops taking writes while 3 GB are free,
  VictoriaLogs at 2 GB, so the OS never runs full. black's shippers then
  fail to send and buffer, and the pager reports "black is not delivering"
  (`runbooks/observability.md`, "Delivery").
- **No downsampling.** Downsampling is in VictoriaMetrics' enterprise
  edition only; a coarser `-dedup.minScrapeInterval` (30 s instead of the
  15 s black sends) would halve the metrics but lose resolution, which is
  a decision, not a tuning step. Retention stays indefinite (L8 in the june
  repository's `.plans/2026-12-15-latency-monitoring.md`).

## Install

Nicolai's steps, in order. Nothing here has been applied.

1. **Order the VPS.** At https://www.ionos.de/server/vps, VPS M+:
   location Germany (record the data center the Cloud Panel shows), image
   Ubuntu (current LTS), the admin SSH key (`modules/keys.nix`, `admin`).
   Note the public IPv4 address.
2. **Cloud Panel firewall.** IONOS's default policy for a Linux image
   admits TCP 22, 80, 443, 8443 and 8447 (help page "VPS+: Getting
   started", checked 2026-12-16); outgoing SMTP on port 25 is blocked. In
   Network › Firewall Policies, change the server's policy to TCP 22 only,
   from the operator's address if it is fixed. After step 8, remove that
   rule too: the host is then reached over the tailnet only, and the
   installed NixOS admits nothing on its public interface anyway. Not
   verified: whether IONOS's external firewall lets replies to outgoing
   connections back in with no incoming rule; Tailscale reaches its
   coordination server and DERP relays outbound either way. If the host
   drops off the tailnet, the Cloud Panel's remote console still reaches
   it.
3. **Tailnet policy.** In the Tailscale admin console, add the tag and the
   rules (fill in the tailnet addresses):

   ```jsonc
   "tagOwners": { "tag:history": ["autogroup:admin"] },
   "hosts": {
     "atlas": "100.x.y.z",
     "black": "100.x.y.z",
     "nicolai-mac": "100.x.y.z"
   },
   "grants": [
     // Agents read through the query port.
     { "src": ["atlas", "nicolai-mac"], "dst": ["tag:history"], "ip": ["tcp:8427"] },
     // black writes to the stores, and its collector reads the node exporter.
     { "src": ["black"], "dst": ["tag:history"], "ip": ["tcp:8428", "tcp:9428", "tcp:9100"] },
     // The history host's backups into black's Garage, through the proxy.
     { "src": ["tag:history"], "dst": ["black"], "ip": ["tcp:3910"] },
     // Administration (Tailscale SSH needs the network grant too).
     { "src": ["autogroup:admin"], "dst": ["tag:history"], "ip": ["tcp:22"] }
   ],
   "ssh": [
     { "action": "accept", "src": ["autogroup:admin"], "dst": ["tag:history"], "users": ["root"] }
   ]
   ```

   If the policy still has an allow-all rule, `tag:history` is reachable by
   every device until that rule is narrowed.
4. **Auth key.** Create a one-off, pre-authorized auth key with the tag
   `tag:history` (Settings → Keys). It goes onto the host's disk at
   install, never into a file of the repository or the shell history.
5. **Prove the target is fresh.** nixos-anywhere formats the whole disk:
   history included. The target must be the Ubuntu image just ordered: its
   address the one the Cloud Panel shows for the new VPS (compare by eye,
   not from memory or shell history), one disk of about 120 GB that is
   `osDisk` in `hosts/history/ports.nix` (`/dev/vda`; if not, change
   `osDisk` in a commit and install that revision), Ubuntu installed
   minutes ago, and nothing else on it. Anything else stops:

   ```sh
   ssh root@<public_ip> 'set -eu; os=/dev/vda
     hostname; ip -4 -br addr show scope global
     lsblk -dno NAME,SIZE,TYPE
     [ -b "$os" ] || { echo "$os missing: stop"; exit 1; }
     [ "$(lsblk -dno NAME -e 7,11 | wc -l)" -eq 1 ] || { echo "more than one disk: stop"; exit 1; }
     lsblk -lno MOUNTPOINTS "$os" | grep -qx / || { echo "root is not on $os: stop"; exit 1; }
     . /etc/os-release; [ "$ID" = ubuntu ] || { echo "not Ubuntu ($ID): stop"; exit 1; }
     [ ! -e /etc/NIXOS ] || { echo "already NixOS: this may hold the history, see Reinstall: stop"; exit 1; }
     [ ! -e /var/lib/private/victoriametrics ] || { echo "history found: stop"; exit 1; }
     born=$(stat -c %W /etc/hostname)   # 0: unknown, judged by the confirmation below
     [ "$born" -eq 0 ] || [ $(( $(date +%s) - born )) -lt 86400 ] || { echo "installed over a day ago, not just ordered: stop"; exit 1; }
     [ -z "$(ls -A /home /srv /opt 2>/dev/null)" ] || { echo "data in /home, /srv or /opt: stop"; exit 1; }
     echo "fresh Ubuntu on $os: ok"'
   ```

   Then type the address once more as confirmation, so a pasted wrong one
   stops here: `read -r ip; [ "$ip" = <public_ip> ] && echo confirmed`.

6. **NixOS and the tailnet.** From Atlas, at the agent-infra revision to
   install, built on Atlas. The auth key goes into a private temporary
   directory that nixos-anywhere copies onto the new system, and is read
   without echo:

   ```sh
   keydir=$(mktemp -d) && chmod 700 "$keydir"
   install -d -m 700 "$keydir/var/lib/tailscale-authkey"
   read -rs key && printf '%s' "$key" > "$keydir/var/lib/tailscale-authkey/key" && unset key
   chmod 600 "$keydir/var/lib/tailscale-authkey/key"
   nix run github:nix-community/nixos-anywhere -- \
     --flake github:NicolaiSchmid/agent-infra/<rev>#history \
     --build-on local \
     --extra-files "$keydir" \
     --target-host root@<public_ip>
   rm -rf "$keydir"
   ```

   After the reboot the host joins the tailnet as `history` with
   `tag:history`. Then, over the tailnet, remove the spent key:
   `ssh root@history 'rm -rf /var/lib/tailscale-authkey'`. If it does not
   appear on the tailnet: the Cloud Panel's remote console shows the boot.
7. **Switch black** to the same agent-infra revision. It starts the
   shippers (`runbooks/black-metrics.md`, "Deploy"), which buffer until the
   stores open, and creates the backup bucket, its quota and key
   (`history-backup-garage`):

   ```sh
   ssh root@black "nixos-rebuild switch --flake github:NicolaiSchmid/agent-infra/<rev>#black"
   ```

8. **Backup key and password.** The Garage key from black straight into
   the host, never onto the screen; then the restic password, pasted
   without echo. On a first install, generate it in the password manager
   first (it is the only copy besides the host). On a reinstall or a move,
   paste the existing one from the password manager: a new password cannot
   open the existing repository.

   ```sh
   ssh root@black 'cat /var/lib/client-data/secrets/history-backup-garage.env' \
     | ssh root@history 'umask 077; mkdir -p /var/lib/history-backup && cat > /var/lib/history-backup/garage.env'
   read -rs pw && printf '%s' "$pw" \
     | ssh root@history 'umask 077; cat > /var/lib/history-backup/restic-password' && unset pw
   ssh root@history 'history-restic init'        # first install only
   ssh root@history 'history-restic snapshots --latest 1'   # must list a snapshot after a reinstall
   ```

   Then remove the Cloud Panel's SSH rule (step 2).
9. **Open the stores.** They start only once the disk carries the ready
   marker, so an empty or half-restored host never takes writes or adds
   empty snapshots to the backup. On a first install:

   ```sh
   ssh root@history 'touch /var/lib/private/.history-ready && systemctl start victoriametrics victorialogs vmauth-query'
   ```

   After a reinstall or a move: "Restore" first.
10. **Verify** (`runbooks/observability.md`): `up` has the black series, a
    LogsQL query for `_time:5m {source="journald"}` returns lines, the
    delivery counters rise, the disk query under "Disk" answers, and a
    first backup runs: `ssh root@history 'systemctl start history-backup'`.

Later changes to the host, built on Atlas:

```sh
nixos-rebuild switch --flake github:NicolaiSchmid/agent-infra/<rev>#history \
  --target-host root@history --build-host localhost
```

nixos-rebuild never formats the disk; only nixos-anywhere does.

## Reinstall or move to a new VPS

A reinstall (a broken OS) and a move (a larger VPS, "Size and cost") both
start from an empty disk and end with "Restore". Not rehearsed.

1. Hold black's writes while the old host still runs, so nothing is
   accepted after the last backup: the stores stay up for the backup, and
   black's shippers buffer from here (2 GiB each,
   `runbooks/observability.md`). The rule lives until the host goes down:

   ```sh
   ssh root@history 'iptables -I INPUT -i tailscale0 -p tcp -m multiport --dports 8428,9428 -j REJECT
     ip6tables -I INPUT -i tailscale0 -p tcp -m multiport --dports 8428,9428 -j REJECT'
   ```

2. A last backup, `ssh root@history 'systemctl start history-backup'`, and
   check it finished and is tagged `complete` ("Backups"). Then stop the
   old stores (`systemctl stop victoriametrics victorialogs`).
3. Remove the old node from the tailnet (admin console, Machines): a
   reinstalled or new host enrolls as a new node, and gets the name
   `history` only once the old one is gone.
4. A move: order the new VPS ("Install", steps 1 and 2). A reinstall:
   reinstall the Ubuntu image in the Cloud Panel, which deletes everything
   on the disk.
5. "Install", steps 4 to 6 and 8, with the existing restic password and
   without `history-restic init` (the repository exists; black is already
   switched), then "Restore", then step 10. For a move, cancel the old VPS
   once the new one has passed a night's backup.

## Backups

Nightly at 02:30 UTC, `hosts/history/backup.nix`: one restic snapshot of
both stores, encrypted on the host, into the bucket `history-backups` on
black's Garage over the tailnet. black holds only ciphertext: the
repository password is on the host and in the operator's password manager,
nowhere else. Only a run in which restic read every file tags its snapshot
`complete`; kept are 14 daily and 8 weekly complete snapshots, and restores
take only complete ones. A metadata check runs on Sundays. The bucket has a quota (`hosts/history/ports.nix`, `backup.quota`)
so the history can never fill black's disk (96 % full on 2026-12-15); a run
over the quota fails, and the freshness check below shows it. It is well
below what the 120 GB disk can hold, and fills sooner once the planned
sources ship here ("Size and cost"). Raise the
quota by commit as black frees space (the bare-metal move frees black's
June data; june repository, `.plans/2026-12-16-ionos-bare-metal-host.md`).
If black cannot hold it at all, black's Hetzner Storage Box
(`hosts/black/storage-box.nix`) takes a restic repository over SFTP with a
one-line change of the repository; that is a decision, not done.

`history-restic` on the host runs restic against this repository with the
key and password files (`snapshots`, `stats`, `check`, `restore`). Check:

```sh
ssh root@history 'systemctl list-timers history-backup; systemctl status history-backup --no-pager | tail -20; history-restic snapshots --tag complete --latest 3'
curl -s http://history.takaya-buri.ts.net:8427/api/v1/query --data-urlencode \
  'query=time() - last_over_time(history_backup_last_success_timestamp_seconds[30d])' \
  | jq '.data.result[] | [.metric.store, .value[1]]'
curl -s http://history.takaya-buri.ts.net:8427/api/v1/query --data-urlencode \
  'query=last_over_time(history_backup_repository_bytes[2d])' | jq '.data.result[0].value[1]'
```

Both stores must be listed, each under 90,000 seconds. A missing store has
not finished a backup in 30 days. The repository size must stay well below
the quota.

## Restore

On a fresh or repaired host, with the stores stopped, the ready marker
absent (black's shippers keep buffering and no nightly backup runs) and
the key and password in place ("Install", step 8). Tested on 2026-12-16
against a local repository with the pinned VictoriaMetrics, VictoriaLogs
and restic: both stores started on the restored directories and answered
with every series and log line; not yet against Garage.

Both stores run as a dynamic user. systemd hands a state directory to that
user recursively only when the directory's owner is wrong, so the restore
ends with root owning the stores and starts them again.

```bash
ssh root@history
set -euo pipefail   # a failed restore must not start an empty store
systemctl stop victoriametrics victorialogs
rm -f /var/lib/private/.history-ready
# The newest snapshot restic read in full; both stores from that one.
id=$(history-restic snapshots --json --host history --tag complete --latest 1 | jq -er '.[-1].short_id')
history-restic snapshots "$id"
# Only into empty store directories: a repair moves the broken ones away
# first (or deletes them, if the disk has no room for both and the latest
# snapshot is recent).
for store in victoriametrics victorialogs; do
  d=/var/lib/private/$store
  [ ! -e "$d" ] || [ -z "$(ls -A "$d")" ] || { echo "$d is not empty: stop"; exit 1; }
done
# The snapshot holds both stores under the backup's fixed path.
history-restic restore "$id:/run/history-backup/stage/victoriametrics" \
  --target /var/lib/private/victoriametrics
history-restic restore "$id:/run/history-backup/stage/victorialogs" \
  --target /var/lib/private/victorialogs
chown -R root:root /var/lib/private/victoriametrics /var/lib/private/victorialogs
touch /var/lib/private/.history-ready
systemctl start victoriametrics victorialogs vmauth-query
```

A single day of logs: restore only
`<id>:/run/history-backup/stage/victorialogs/partitions/<YYYYMMDD>` into
a stopped VictoriaLogs' `partitions/<YYYYMMDD>`.

Without the password from the password manager, the repository cannot be
read by anyone, MODUS included.
