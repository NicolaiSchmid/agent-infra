# History host (IONOS Cloud)

`history` keeps black's metrics (VictoriaMetrics) and logs (VictoriaLogs)
indefinitely, for agents to query over the tailnet
(`runbooks/observability.md`). Decided by Nicolai Schmid: full history of
all metrics and logs, not on black, read only by agents (2026-12-15), on an
IONOS Cloud Cube (2026-12-16): IONOS Cloud GmbH is already a subprocessor
and bound to § 203 StGB for its IaaS products.

| Part | Where |
|---|---|
| IONOS resources (Cube, data volume, network, backup bucket and writer) | june repository, `infra/cloud/observability/ionos` (OpenTofu; apply steps in its `docs/infrastructure/observability-history-host.md`) |
| NixOS | `hosts/history/` here, installed with nixos-anywhere like black |
| Shipping from black | `hosts/black/history-shipping.nix` |
| Ports, tailnet name, OS disk, backup target | `hosts/history/ports.nix` |

## Size and cost

Basic Cube S (2 vCPU, 4 GB, 120 GB NVMe for the OS) in `de/txl` (Berlin),
with the history on a separate 128 GB Balanced block storage volume. IONOS
Cloud GmbH price list v2026-12-01, net per 30 days:

| Item | Per 30 days |
|---|---|
| Basic Cube S (0.013 EUR/h) | 9.36 EUR |
| Data volume, Balanced, 128 GB (0.07 EUR/GB) | 8.96 EUR |
| Public IPv4 | the Cube's DHCP address, none reserved (a reserved one is 5.00 EUR) |
| Object Storage backups (0.007 EUR/GB) | under 0.50 EUR at first, about 3 EUR after a year |
| Traffic (to the bucket in the same site: local; outbound up to 2 TB free) | 0 |
| **Total** | **about 19 EUR, about 21 EUR after a year** |

Why this size: VictoriaMetrics needs about 1 KB of memory per active series
and VictoriaLogs little, so 30,000 series and a year of logs fit in under
1 GB; the rest is headroom for agents' year-long range queries. Cube XS
(2 GB) is too tight for those; Basic Cube M (4 vCPU, 8 GB, 17.28 EUR) is the
next step. A Cube's template is fixed once created: a larger one is a new
Cube that takes over the data volume ("Replace the Cube"). Disk growth: about
60 GB of metrics and 10 to 20 GB of logs a year, so 128 GB lasts more than a
year. Grow it before 80 % ("Grow the data disk").

Disks are not encrypted inside the VM: IONOS encrypts its NVMe and block
storage at rest, and its § 203 commitment is the legal basis.

## Install

Nicolai's steps, in order. Nothing here has been applied.

1. **IONOS resources.** Apply the june repository's
   `infra/cloud/observability/ionos` (its `docs/infrastructure/observability-history-host.md`,
   "Apply"). Note the `public_ip` output. The Cube boots Ubuntu with the
   admin key for the user `root`.
2. **Tailnet policy.** In the Tailscale admin console, add the tag and the
   rules (fill in the tailnet addresses):

   ```jsonc
   "tagOwners": { "tag:history": ["autogroup:admin"] },
   "hosts": {
     "atlas": "100.x.y.z",
     "black": "100.x.y.z",
     "nicolai-mac": "100.x.y.z"
   },
   "grants": [
     // Agents read through the query port, black writes to the stores.
     { "src": ["atlas", "nicolai-mac"], "dst": ["tag:history"], "ip": ["tcp:8427"] },
     { "src": ["black"], "dst": ["tag:history"], "ip": ["tcp:8428", "tcp:9428"] },
     // Administration (Tailscale SSH needs the network grant too).
     { "src": ["autogroup:admin"], "dst": ["tag:history"], "ip": ["tcp:22"] }
   ],
   "ssh": [
     { "action": "accept", "src": ["autogroup:admin"], "dst": ["tag:history"], "users": ["root"] }
   ]
   ```

   If the policy still has an allow-all rule, `tag:history` is reachable by
   every device until that rule is narrowed. The host itself needs no
   outgoing tailnet access.
3. **Auth key.** Create a one-off, pre-authorized auth key with the tag
   `tag:history` (Settings → Keys). It goes onto the host's disk at
   install, never into a file of the repository or the shell history.
4. **Disks.** In the Ubuntu image, the 120 GB NVMe volume is the OS disk and
   the 128 GB volume the history's. Check that the OS disk is
   `osDisk` in `hosts/history/ports.nix` (`/dev/vda` by default); if not,
   change `osDisk` in a commit and install that revision:

   ```sh
   ssh root@<public_ip> 'lsblk -dno NAME,SIZE,TYPE; findmnt -no SOURCE /'
   ```

