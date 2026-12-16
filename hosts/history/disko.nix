# The OS disk of the IONOS Cloud Cube (june repository,
# infra/cloud/observability/ionos): its NVMe volume, fixed in size with the
# Cube. The history lives on a separate block storage volume, which is
# deliberately not here: disko formats what it manages, and an install must
# never format the history. That volume is formatted once by hand
# (runbooks/history-host.md, "Install") and mounted by label (stores.nix).
#
# GPT with a BIOS boot partition and an ESP, so GRUB boots whether the Cube
# starts it by BIOS or UEFI.
let
  inherit (import ./ports.nix) osDisk;
in {
  disko.devices.disk.os = {
    type = "disk";
    device = osDisk;
    content = {
      type = "gpt";
      partitions = {
        bios = {
          size = "1M";
          type = "EF02";
        };
        ESP = {
          size = "512M";
          type = "EF00";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
            mountOptions = ["umask=0077"];
          };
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
}
