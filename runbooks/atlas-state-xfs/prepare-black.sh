#!/usr/bin/env bash
# On black: create the new state image (sparse, NOCOW) and hot-attach it to the
# running atlas, persistently (--config) as vdd with serial agents-state-xfs.
# The image starts small on purpose: it can never grow past what black has
# free. A full disk then shows up inside atlas as ENOSPC, not as a paused VM.
# Grow it later with grow-black.sh.
set -euo pipefail
IMG=/var/lib/libvirt/images/atlas-state-xfs.raw
SIZE=${1:?usage: prepare-black.sh SIZE (e.g. 150G)}
[ -e $IMG ] && { echo "$IMG exists"; exit 1; }
qemu-img create -f raw $IMG "$SIZE"
lsattr $IMG | grep -q '^[^ ]*C' || { echo "not NOCOW"; rm $IMG; exit 1; }
cat > /run/atlas-state-xfs.xml <<XML
<disk type='file' device='disk'>
  <driver name='qemu' type='raw' cache='none' io='native' discard='unmap'/>
  <source file='$IMG'/>
  <target dev='vdd' bus='virtio'/>
  <serial>agents-state-xfs</serial>
</disk>
XML
virsh attach-device atlas /run/atlas-state-xfs.xml --live --config
virsh domblklist atlas
