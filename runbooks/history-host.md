# History host (Azure)

`history` keeps black's metrics (VictoriaMetrics) and logs (VictoriaLogs)
indefinitely, for agents to query over the tailnet
(`runbooks/observability.md`). Decided by Nicolai Schmid on 2026-12-15: full
history of all metrics and logs, on a rented Azure VM, not on black, read
only by agents.

| Part | Where |
|---|---|
| Azure resources (VM, disks, network, backup storage) | june repository, `infra/cloud/observability/azure` (OpenTofu) |
| NixOS | `hosts/history/` here, installed with nixos-anywhere like black |
| Shipping from black | `hosts/black/history-shipping.nix` |
| Ports, tailnet name, backup account | `hosts/history/ports.nix` |

## Size and cost

Standard_B2als_v2 (2 vCPU burstable, 4 GiB, no temporary disk) in
`germanywestcentral`. List prices on 2026-12-15 (Azure retail prices API,
USD, pay as you go):

| Item | Per month |
|---|---|
| VM Standard_B2als_v2 (USD 0.0432/h) | 31.54 |
| OS disk, Standard SSD E4, 32 GiB | 2.40 |
| Data disk, Standard SSD E10, 128 GiB | 9.60 |
| Disk transactions (USD 0.002 per 10,000, est. 10 to 30 IOPS) | 5 to 16 |
| Static public IPv4 (USD 0.005/h) | 3.65 |
| Blob backups, hot LRS (latest plus 8 weekly copies) | under 1, about 3 after a year |
| **Total** | **about 53 to 63** |

A one-year reserved instance takes the VM to roughly USD 20. Why this size:
VictoriaMetrics needs about 1 KB of memory per active series and
VictoriaLogs little, so 30,000 series and a year of logs fit in under 1 GiB;
the rest is headroom for agents' year-long range queries. The 1 GiB
B2ats_v2 (USD 7.88) would run out of memory on those. Sweden Central is about
10 % cheaper; the default stays in Germany for § 203 clients and can be
changed with the stack's `location` variable before the first apply.

Disk growth, from the expected series count (`runbooks/black-metrics.md`)
at about 1 byte per sample after compression: 2,000 samples per second,
about 170 MB a day, 60 GB a year; logs add an estimated 20 to 50 MB a day.
128 GiB lasts about a year. Grow it before 80 % (below).

## Install

Nicolai's steps, in order. Nothing here has been applied.

1. **Azure resources.** In the june repository, `nix develop ./infra#cloud`,
   then in a private copy of `infra/cloud/observability/azure` (its
   `docs/infrastructure/observability-history-host.md` has the commands):
   register the providers, fill `terraform.tfvars` from the example with
   the admin key and the egress address of the installing machine
   (`curl -s ifconfig.me` on Atlas), `tofu init`, `tofu plan`, `tofu apply`.
   Note the `public_ip` output.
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
   `tag:history` (Settings → Keys).
4. **Disks.** In the Ubuntu install image (Azure's udev rules name the
   disks there), check that the OS disk `/dev/disk/azure/root` resolves to
   the same device as the VMBus path in `hosts/history/disko.nix`
   (controller `f8b3781a…`, lun 0), and that the data disk is
   `/dev/disk/azure/scsi1/lun0`. Then format the data disk, once,
   and only if it is empty (the script stops on anything else):

   ```sh
   ssh install@<public_ip> 'readlink -f /dev/disk/azure/root /dev/disk/by-path/acpi-VMBUS:00-vmbus-f8b3781a1e824818a1c363d806ec15bb-lun-0; ls -l /dev/disk/azure/scsi1/; lsblk -f'
   ssh install@<public_ip> 'set -eu
     d=/dev/disk/azure/scsi1/lun0
     # blkid -p exits 2 when it finds nothing: anything else (a file system,
     # a partition table, a read error) stops here.
     rc=0; sudo blkid -p "$d" >/dev/null 2>&1 || rc=$?
     [ "$rc" -eq 2 ] || { echo "data disk not empty or unreadable (blkid $rc): stop"; exit 1; }
     [ "$(lsblk -nro NAME "$d" | wc -l)" -eq 1 ] || { echo "data disk has partitions: stop"; exit 1; }
     sudo parted -s "$d" mklabel gpt mkpart history-data ext4 0% 100%
     sudo udevadm settle
     sudo mkfs.ext4 -L history-data "${d}-part1"'
   ```

   nixos-anywhere formats only the OS disk; the data disk is mounted by its
   label `history-data` and never formatted by an install.
5. **NixOS.** From Atlas, at the agent-infra revision to install:

   ```sh
   nix run github:nix-community/nixos-anywhere -- \
     --flake github:NicolaiSchmid/agent-infra/<rev>#history \
     --target-host install@<public_ip>
   ```

   The Ubuntu image's `install` user has passwordless sudo, which
   nixos-anywhere uses. After the reboot, root logs in with the admin key
   (`ssh -i ~/.ssh/agent/black_admin root@<public_ip>`).
