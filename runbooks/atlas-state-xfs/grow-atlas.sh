#!/usr/bin/env bash
# On atlas, after grow-black.sh: grow the partition and XFS online.
set -euo pipefail
export PATH=$(cat /root/migrate/path):$PATH
DISK=/dev/disk/by-id/virtio-agents-state-xfs
sgdisk -e $DISK                      # move the backup GPT to the new end
sgdisk -d1 -n1:0:0 -t1:8300 -c1:disk-state-agents-state-xfs $DISK   # same start sector
partx -u $DISK
M=$(findmnt -n -o TARGET /dev/disk/by-partlabel/disk-state-agents-state-xfs)
xfs_growfs "$M"; df -h "$M"
