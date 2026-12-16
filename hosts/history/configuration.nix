# The history host: an IONOS Cloud Cube (june repository,
# infra/cloud/observability/ionos) that keeps the full history of black's
# metrics (VictoriaMetrics) and logs (VictoriaLogs), shipped from black over
# the tailnet (hosts/black/metrics.nix). Read only by agents on Atlas and the
# Mac, over the tailnet: PromQL and LogsQL, no UI (runbooks/observability.md).
# Not on black, because black is what it watches; with IONOS Cloud, which is
# already a subprocessor bound to § 203 StGB, because logs can carry client
# content.
#
# Reachable only over the tailnet: tailscale0 is the only trusted interface
# and the public interface accepts nothing at all. The host joins the
# tailnet by itself on first boot, with a one-off auth key that the install
# places on its disk (runbooks/history-host.md, "Install"). Who on the
# tailnet may reach it is the tailnet policy's tag:history rule. Disks are
# not encrypted in the VM: IONOS encrypts its NVMe and block storage at
# rest, and its § 203 commitment is the legal basis.
{
  lib,
  pkgs,
  modulesPath,
  ...
}: let
  keys = import ../../modules/keys.nix;
in {
  imports = [
    (modulesPath + "/profiles/qemu-guest.nix")
    ./disko.nix
    ./stores.nix
    ./query.nix
    ./backup.nix
  ];

  # disko adds the OS disk for BIOS boot (its EF02 partition); the ESP
  # covers UEFI.
  boot.loader.grub = {
    enable = true;
    efiSupport = true;
    efiInstallAsRemovable = true;
  };
  boot.loader.efi.canTouchEfiVariables = false;
  boot.initrd.availableKernelModules = ["virtio_pci" "virtio_blk" "virtio_scsi" "virtio_net" "nvme" "ahci" "sd_mod"];
  # The remote console of the Data Center Designer, for a host that does
  # not come up on the network.
  boot.kernelParams = ["console=tty0" "console=ttyS0,115200n8"];

  networking.hostName = "history";
  networking.useDHCP = lib.mkDefault true;
  time.timeZone = "UTC";

  users.mutableUsers = false;
  users.users.root.openssh.authorizedKeys.keys = [keys.admin];

  services.openssh = {
    enable = true;
    # Reached over tailscale0 (trusted) only, never on the public interface.
    openFirewall = false;
    settings = {
      PasswordAuthentication = false;
      PermitRootLogin = "prohibit-password";
    };
  };

  # Joins on first boot with the one-off, tagged auth key the install put
  # here (nixos-anywhere --extra-files); the node key then lives in
  # /var/lib/tailscale, and the auth key file is deleted
  # (runbooks/history-host.md, "Install").
  services.tailscale = {
    enable = true;
    authKeyFile = "/var/lib/tailscale-authkey/key";
    extraUpFlags = ["--ssh" "--hostname=history" "--advertise-tags=tag:history"];
  };

  networking.firewall = {
    enable = true;
    trustedInterfaces = ["tailscale0"];
    # Nothing on the public interface; SSH is reached over the tailnet.
    allowedTCPPorts = [];
  };

  nix = {
    settings.experimental-features = ["nix-command" "flakes"];
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 14d";
    };
  };

  environment.systemPackages = with pkgs; [cloud-utils curl e2fsprogs htop jq];

  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };

  system.stateVersion = "26.05";
}