5. **Format the history volume**, once, and only if it is empty (the script
   stops on anything else; on a replacement Cube it finds `history-data`
   and stops, which is right: skip this step then):

   ```sh
   ssh root@<public_ip> 'set -eu
     os=/dev/vda                     # osDisk from ports.nix
     d=/dev/vdb                      # the 128 GB volume from step 4
     [ "$d" != "$os" ] || { echo "data volume is the OS disk: stop"; exit 1; }
     # blkid -p exits 2 when it finds nothing: anything else (a file system,
     # a partition table, a read error) stops here.
     rc=0; blkid -p "$d" >/dev/null 2>&1 || rc=$?
     [ "$rc" -eq 2 ] || { echo "data volume not empty or unreadable (blkid $rc): stop"; exit 1; }
     [ "$(lsblk -nro NAME "$d" | wc -l)" -eq 1 ] || { echo "data volume has partitions: stop"; exit 1; }
     parted -s "$d" mklabel gpt mkpart history-data ext4 0% 100%
     udevadm settle
     mkfs.ext4 -L history-data "${d}1"'
   ```

   Before every install, also on a replacement Cube, prove where the
   history is: the `history-data` partition must be found, on a disk other
   than `osDisk`, which nixos-anywhere formats. Anything else stops:

   ```sh
   ssh root@<public_ip> 'set -eu; os=/dev/vda
     h=$(blkid -L history-data) || { echo "history-data not found: stop"; exit 1; }
     parent=/dev/$(lsblk -no pkname "$h")
     [ "$parent" != "$os" ] || { echo "history on the OS disk: stop"; exit 1; }
     echo "history on $parent, OS disk $os: ok"'
   ```

6. **NixOS and the tailnet.** From Atlas, at the agent-infra revision to
   install. The auth key goes into a private temporary directory that
   nixos-anywhere copies onto the new system, and is read without echo:

   ```sh
   keydir=$(mktemp -d) && chmod 700 "$keydir"
   install -d -m 700 "$keydir/var/lib/tailscale-authkey"
   read -rs key && printf '%s' "$key" > "$keydir/var/lib/tailscale-authkey/key" && unset key
   chmod 600 "$keydir/var/lib/tailscale-authkey/key"
   nix run github:nix-community/nixos-anywhere -- \
     --flake github:NicolaiSchmid/agent-infra/<rev>#history \
     --extra-files "$keydir" \
     --target-host root@<public_ip>
   rm -rf "$keydir"
   ```

   After the reboot the host joins the tailnet as `history` with
   `tag:history`, and its public interface accepts nothing. Then, over the
   tailnet, remove the spent key: `ssh root@history 'rm -rf /var/lib/tailscale-authkey'`.
   If it does not appear on the tailnet: the remote console of the Data
   Center Designer shows the boot.
7. **Backup key.** From the june stack's directory, straight into the host,
   never onto the screen:

   ```sh
   { printf 'AWS_ACCESS_KEY_ID=%s\n' "$(tofu output -raw backup_access_key)"
     printf 'AWS_SECRET_ACCESS_KEY=%s\n' "$(tofu output -raw backup_secret_key)"
   } | ssh root@history 'umask 077; mkdir -p /var/lib/private/.history-backup && cat > /var/lib/private/.history-backup/s3.env'
   ```

8. **Open the stores.** They start only once the data volume carries the
   ready marker, so an empty or half-restored disk never takes writes or
   overwrites a backup. On a first install (an empty volume):

   ```sh
   ssh root@history 'touch /var/lib/private/.history-ready && systemctl start victoriametrics victorialogs vmauth-query'
   ```

   On a replacement Cube with the existing volume the marker and the backup
   key are already there. After a restore onto a new volume: "Restore" below.
9. **Switch black** to the same agent-infra revision, which starts the
   shippers (`runbooks/black-metrics.md`, "Deploy"):

   ```sh
   ssh root@black "nixos-rebuild switch --flake github:NicolaiSchmid/agent-infra/<rev>#black"
   ```

10. **Verify** (`runbooks/observability.md`): `up` has the black series, a
   LogsQL query for `_time:5m {source="journald"}` returns lines, the
   delivery counters rise, and after the first night both backups report.

**Replace the Cube** (a larger template, a broken OS): the data volume
stays and moves to the new Cube. Not rehearsed; in the Data Center
Designer: create the new Cube from the stack's settings, detach the data
volume from the old Cube and attach it to the new one, delete the old Cube,
then bring the june stack's state in line (`tofu state rm` and `tofu
import` of the Cube and the volume) and check that a plan shows no changes.
The volume is protected against destroy, so a plan never deletes it. Then
"Install" steps 4, 6 and 10, skipping the formatting in step 5: the volume
keeps the ready marker and the backup key, and the install mounts it as it
is.

Later changes to the host:

```sh
nixos-rebuild switch --flake github:NicolaiSchmid/agent-infra/<rev>#history \
  --target-host root@history --build-host localhost
