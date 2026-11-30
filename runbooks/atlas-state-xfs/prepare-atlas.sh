#!/usr/bin/env bash
# On atlas: partition + format the new disk (GPT partlabel
# disk-state-agents-state-xfs, as disko would) and mount it at /mnt/state-new.
set -euo pipefail
export PATH=$(cat /root/migrate/path):$PATH
DISK=/dev/disk/by-id/virtio-agents-state-xfs
PART=/dev/disk/by-partlabel/disk-state-agents-state-xfs
[ -b $DISK ] || { echo "no $DISK (run prepare-black.sh on black)"; exit 1; }
[ -z "$(wipefs -n $DISK)" ] || { echo "$DISK is not empty, refusing"; exit 1; }
sgdisk -n1:0:0 -t1:8300 -c1:disk-state-agents-state-xfs $DISK
udevadm settle; sleep 1
mkfs.xfs -q $PART
mkdir -p /mnt/state-new
mount $PART /mnt/state-new
xfs_info /mnt/state-new | head -3; df -h /mnt/state-new
