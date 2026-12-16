# The IONOS SE VPS's only disk (120 GB NVMe on VPS M+): the operating system
# and the history (/var/lib/private, stores.nix) share one ext4 root. There
# is no separate data volume, so disko formats the history too whenever it
# runs: only nixos-anywhere runs it, and only on a host proven to hold no
# history or whose history is safe in the backup (runbooks/history-host.md,
# "Install", step 4, and "Reinstall"). nixos-rebuild never formats.
#
# GPT with a BIOS boot partition and an ESP, so GRUB boots whether the VPS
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
            # Found by the pre-install check (runbooks/history-host.md).
            extraArgs = ["-L" "history-root"];
            mountpoint = "/";
            mountOptions = ["noatime"];
          };
        };
      };
    };
  };
}
