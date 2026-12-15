# The history host: an Azure VM (june repository,
# infra/cloud/observability/azure) that keeps the full history of black's
# metrics (VictoriaMetrics) and logs (VictoriaLogs), shipped from black over
# the tailnet (hosts/black/metrics.nix). Read only by agents on Atlas and the
# Mac, over the tailnet: PromQL and LogsQL, no UI (runbooks/observability.md).
# Not on black, because black is what it watches; with Microsoft, because
# logs can carry client content (a § 203 provider).
#
# Reachable only over the tailnet: tailscale0 is the only trusted interface,
# the public interface accepts nothing but SSH, and Azure's network security
# group closes that too once the host is installed. Who on the tailnet may
# reach it is the tailnet policy's tag:history rule (runbooks/history-host.md).
{
  lib,
  pkgs,
  modulesPath,
  ...
}: let
  keys = import ../../modules/keys.nix;
in {
  imports = [
    (modulesPath + "/virtualisation/hyperv-guest.nix")
    ./disko.nix
    ./stores.nix
    ./query.nix
    ./backup.nix
  ];

  boot.loader.grub = {
    enable = true;
    efiSupport = true;
    efiInstallAsRemovable = true;
    device = "nodev";
  };
  boot.loader.efi.canTouchEfiVariables = false;
  boot.initrd.availableKernelModules = ["hv_vmbus" "hv_storvsc" "hv_netvsc" "sd_mod"];
  # Azure's serial console, for a host that does not come up on the network.
  boot.kernelParams = ["console=ttyS0,115200n8" "earlyprintk=ttyS0" "rootdelay=30"];
  virtualisation.hypervGuest.enable = true;

  networking.hostName = "history";
  networking.useDHCP = lib.mkDefault true;
  time.timeZone = "UTC";

  users.mutableUsers = false;
  users.users.root.openssh.authorizedKeys.keys = [keys.admin];

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      PermitRootLogin = "prohibit-password";
    };
  };

  # Joined once by hand with a tagged auth key (runbooks/history-host.md,
  # "Install"); the node key then lives in /var/lib/tailscale.
  services.tailscale = {
    enable = true;
    extraUpFlags = ["--ssh" "--hostname=history" "--advertise-tags=tag:history"];
  };

  networking.firewall = {
    enable = true;
    trustedInterfaces = ["tailscale0"];
    # Only for installation and break-glass; the Azure network security group
    # admits it from the operator's address only, and not at all afterwards.
    allowedTCPPorts = [22];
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
