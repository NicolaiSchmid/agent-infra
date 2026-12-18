{
  config,
  pkgs,
  lib,
  ...
}: let
  keys = import ../../modules/keys.nix;
in {
  imports = [
    ./disko.nix
    ./libvirt.nix
    ./vm-reclaim.nix
    ./networking.nix
    ./storage-box.nix
    ./storage-box-target.nix
    ./sops.nix
    ./phone-sbc.nix
    ./client-data.nix
    # Needs Docker and Traefik from client-data.nix; its state stays outside it.
    ./messages.nix
    ./hosted-runner.nix
    ./agent-source.nix
    ./tailnet-refuse.nix
    ./t3code.nix
    ../../modules/log-retention.nix
    ../../modules/admin-access-log.nix
  ];

  # DSFA R2: admin access and changes go to the IONOS Object Lock bucket.
  # Endpoint, region and bucket name are to be confirmed when the bucket is
  # created; do not switch before the key is on black
  # (runbooks/admin-access-log.md).
  # Switched on at go-live together with MODUS's age recipient, generated
  # then (runbooks/admin-access-log.md, step 1): enable = true; recipient = "age1…";
  services.adminAccessLog = {
    enable = false;
    endpoint = "https://s3.eu-central-3.ionoscloud.com";
    region = "eu-central-3";
    bucket = "modus-admin-access-log";
  };

  boot.loader.grub = {
    enable = true;
    efiSupport = true;
    efiInstallAsRemovable = true;
    mirroredBoots = [
      {
        devices = ["nodev"];
        path = "/boot";
      }
      {
        devices = ["nodev"];
        path = "/boot-fallback";
      }
    ];
  };
  boot.loader.efi.canTouchEfiVariables = false;

  boot.supportedFilesystems = ["btrfs"];
  boot.initrd.supportedFilesystems = ["btrfs"];
  boot.initrd.availableKernelModules = [
    "nvme"
    "xhci_pci"
    "ahci"
    "usbhid"
    "sd_mod"
  ];
  boot.kernelModules = ["kvm-amd"];

  networking.hostName = "black";
  time.timeZone = "Europe/Berlin";

  users.mutableUsers = false;
  users.users.root.openssh.authorizedKeys.keys = [keys.admin];

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      PermitRootLogin = "prohibit-password";
    };
  };

  services.tailscale = {
    enable = true;
    authKeyFile = lib.mkIf (config.sops.secrets ? "tailscale/black-authkey") config.sops.secrets."tailscale/black-authkey".path;
    port = 41640;
    extraUpFlags = [
      "--ssh"
      "--hostname=black"
    ];
  };

  networking.firewall = {
    enable = true;
    trustedInterfaces = ["tailscale0"];
    allowedTCPPorts = [22];
    allowedUDPPorts = [config.services.tailscale.port];
  };

  nix = {
    settings.experimental-features = [
      "nix-command"
      "flakes"
    ];
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 14d";
    };
  };
  nixpkgs.config.allowUnfree = true;

  environment.systemPackages = with pkgs; [
    btrfs-progs
    git
    htop
    jq
    lsof
    ripgrep
    tmux
    vim
  ];

  # The host should have a pressure buffer, but atlas gets the real memory.
  zramSwap = {
    enable = true;
    memoryPercent = 25;
  };

  system.stateVersion = "25.11";
}
