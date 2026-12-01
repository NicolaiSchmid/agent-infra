{
  disko.devices = {
    disk = {
      root = {
        type = "disk";
        device = "/dev/vda";
        imageName = "atlas-root";
        imageSize = "120G";
        content = {
          type = "gpt";
          partitions = {
            boot = {
              size = "1M";
              type = "EF02";
            };
            root = {
              size = "100%";
              content = {
                type = "filesystem";
                format = "ext4";
                mountpoint = "/";
              };
            };
          };
        };
      };

      state = {
        type = "disk";
        # XFS since 2026-12 (was ext4 on /dev/vdb): reflinks, and no ext4
        # inode limit. The serial is set in hosts/black/libvirt.nix.
        device = "/dev/disk/by-id/virtio-agents-state-xfs";
        imageName = "atlas-state-xfs";
        imageSize = "750G"; # matches atlasStateSize in hosts/black/libvirt.nix
        content = {
          type = "gpt";
          partitions = {
            # Partlabel disk-state-agents-state-xfs, distinct from the old
            # ext4 disk's while both are attached during the migration.
            agents-state-xfs = {
              size = "100%";
              content = {
                type = "filesystem";
                format = "xfs";
                mountpoint = "/srv/agents-state";
              };
            };
          };
        };
      };
    };
  };
}