```

Build on Atlas, not on the 4 GB host.

## Backups

Nightly, `hosts/history/backup.nix`, into the contract-owned bucket
`modus-history-backups` in IONOS Cloud Object Storage `eu-central-3`
(Berlin, the Cube's site), with a key that reaches only that bucket:

| Store | When (UTC) | Where in the bucket |
|---|---|---|
| VictoriaMetrics | 02:30 | `victoriametrics/latest` (incremental), once a week also `victoriametrics/weekly/<ISO week>` (8 kept) |
| VictoriaLogs | 03:30 | `victorialogs/partitions/<YYYYMMDD>/<generation>`, named by `victorialogs/complete/<YYYYMMDD>`; newest first, each day partition that changed since the last good run |

Overwritten and deleted objects stay recoverable for 14 days (versioning).
Check:

```sh
ssh root@history 'systemctl list-timers "history-backup-*"; systemctl status history-backup-victoriametrics history-backup-victorialogs --no-pager | tail -20'
curl -s http://history.takaya-buri.ts.net:8427/api/v1/query --data-urlencode \
  'query=time() - last_over_time(history_backup_last_success_timestamp_seconds[30d])' \
  | jq '.data.result[] | [.metric.store, .value[1]]'
```

Both stores must be listed, each under 90,000 seconds. A missing store has
not finished a backup in 30 days.

## Restore

On a new or repaired host, with the stores' data directories empty and the
backup key in place (`/var/lib/private/.history-backup/s3.env`, "Install",
step 7).

Restore onto a disk **without** the ready marker (a new data disk, or
remove it first with `rm /var/lib/private/.history-ready` and stop both
stores): without it the stores stay down, black's shippers keep buffering
(2 GiB each), and no nightly backup overwrites the copy being restored.
Create the marker and start the stores only when both restores are done
and checked.

Both stores run as a dynamic user. systemd hands a state directory to that
user recursively only when the directory's owner is wrong, so every restore
ends with root owning the store and starts it again.

VictoriaMetrics (from `latest`, or a weekly copy):

```bash
ssh root@history
set -euo pipefail   # a failed restore must not start an empty store
systemctl stop victoriametrics
set -a; . /var/lib/private/.history-backup/s3.env; set +a
export AWS_REGION=eu-central-3
vmrestore -src=s3://modus-history-backups/victoriametrics/latest \
  -customS3Endpoint=https://s3.eu-central-3.ionoscloud.com \
  -storageDataPath=/var/lib/private/victoriametrics
chown -R root:root /var/lib/private/victoriametrics
```

VictoriaLogs, all partitions on a new host, or the days to repair on an
existing one:

```bash
set -euo pipefail
set -a; . /var/lib/private/.history-backup/s3.env; set +a
export RCLONE_S3_PROVIDER=IONOS RCLONE_S3_ENDPOINT=https://s3.eu-central-3.ionoscloud.com \
  RCLONE_S3_REGION=eu-central-3 RCLONE_S3_ENV_AUTH=true RCLONE_CONFIG=/dev/null
# complete/<day> names the generation of that day to restore.
days=$(rclone lsf :s3:modus-history-backups/victorialogs/complete/)
[ -n "$days" ] || { echo "no partitions in the backup"; exit 1; }
systemctl stop victorialogs        # must succeed (stopping a stopped unit does)
if systemctl is-active --quiet victorialogs; then echo "victorialogs still running: stop"; exit 1; fi
for day in $days; do   # or only the days to repair
  gen=$(rclone cat ":s3:modus-history-backups/victorialogs/complete/$day")
  [[ "$gen" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || { echo "$day: bad generation '$gen': stop"; exit 1; }
  # A missing prefix would list as empty and sync would delete the local
  # partition: the generation must hold its metadata.
  files=$(rclone lsf -R ":s3:modus-history-backups/victorialogs/partitions/$day/$gen/")
  grep -q 'parts.json$' <<<"$files" || { echo "$day: generation $gen is missing or empty: stop"; exit 1; }
  rclone sync ":s3:modus-history-backups/victorialogs/partitions/$day/$gen" "/var/lib/private/victorialogs/partitions/$day"
done
chown -R root:root /var/lib/private/victorialogs
```

Then, with both restored:

```sh
touch /var/lib/private/.history-ready
systemctl start victoriametrics victorialogs
```

With `set -euo pipefail` (bash), a failed listing or transfer stops before VictoriaLogs
starts again; fix the cause and run it again (rclone skips what is there).

## Grow the data disk

1. Raise `data_volume_gb` in the june stack and apply. IONOS grows a block
   storage volume while it is attached (never shrinks it).
2. On the host, grow the partition and the file system, online:

   ```sh
   ssh root@history
   part=$(readlink -f /dev/disk/by-label/history-data)
   disk=/dev/$(lsblk -no pkname "$part")
   growpart "$disk" 1
   resize2fs "$part"
   df -h /var/lib/private
   ```
