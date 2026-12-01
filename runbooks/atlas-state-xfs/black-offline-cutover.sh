#!/usr/bin/env bash
# Offline cutover on black (what ran on 2026-12-01): with atlas shut off and
# both images loop-mounted (old ext4 at /mnt/atlas-old, new XFS at
# /mnt/atlas-new): final sync, make the prebuilt XFS system atlas's default
# boot entry, detach the old state disk, add the iothread and discard='ignore'.
# Starts atlas only with START=1. Aborts (atlas stays off) on any failure.
set -euo pipefail
export PATH=/run/current-system/sw/bin
log(){ echo "$(date +%T) $*"; }
I=/var/lib/libvirt/images
[ "$(virsh domstate atlas)" = "shut off" ]
log "final sync"
set +e; rsync -aHAX --numeric-ids --inplace --delete --stats --filter="merge /root/migrate-excludes" /mnt/atlas-old/ /mnt/atlas-new/ | tail -16; rc=${PIPESTATUS[0]}; set -e
[ $rc -eq 0 ] || [ $rc -eq 24 ] || { log "final sync rc=$rc"; exit 1; }
log "verify (checksum dry run of secrets/configs)"
n=$(rsync -naHAXc --numeric-ids --delete --filter="merge /root/migrate-excludes" --itemize-changes /mnt/atlas-old/secrets /mnt/atlas-old/tailscale /mnt/atlas-old/ts-t3code /mnt/atlas-new/ | grep -vc "^\.d" || true); log "secret/tailscale diffs: $n"; [ "$n" = 0 ]
sync; umount /mnt/atlas-old /mnt/atlas-new
for f in atlas-state.raw atlas-state-xfs.raw; do for l in $(losetup -j $I/$f | cut -d: -f1); do losetup -d $l; done; done
log "set boot generation"
R=$(losetup -f --show -P $I/atlas-root.raw); mkdir -p /mnt/atlas-root; mount -t ext4 ${R}p2 /mnt/atlas-root
trap "umount /mnt/atlas-root 2>/dev/null; losetup -d $R 2>/dev/null" EXIT
SYS=$(readlink /mnt/atlas-root/root/migrate/system); log "system $SYS"
# $SYS/etc is an absolute store symlink, so resolve it inside the root image.
nixos-enter --root /mnt/atlas-root -- /bin/sh -c "grep -q by-partlabel/disk-state-agents-state-xfs $SYS/etc/fstab" || { log "new system fstab lacks the xfs disk"; exit 1; }
nixos-enter --root /mnt/atlas-root -- /bin/sh -c "nix-env -p /nix/var/nix/profiles/system --set $SYS && NIXOS_INSTALL_BOOTLOADER=0 $SYS/bin/switch-to-configuration boot"
readlink -f /mnt/atlas-root/nix/var/nix/profiles/system | grep -q "${SYS#/nix/store/}"
grep -q "$SYS" /mnt/atlas-root/boot/grub/grub.cfg
awk "/^menuentry/{n++} n==1" /mnt/atlas-root/boot/grub/grub.cfg | grep -q "$SYS" || { log "default grub entry is not the new system"; exit 1; }
log "grub default = new system"
sync; umount /mnt/atlas-root; losetup -d $R; trap - EXIT
log "domain: detach old state disk, iothread, discard=ignore"
virsh dumpxml --inactive atlas > /root/atlas-domain-before-cutover.xml
old=$(virsh domblklist atlas --details | awk "/atlas-state.raw/{print \$3}"); virsh detach-disk atlas $old --config
virsh dumpxml --inactive atlas > /run/atlas-cutover.xml
grep -q "<iothreads>" /run/atlas-cutover.xml || sed -i "s|<vcpu |<iothreads>1</iothreads>\n  <vcpu |" /run/atlas-cutover.xml
sed -i "s|<driver name=.qemu. type=.raw. cache=.none. io=.native. discard=.unmap./>|<driver name=\x27qemu\x27 type=\x27raw\x27 cache=\x27none\x27 io=\x27native\x27 discard=\x27ignore\x27 iothread=\x271\x27/>|" /run/atlas-cutover.xml
virsh define /run/atlas-cutover.xml
virsh dumpxml --inactive atlas | grep -E "iothread|source file|serial"
[ "${START:-0}" = 1 ] || { log "prepared; atlas NOT started (START=1 to start)"; exit 0; }
log "starting atlas"; virsh start atlas