6. **Join the tailnet**, without the key appearing in shell history or the
   process list:

   ```sh
   read -rs key && printf '%s' "$key" | ssh -i ~/.ssh/agent/black_admin root@<public_ip> \
     'umask 077; cat > /run/ts-key; tailscale up --auth-key=file:/run/ts-key --ssh --hostname=history --advertise-tags=tag:history; rm /run/ts-key'
   ```

7. **Open the stores.** They start only once the data disk carries the
   ready marker, so an empty or half-restored disk never takes writes or
   overwrites a backup. On a first install (an empty disk):

   ```sh
   ssh -i ~/.ssh/agent/black_admin root@<public_ip> \
     'touch /var/lib/private/.history-ready && systemctl start victoriametrics victorialogs vmauth-query'
   ```

   On a replacement VM with the existing data disk the marker is already
   there. After a restore onto a new disk: "Restore" below.
8. **Close SSH.** Set `install_ssh_source_cidrs = []` in the stack's
   variables and apply again. From now on the host is reached only over the
   tailnet (`ssh root@history`).
9. **Switch black** to the same agent-infra revision, which starts the
   shippers (`runbooks/black-metrics.md`, "Deploy"):

   ```sh
   ssh root@black "nixos-rebuild switch --flake github:NicolaiSchmid/agent-infra/<rev>#black"
   ```

10. **Verify** (`runbooks/observability.md`): `up` has the black series, a
   LogsQL query for `_time:5m {source="journald"}` returns lines, and the
   delivery counters rise.

**Replacing the VM** (a broken OS, a new size that needs a new VM): the data
disk stays (the stack detaches it and protects it from destroy). Apply the
stack with the new VM, then run steps 4 to 8, skipping the formatting in
step 4: `blkid` shows the existing `history-data` file system, and the
install mounts it as it is. The new VM has a new managed identity; the
stack's role assignment follows it.

Later changes to the host:

```sh
nixos-rebuild switch --flake github:NicolaiSchmid/agent-infra/<rev>#history \
  --target-host root@history --build-host localhost
```

Build on Atlas, not on the 4 GiB host.

## Backups

Nightly, `hosts/history/backup.nix`, into the container `history-backups`
of the storage account `modushistorybackup` (same region), as the VM's
managed identity:

| Store | When (UTC) | Where in the container |
|---|---|---|
| VictoriaMetrics | 02:30 | `victoriametrics/latest` (incremental), once a week also `victoriametrics/weekly/<ISO week>` (8 kept) |
| VictoriaLogs | 03:30 | `victorialogs/partitions/<YYYYMMDD>/<generation>`, named by `victorialogs/complete/<YYYYMMDD>`; newest first, each day partition that changed since the last good run |

Deleted blobs stay recoverable for 14 days. Check:

```sh
ssh root@history 'systemctl list-timers "history-backup-*"; systemctl status history-backup-victoriametrics history-backup-victorialogs --no-pager | tail -20'
curl -s http://history.takaya-buri.ts.net:8427/api/v1/query --data-urlencode \
  'query=time() - last_over_time(history_backup_last_success_timestamp_seconds[30d])' \
  | jq '.data.result[] | [.metric.store, .value[1]]'
```

Both stores must be listed, each under 90,000 seconds. A missing store has
not finished a backup in 30 days.

## Restore

On a new or repaired host, with the stores' data directories empty. The
managed identity of a replacement VM needs the role assignment first
(apply the stack).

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
export AZURE_STORAGE_ACCOUNT_NAME=modushistorybackup AZURE_USE_DEFAULT_CREDENTIAL=true
vmrestore -src=azblob://history-backups/victoriametrics/latest \
  -storageDataPath=/var/lib/private/victoriametrics
chown -R root:root /var/lib/private/victoriametrics
```

VictoriaLogs, all partitions on a new host, or the days to repair on an
existing one:

```bash
set -euo pipefail
export RCLONE_AZUREBLOB_ACCOUNT=modushistorybackup RCLONE_AZUREBLOB_ENV_AUTH=true RCLONE_CONFIG=/dev/null
# complete/<day> names the generation of that day to restore.
days=$(rclone lsf :azureblob:history-backups/victorialogs/complete/)
[ -n "$days" ] || { echo "no partitions in the backup"; exit 1; }
systemctl stop victorialogs        # must succeed (stopping a stopped unit does)
if systemctl is-active --quiet victorialogs; then echo "victorialogs still running: stop"; exit 1; fi
for day in $days; do   # or only the days to repair
  gen=$(rclone cat ":azureblob:history-backups/victorialogs/complete/$day")
  [[ "$gen" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || { echo "$day: bad generation '$gen': stop"; exit 1; }
  rclone sync ":azureblob:history-backups/victorialogs/partitions/$day/$gen" "/var/lib/private/victorialogs/partitions/$day"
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

1. Raise `data_disk_gb` in the stack and apply. Azure grows a Standard SSD
   while it is attached.
2. On the host, grow the partition and the file system, online:

   ```sh
   ssh root@history
   part=$(readlink -f /dev/disk/by-label/history-data)
   disk=/dev/$(lsblk -no pkname "$part")
   echo 1 > "/sys/class/block/${disk##*/}/device/rescan"
   growpart "$disk" 1
   resize2fs "$part"
   df -h /var/lib/private
   ```
