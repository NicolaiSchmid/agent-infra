{pkgs, ...}: let
  atlasMemoryMiB = 52 * 1024;
  # What atlas boots with; the balloon can grow it back to atlasMemoryMiB
  # (`virsh setmem atlas <KiB> --live`) without a restart. 47 GiB since
  # 2026-11-05, so June production on black can have 8G (convex/
  # deployments.nix) and black keeps its pressure buffer. 43 GiB since
  # 2026-11-19 for June production's 12G; atlas used 10 of 45 GiB then.
  atlasCurrentMemoryMiB = 43 * 1024;
  atlasVCpus = 12;
  atlasRootSize = "120G";
  # 750G, not 1000G: black has 953G of btrfs RAID1, and a guest disk larger
  # than the host can hold meant black filled up first and the VM paused on an
  # I/O error (2026-10-01..25). With both images fully allocated, a full disk
  # shows up inside atlas as ENOSPC and the VM keeps running.
  atlasStateSize = "750G";
  imageDir = "/var/lib/libvirt/images";
  atlasRoot = "${imageDir}/atlas-root.raw";
  # XFS since 2026-12; atlas-state.raw (ext4) is gone. See
  # runbooks/atlas-state-xfs-migration.md.
  atlasState = "${imageDir}/atlas-state-xfs.raw";
  atlasMac = "52:54:00:0c:55:8e";
  atlasIp = "192.168.122.226";
  defaultNetworkXml = pkgs.writeText "libvirt-default-network.xml" ''
    <network>
      <name>default</name>
      <forward mode='nat'/>
      <bridge name='virbr0' stp='on' delay='0'/>
      <ip address='192.168.122.1' netmask='255.255.255.0'>
        <dhcp>
          <range start='192.168.122.2' end='192.168.122.254'/>
          <host mac='${atlasMac}' name='atlas' ip='${atlasIp}'/>
        </dhcp>
      </ip>
    </network>
  '';
  # discard='ignore' (since the XFS cutover, 2026-12-01): guest trims must not
  # punch holes into the NOCOW images. On btrfs that pinned partly used extents
  # (black filled up, 2026-10) and needed vm-reclaim repacks that stalled
  # t3code. One iothread keeps Atlas's disk I/O off the QEMU main loop.
  atlasXml = pkgs.writeText "atlas.xml" ''
    <domain type='kvm'>
      <name>atlas</name>
      <memory unit='MiB'>${toString atlasMemoryMiB}</memory>
      <currentMemory unit='MiB'>${toString atlasCurrentMemoryMiB}</currentMemory>
      <iothreads>1</iothreads>
      <vcpu placement='static'>${toString atlasVCpus}</vcpu>
      <os>
        <type arch='x86_64' machine='pc-q35-8.2'>hvm</type>
        <boot dev='hd'/>
      </os>
      <features>
        <acpi/>
        <apic/>
      </features>
      <cpu mode='host-passthrough' check='none'/>
      <devices>
        <emulator>/run/libvirt/nix-emulators/qemu-system-x86_64</emulator>
        <disk type='file' device='disk'>
          <driver name='qemu' type='raw' cache='none' io='native' discard='ignore' iothread='1'/>
          <source file='${atlasRoot}'/>
          <target dev='vda' bus='virtio'/>
        </disk>
        <disk type='file' device='disk'>
          <driver name='qemu' type='raw' cache='none' io='native' discard='ignore' iothread='1'/>
          <source file='${atlasState}'/>
          <target dev='vdb' bus='virtio'/>
          <serial>agents-state-xfs</serial>
        </disk>
        <interface type='network'>
          <mac address='${atlasMac}'/>
          <source network='default'/>
          <model type='virtio'/>
        </interface>
        <console type='pty'>
          <target type='serial' port='0'/>
        </console>
        <serial type='pty'>
          <target port='0'/>
        </serial>
        <channel type='unix'>
          <target type='virtio' name='org.qemu.guest_agent.0'/>
        </channel>
        <rng model='virtio'>
          <backend model='random'>/dev/urandom</backend>
        </rng>
        <memballoon model='virtio' freePageReporting='on'>
          <stats period='10'/>
        </memballoon>
      </devices>
    </domain>
  '';
