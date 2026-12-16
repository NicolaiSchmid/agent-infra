# The history host: an IONOS SE VPS M+ (2 vCores, 4 GB, 120 GB NVMe), ordered
# once by hand (runbooks/history-host.md, "Install"), that keeps the full
# history of black's metrics (VictoriaMetrics) and logs (VictoriaLogs),
# shipped from black over the tailnet (hosts/black/history-shipping.nix).
# Read only by agents on Atlas and the Mac, over the tailnet: PromQL and
# LogsQL, no UI (runbooks/observability.md). Not on black, because black is
# what it watches; with IONOS SE, whose data processing agreement (v1.4,
# section 5.4) binds it to § 203 StGB, because logs can carry client content.
#
# Reachable only over the tailnet: tailscale0 is the only trusted interface
# and the public interface accepts nothing at all. The host joins the
# tailnet by itself on first boot, with a one-off auth key that the install
# places on its disk (runbooks/history-host.md, "Install"). Who on the
# tailnet may reach it is the tailnet policy's tag:history rule. The disk
# is not encrypted in the VM; the § 203 commitment is the legal basis
# (runbooks/history-host.md).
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
  # The Cloud Panel's remote console, for a host that does not come up on
  # the network.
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

  # The host's own disk, memory and OOM kills, for black's collector, which
  # reads it over the tailnet (hosts/black/metrics/otelcol-hostnet.yaml) so
  # the pager can see a filling disk before 80 % and the history keeps it
  # (runbooks/history-host.md, "Disk"). Only the root file system: the
  # history shares it with the OS.
  services.prometheus.exporters.node = {
    enable = true;
    port = (import ./ports.nix).nodeExporter;
    # Reached over tailscale0 (trusted) only.
    openFirewall = false;
    extraFlags = ["--collector.filesystem.mount-points-exclude=^/.+"];
  };
  systemd.services.prometheus-node-exporter.serviceConfig.MemoryMax = "96M";

  environment.systemPackages = with pkgs; [curl e2fsprogs htop jq];

  # Half of the 4 GB as compressed swap: room for a query peak or a backup
  # beside the stores' limits (stores.nix), never a reason to raise them.
  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };

  system.stateVersion = "26.05";
}
