# Two managed disks of the Azure VM (june repository,
# infra/cloud/observability/azure): the OS disk, and a separate data disk
# that holds the whole history and outlives the VM. Azure's Hyper-V SCSI
# controllers have fixed VMBus ids: f8b3781a… carries the OS disk (lun 0)
# and, on sizes that have one, the temporary resource disk (lun 1);
# f8b3781b… carries managed data disks, here lun 0. That is Azure's own
# mapping in WALinuxAgent's 66-azure-storage.rules and azure-vm-utils'
# 80-azure-disk.rules. The paths below name each disk by role, not by
# enumeration order. Check them in the installer before installing
# (runbooks/history-host.md, "Install").
#
# The data disk is one GPT partition with ext4, mounted by partition label:
# growing it is an Azure resize, `growpart` and an online `resize2fs`
# (runbooks/history-host.md, "Grow the data disk").
let
  vmbus = controller: "/dev/disk/by-path/acpi-VMBUS:00-vmbus-${controller}1e824818a1c363d806ec15bb-lun-0";
in {
  disko.devices.disk = {
    os = {
      type = "disk";
      device = vmbus "f8b3781a";
      content = {
        type = "gpt";
        partitions = {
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
    data = {
      type = "disk";
      device = vmbus "f8b3781b";
      content = {
        type = "gpt";
        partitions.data = {
          size = "100%";
          content = {
            type = "filesystem";
            format = "ext4";
            # Where systemd keeps the state of DynamicUser services: both
            # stores (stores.nix) create their directories here themselves.
            mountpoint = "/var/lib/private";
            mountOptions = ["noatime"];
          };
        };
      };
    };
  };
}