in {
  virtualisation.libvirtd = {
    enable = true;
    qemu = {
      package = pkgs.qemu_kvm;
      runAsRoot = false;
      swtpm.enable = true;
    };
  };

  environment.systemPackages = with pkgs; [
    libguestfs
    qemu
    virt-manager
  ];

  systemd.tmpfiles.rules = [
    "d ${imageDir} 0711 root root -"
    # New files in this directory should not use btrfs CoW. Existing files are
    # unaffected, so this must exist before atlas-root.raw/atlas-state.raw.
    "h ${imageDir} - - - - +C"
  ];

  systemd.services.atlas-libvirt-domain = {
    description = "Define atlas libvirt domain";
    wantedBy = ["multi-user.target"];
    after = ["libvirtd.service"];
    requires = ["libvirtd.service"];
    path = [
      pkgs.coreutils
      pkgs.libvirt
      pkgs.gnugrep
      pkgs.gnused
      pkgs.qemu
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -euo pipefail
      install -d -m 0711 ${imageDir}
      # Fully allocated (falloc), so the host never runs out of space under the VM.
      [ -e ${atlasRoot} ] || qemu-img create -f raw -o preallocation=falloc ${atlasRoot} ${atlasRootSize}
      [ -e ${atlasState} ] || qemu-img create -f raw -o preallocation=falloc ${atlasState} ${atlasStateSize}
      virsh net-info default >/dev/null 2>&1 || virsh net-define ${defaultNetworkXml}
      virsh net-start default >/dev/null 2>&1 || true
      virsh net-autostart default >/dev/null
      virsh net-update default add-last ip-dhcp-host \
        "<host mac='${atlasMac}' name='atlas' ip='${atlasIp}'/>" \
        --live --config >/dev/null 2>&1 || true
      if ! virsh dominfo atlas >/dev/null 2>&1; then
        virsh define ${atlasXml}
      else
        # Updating the template alone never changes an existing domain.
        # Preserve its other settings, including max memory and device
        # addresses, and only enforce discard='ignore', the iothread, free page
        # reporting and the boot memory (currentMemory). Like the template,
        # this takes effect at the next cold start of Atlas (`virsh shutdown
        # atlas` then `virsh start atlas`), not on a reboot from inside the
        # guest.
        #
        # Free page reporting (2026-11-23): without it the balloon never hands
        # pages Atlas has freed back to black, so black counted ~39 GiB for a
        # guest using ~17 GiB plus page cache.
        virsh dumpxml atlas --inactive > /run/atlas-domain-discard.xml
        sed -i "s/discard='unmap'/discard='ignore'/g" /run/atlas-domain-discard.xml
        grep -q "<iothreads>" /run/atlas-domain-discard.xml \
          || sed -i "s|<vcpu |<iothreads>1</iothreads>\n  <vcpu |" /run/atlas-domain-discard.xml
        sed -i "/iothread=/! s|\(<driver name='qemu' type='raw'[^/]*\)/>|\1 iothread='1'/>|" /run/atlas-domain-discard.xml
        grep -q "freePageReporting=" /run/atlas-domain-discard.xml \
          || sed -i "s/<memballoon model='virtio'>/<memballoon model='virtio' freePageReporting='on'>/" /run/atlas-domain-discard.xml
        # Boot memory (2026-12-03): the 43 GiB above never reached the existing
        # domain, so the 12-01 cold start brought atlas back at 52 GiB. With
        # June production at 9 GiB, black ran out of RAM and swap, and atlas
        # stalled on I/O behind black's swapping. Enforce it here like the rest.
        sed -i "s|<currentMemory unit='[A-Za-z]*'>[0-9]*</currentMemory>|<currentMemory unit='MiB'>${toString atlasCurrentMemoryMiB}</currentMemory>|" /run/atlas-domain-discard.xml
        virsh define /run/atlas-domain-discard.xml
      fi
      virsh autostart atlas
    '';
  };

  systemd.services.atlas-tailscale-forward = {
    description = "Forward Atlas Tailscale UDP ports to the VM";
    wantedBy = ["multi-user.target"];
    after = ["network-online.target" "libvirtd.service" "atlas-libvirt-domain.service"];
    wants = ["network-online.target"];
    requires = ["libvirtd.service"];
    path = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.iptables
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -euo pipefail
      dnat_chain="ATLAS_VM_TS_DNAT"
      snat_chain="ATLAS_VM_TS_SNAT"
      fwd_chain="ATLAS_VM_TS_FWD"
      public_if="eth0"
      vm_if="virbr0"
      public_ip="65.109.71.108"
      ports="41641 41642"

      iptables -t nat -N "$dnat_chain" 2>/dev/null || true
      iptables -t nat -F "$dnat_chain"
      iptables -t nat -N "$snat_chain" 2>/dev/null || true
      iptables -t nat -F "$snat_chain"
      iptables -N "$fwd_chain" 2>/dev/null || true
      iptables -F "$fwd_chain"

      for port in $ports; do
        iptables -t nat -A "$dnat_chain" -i "$public_if" -p udp --dport "$port" -j DNAT --to-destination "${atlasIp}:$port"
        iptables -t nat -A "$snat_chain" -s "${atlasIp}/32" -o "$public_if" -p udp --sport "$port" -j SNAT --to-source "$public_ip:$port"
        iptables -A "$fwd_chain" -d "${atlasIp}/32" -i "$public_if" -o "$vm_if" -p udp --dport "$port" -j ACCEPT
        iptables -A "$fwd_chain" -s "${atlasIp}/32" -i "$vm_if" -o "$public_if" -p udp --sport "$port" -j ACCEPT
      done
      iptables -t nat -C PREROUTING -j "$dnat_chain" 2>/dev/null || iptables -t nat -A PREROUTING -j "$dnat_chain"
      iptables -t nat -C POSTROUTING -j "$snat_chain" 2>/dev/null || iptables -t nat -A POSTROUTING -j "$snat_chain"
      iptables -C FORWARD -j "$fwd_chain" 2>/dev/null || iptables -I FORWARD 1 -j "$fwd_chain"
    '';
    preStop = ''
      dnat_chain="ATLAS_VM_TS_DNAT"
      snat_chain="ATLAS_VM_TS_SNAT"
      fwd_chain="ATLAS_VM_TS_FWD"
      iptables -t nat -D PREROUTING -j "$dnat_chain" 2>/dev/null || true
      iptables -t nat -D POSTROUTING -j "$snat_chain" 2>/dev/null || true
      iptables -D FORWARD -j "$fwd_chain" 2>/dev/null || true
      iptables -t nat -F "$dnat_chain" 2>/dev/null || true
      iptables -t nat -X "$dnat_chain" 2>/dev/null || true
      iptables -t nat -F "$snat_chain" 2>/dev/null || true
      iptables -t nat -X "$snat_chain" 2>/dev/null || true
      iptables -F "$fwd_chain" 2>/dev/null || true
      iptables -X "$fwd_chain" 2>/dev/null || true
    '';
    reload = ''
      dnat_chain="ATLAS_VM_TS_DNAT"
      snat_chain="ATLAS_VM_TS_SNAT"
      fwd_chain="ATLAS_VM_TS_FWD"
      public_if="eth0"
      vm_if="virbr0"
      public_ip="65.109.71.108"
      ports="41641 41642"

      iptables -t nat -N "$dnat_chain" 2>/dev/null || true
      iptables -t nat -F "$dnat_chain"
      iptables -t nat -N "$snat_chain" 2>/dev/null || true
      iptables -t nat -F "$snat_chain"
      iptables -N "$fwd_chain" 2>/dev/null || true
      iptables -F "$fwd_chain"

      for port in $ports; do
        iptables -t nat -A "$dnat_chain" -i "$public_if" -p udp --dport "$port" -j DNAT --to-destination "${atlasIp}:$port"
        iptables -t nat -A "$snat_chain" -s "${atlasIp}/32" -o "$public_if" -p udp --sport "$port" -j SNAT --to-source "$public_ip:$port"
        iptables -A "$fwd_chain" -d "${atlasIp}/32" -i "$public_if" -o "$vm_if" -p udp --dport "$port" -j ACCEPT
        iptables -A "$fwd_chain" -s "${atlasIp}/32" -i "$vm_if" -o "$public_if" -p udp --sport "$port" -j ACCEPT
      done
      iptables -t nat -C PREROUTING -j "$dnat_chain" 2>/dev/null || iptables -t nat -A PREROUTING -j "$dnat_chain"
      iptables -t nat -C POSTROUTING -j "$snat_chain" 2>/dev/null || iptables -t nat -A POSTROUTING -j "$snat_chain"
      iptables -C FORWARD -j "$fwd_chain" 2>/dev/null || iptables -I FORWARD 1 -j "$fwd_chain"
    '';
  };
}
