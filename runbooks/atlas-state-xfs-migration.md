# Atlas state disk: ext4 → XFS (2026-12)

Moves `/srv/agents-state` from the ext4 disk (`atlas-state.raw`, vdb) to a new
XFS disk (`atlas-state-xfs.raw`, serial `agents-state-xfs`, partlabel
`disk-state-agents-state-xfs`). A filesystem can't be converted in place, so this
is a file-level copy: a live pre-copy while atlas keeps working, then a short stop
for the final pass. The scripts are in [atlas-state-xfs/](atlas-state-xfs/); on
atlas they live in `/root/migrate/`.

Why XFS: reflinks (pnpm `clone` imports, cheap `cp --reflink`), no fixed inode
table (the ext4 disk had 25M of 48.5M inodes in use), and no ext4 ordered-mode
fsync coupling between agents' bulk writes and t3code's SQLite.

## What is copied

Everything except what can be rebuilt (`excludes`): `node_modules`, `.next`,
`.turbo`, the pnpm and bun package stores, `~/.npm`, `~/.cache` (except
`tesseract-ocr`), `tmp/`, and `hermes/` (archived, PR #120). `preinstall.sh`
reinstalls `node_modules` on the new disk for every pnpm checkout that has them on
the old one, before the switch.

## Space

Black has ~100G free while both images exist. The new image is created sparse and
**small** (only as large as black can hold); if it fills, atlas sees ENOSPC on
the new disk and the VM keeps running. After the switch, the old image is deleted
and the new one grown to `atlasStateSize` (750G) online.

## Steps

Prep (no downtime):

1. black: `bash prepare-black.sh <size>` — creates and hot-attaches the image as vdd
   (`--live --config`).
2. atlas: `sudo bash /root/migrate/prepare-atlas.sh` — GPT + XFS, mounted at
   `/mnt/state-new`.
3. atlas: pre-copy, repeatable, throttled, stopped by the watchdog if t3code stalls:
   `sudo systemd-run --unit=migrate-presync -p IOSchedulingClass=idle -p Nice=10 -p CPUWeight=20 --setenv=PATH=/run/current-system/sw/bin bash /root/migrate/presync.sh`
   and `sudo systemd-run --unit=migrate-presync-watchdog --setenv=PATH=/run/current-system/sw/bin bash /root/migrate/watchdog.sh migrate-presync.service`.
4. atlas: `preinstall.sh` the same way (unit `migrate-preinstall`).
5. Prebuild the system from this branch:
   `sudo nix build -o /root/migrate/system github:NicolaiSchmid/agent-infra/<sha>#nixosConfigurations.atlas.config.system.build.toplevel`
6. `sudo DRY=1 bash /root/migrate/cutover.sh` → `cutover.log` says `preflight ok`.

Go (~10 min, Tailscale to atlas drops while it runs):

```bash
ssh atlas 'sudo systemd-run --unit=migrate-cutover --setenv=PATH=/run/current-system/sw/bin bash /root/migrate/cutover.sh'
# reconnect after a few minutes, then:
ssh atlas 'sudo tail -20 /root/migrate/cutover.log'
```

`cutover.sh`: live catch-up pass → stop every unit that requires the mount, the
timers, containers with mounts on the disk, nicolai's sessions and tailscaled →
kill leftovers → final rsync → unmount → set the system profile to the prebuilt
system and `switch-to-configuration switch` (its fstab mounts the XFS disk) →
start everything again. Any failure rolls back to the old disk and the old system
generation. Afterwards the old disk is mounted read-only at `/mnt/state-old`.

After (no downtime):

1. Merge this PR (the deployed atlas system is already this branch), then deploy
   black (`atlasState` → the new image; `vm-reclaim` follows it). Do **not**
   deploy black before `atlas-state-xfs.raw` exists: the domain service would
   `falloc` a fresh 750G image.
2. When nothing is missing: `umount /mnt/state-old`, `virsh detach-disk atlas vdb
   --live --config`, delete `atlas-state.raw` on black.
3. `grow-black.sh 750G` on black, `grow-atlas.sh` on atlas.
4. ~~At the next planned restart: one QEMU iothread per disk~~ done at the
   cutover; `libvirt.nix` now enforces `<iothreads>1</iothreads>`,
   `iothread='1'` and `discard='ignore'` on every re-define.

## How it actually ran (2026-12-01)

The live pre-copy above was abandoned for a single offline window: atlas shut
off, both images loop-mounted on black, everything copied there, one boot.

1. Copy on black (atlas off): `rsync -aHAX --numeric-ids --inplace --delete
   --filter="merge excludes"` from `/mnt/atlas-old` to `/mnt/atlas-new`;
   worktrees seeded by reflink from a sibling checkout (`seed-worktrees.sh`).
   Black's free space was the limit: the copy paused below a floor while
   `black-offline-reclaim.sh` repacked the old image.
2. `black-offline-cutover.sh`: final sync (9.4M files, 188 changed), checksum
   check of secrets/Tailscale state (0 diffs), `switch-to-configuration boot`
   of the prebuilt system inside the root image, old disk detached, iothread +
   `discard='ignore'`. Atlas started separately (`START=1` does both).
3. T3 upgrade staged with `stage-t3-upgrade.sh` while t3code was down; the
   protocol-3 launcher backed up the DB, ran the trial and committed
   0.1.14-nightly.20261130.5492 on first start.

Lessons:

- The `-p node_modules/` rule also stripped `t3code/runtime/versions/*/node_modules`
  and `~/.npm-global` → t3code died with `MODULE_NOT_FOUND` and the upgrade rolled
  back. Restored from the Nix store `t3-runtime-*` paths; `excludes` now keeps
  both.
- Repacking stops paying once `compsize` shows Disk Usage == Referenced. To free
  black, `black-strip-old-image.sh` deleted the perishables (node_modules, caches,
  stores) from the old image and fstrimmed it: black went from 12G to 107G free,
  and the old image is still a rollback for everything that was copied.
- Worktrees came over without `node_modules`; agents reinstall on next use.

Left: delete `atlas-state.raw` once the XFS disk has proven itself, then grow the
XFS image (`grow-black.sh 750G`, `grow-atlas.sh`).
