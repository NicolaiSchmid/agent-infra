#!/usr/bin/env bash
# On black: grow the new state image while atlas runs. Then on atlas:
#   sudo bash /root/migrate/grow-atlas.sh
set -euo pipefail
IMG=/var/lib/libvirt/images/atlas-state-xfs.raw
SIZE=${1:?usage: grow-black.sh NEWSIZE (e.g. 750G)}
qemu-img resize -f raw $IMG "$SIZE"
virsh blockresize atlas $IMG "$SIZE"
df -h /
