{
  config,
  pkgs,
  lib,
  inputs,
  modulesPath,
  ...
}: let
  keys = import ../../modules/keys.nix;
  agentModules = "${inputs.dotfiles-src}/darwin/agents";
  cliTools = import "${inputs.dotfiles-src}/darwin/packages/cli-tools.nix" {inherit pkgs;};
  ghPrShim = pkgs.writeShellScriptBin "gh" ''
    export GH_PR_SHIM_REAL_GH=${pkgs.gh}/bin/gh
    exec ${pkgs.nodejs_24}/bin/node ${./gh-pr-shim.mjs} "$@"
  '';
in {
  imports = [
    (modulesPath + "/profiles/qemu-guest.nix")
    ./disko.nix
    ./sops.nix
    ./tower-syslog.nix
    ./tailscale.nix
    ./priorities.nix
    ./build-sweep.nix
    ./agent-checks.nix
    ./docker-prune.nix
    ./t3code-launcher.nix
    ../../modules/agent-clis.nix
    ../../modules/agent-skills.nix
    "${agentModules}/tailscale-uis.nix"
    "${agentModules}/home.nix"
    "${agentModules}/t3code.nix"
    "${agentModules}/hermes.nix"
    "${agentModules}/process-watch.nix"
  ];

  boot.loader.grub = {
    enable = true;
    devices = lib.mkForce [];
    mirroredBoots = lib.mkForce [
      {
        devices = ["/dev/vda"];
        path = "/boot";
      }
    ];
  };
  boot.growPartition = true;
  # The state XFS (/srv/agents-state) shut down three times on 2026-12-07
  # under 6.18.38 ("Corruption of in-memory data (0x8) detected at
  # xfs_defer_finish_noroll", no on-disk damage found by xfs_repair). That is
  # the parent-pointer bug fixed upstream by 8e4ebb6afaa3 ("xfs: initialise
  # args->total for parent pointer updates"): args->total stays 0, the first
  # attr fork growth wraps it, the free-space check is skipped, and an AG with
  # no free blocks returns ENOSPC inside a deferred op -> shutdown. The state
  # fs has parent=1 and AGs 0-14 nearly full, and pnpm/bun hardlink heavily.
  # Neither 6.18.38 nor linuxPackages_latest (7.1.3) in this pin carries the
  # fix, so apply Greg's 6.18.y backport (stable c66e138af626) to the LTS
  # kernel. Drop this once the pinned 6.18.y includes it.
  boot.kernelPackages = pkgs.linuxPackages_6_18;
  boot.kernelPatches = [
    {
      name = "xfs-parent-args-total";
      patch = ./xfs-parent-args-total.patch;
    }
  ];
  boot.kernelParams = [
    "console=ttyS0,115200"
    "console=tty0"
  ];
  boot.kernel.sysctl = {
    "net.ipv4.ping_group_range" = "0 2147483647";
    # All magic SysRq functions. When atlas is too starved for SSH, black can
    # still send Alt+SysRq+F (`virsh send-key atlas KEY_LEFTALT KEY_SYSRQ KEY_F`)
    # to OOM-kill the biggest process instead of resetting the VM. The NixOS
    # default (16, sync only) blocked that on 2026-10-26.
    "kernel.sysrq" = 1;
  };

  # Return every freed guest block to Black each hour; the previous no-trim
  # policy let write churn exhaust Black and pause Atlas even while the guest
  # still had free space. No --minimum: with 64M the hourly runs trimmed only
  # 0.1-0.6 GiB each, while one plain `fstrim -av` on 2026-11-19 gave Black
  # 34G back (88G to 122G free); agent churn frees mostly small ranges.
  services.fstrim = {
    enable = true;
    interval = "hourly";
  };
  systemd.services.fstrim.serviceConfig.ExecStart = lib.mkForce [
    ""
    "${pkgs.util-linux}/bin/fstrim --all --verbose"
  ];
  systemd.timers.fstrim.timerConfig.RandomizedDelaySec = lib.mkForce "5m";

  # Pausing on a host I/O error stops the guest clock. A long NTP poll
  # interval leaves T3 Connect proofs outside their accepted time window.
  services.timesyncd.extraConfig = ''
    PollIntervalMinSec=16
    PollIntervalMaxSec=64
  '';

  networking = {
    hostName = "atlas";
    useDHCP = lib.mkDefault true;
    firewall = {
      enable = true;
      trustedInterfaces = ["tailscale0"];
      allowedUDPPorts = [
        config.services.tailscale.port
        41642
      ];
    };
  };

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      PermitRootLogin = "prohibit-password";
    };
  };

  users.mutableUsers = false;
  users.users.root = {
    shell = pkgs.zsh;
    openssh.authorizedKeys.keys = [keys.admin];
  };
  users.users.nicolai = {
    isNormalUser = true;
    uid = 1000;
    description = "Nicolai Schmid";
    home = "/srv/agents-state/nicolai";
    createHome = true;
    extraGroups = [
      "wheel"
      "docker"
    ];
    shell = pkgs.zsh;
    openssh.authorizedKeys.keys = [
      keys.admin
      keys.hermes
    ];
  };

  security.sudo.wheelNeedsPassword = false;

  systemd.tmpfiles.rules = [
    "d /srv/agents-state 0755 root root -"
    "d /srv/agents-state/hermes 0755 root root -"
    "d /srv/agents-state/hermes/data 0755 root root -"
    "d /srv/agents-state/hermes/tmp 1777 root root -"
    "d /srv/agents-state/nicolai 0700 nicolai users -"
    "d /srv/agents-state/secrets 0700 root root -"
    "d /srv/agents-state/t3code 0755 nicolai users -"
    "d /srv/agents-state/workspace 0755 nicolai users -"
    "L+ /srv/agents-state/t3code/.aliases - - - - /srv/agents-state/nicolai/.aliases"
    "L+ /srv/agents-state/t3code/.zshenv - - - - /srv/agents-state/nicolai/.zshenv"
    "L+ /srv/agents-state/t3code/.zshrc - - - - /srv/agents-state/nicolai/.zshrc"
    # Agent temp lives on the state disk (see the /tmp block below). The Node
    # compile cache (npm CLI + vitest enable it, no eviction) is redirected there
    # for anything that still resolves os.tmpdir() to /tmp.
    "d /srv/agents-state/tmp 1777 root root 10d"
    "d /srv/agents-state/tmp/node-compile-cache 1777 root root -"
    "L+ /tmp/node-compile-cache - - - - /srv/agents-state/tmp/node-compile-cache"
    "x /tmp/node-compile-cache"
  ];

  # /tmp sits on the 118G root disk (vda2) and filled it on 2026-09-28: agents
  # clone and build straight into /tmp, and npm/vitest keep an unbounded Node
  # compile cache there (20G, ~1M files). t3code errored with SQLITE_FULL because
  # SQLite temp files also go to /tmp. So: agent processes get TMPDIR on the 1 TB
  # state disk, and the root-disk /tmp is aged after 2 days instead of 10.
  boot.tmp.cleanOnBoot = true;
  environment.etc."tmpfiles.d/tmp.conf".text = ''
    q /tmp 1777 root root 2d
    q /var/tmp 1777 root root 14d
  '';
  environment.sessionVariables.TMPDIR = "/srv/agents-state/tmp";

  # pnpm's default import method ("auto") reflinks store files when the first
  # clone in a run succeeds. XFS refuses a reflink with ENOSPC when the AG that
  # holds the *source* blocks is under its rmapbt/metadata reservation critical
  # line, however much the fs has free overall. On 2026-12-16 AG 8 sat ~500
  # blocks above that line, so installs failed at random ("ENOSPC ... copyfile")
  # with 200G free, and pnpm does not fall back on ENOSPC. Hardlinks need no
  # space in the source AG. pnpm 11 reads config.yaml and pnpm 10 reads rc; an
  # npm_config_* env var would make npm warn about an unknown key.
  home-manager.users.nicolai.xdg.configFile = {
    "pnpm/config.yaml".text = "packageImportMethod: hardlink\n";
    "pnpm/rc".text = "package-import-method=hardlink\n";
  };

  # vitest defaults to one worker per CPU minus one (11 on atlas), per run. On
  # 2026-10-25 parallel agent lanes had 138 vitest workers queued behind the
  # agent-checks cap (load 140). VITEST_MAX_WORKERS (vitest 4+) overrides even
  # a repo's maxWorkers; the THREADS/FORKS pair covers the vitest 2/3 repos.
  # Set in /etc/set-environment, which every agent shell sources per command,
  # so it applies without restarting t3code.
  environment.variables = {
    VITEST_MAX_WORKERS = "2";
    VITEST_MAX_THREADS = "2";
    VITEST_MAX_FORKS = "2";
  };
  # Agents also start gate scripts as `systemd-run --user` units, which take
  # their environment from the user manager, not from a shell.
  systemd.user.extraConfig = ''
    DefaultEnvironment=VITEST_MAX_WORKERS=2 VITEST_MAX_THREADS=2 VITEST_MAX_FORKS=2
  '';

  # Journal and core dumps share the root disk too; cap them. dhcpcd dumped core
  # 300+ times (2G) because it tried to manage Docker veth interfaces and
  # crashed in ipv6nd_expire when they vanished -- only enp1s0 needs DHCP.
  services.journald.extraConfig = ''
    SystemMaxUse=1G
    SystemKeepFree=5G
  '';
  systemd.coredump.settings.Coredump = {
    MaxUse = "512M";
    KeepFree = "5G";
  };
  networking.dhcpcd.allowInterfaces = ["enp1s0"];

  system.activationScripts.removeBrokenAgentHomeLinks.text = ''
    for base in /srv/agents-state/nicolai /root; do
      for rel in .zshrc .zshenv .aliases .config/git/config; do
        path="$base/$rel"
        if [ -L "$path" ] && [ ! -e "$path" ]; then
          rm "$path"
        fi
      done
    done
  '';

  systemd.services.t3code = {
    path = lib.mkBefore [ghPrShim];
    # Inherited by every claude/codex/opencode process t3code spawns.
    environment = {
      TMPDIR = "/srv/agents-state/tmp";
      inherit (config.environment.variables) VITEST_MAX_WORKERS VITEST_MAX_THREADS VITEST_MAX_FORKS;
    };
    # Operational rule (README): t3code carries live agent work, so a rebuild
    # must never bounce it. Unit changes are picked up by a manual
    # `systemctl restart t3code` in a planned window.
    restartIfChanged = false;
    # The cgroup also holds every agent session. On 2026-10-18 the kernel
    # OOM-killed one agent's python3 and the default OOMPolicy=stop then
    # stopped the whole server (its 5th restart). Let the server outlive its
    # children; the kernel still kills whichever process it picked.
    serviceConfig = {
      OOMPolicy = "continue";
      # Keep the server's (and its sessions') pages in RAM under pressure. On
      # 2026-10-26 t3 sat in D state on page faults (30 s per request) while
      # agent jobs swapped; reclaim now takes from the capped slices first.
      MemoryLow = "14G";
    };
  };

  # Hermes is archived (2026-12): keep its module and its data under
  # /srv/agents-state/hermes, but run none of its units.
  systemd.services.hermes-image.enable = false;
  systemd.services.hermes.enable = false;
  systemd.services.hermes-serve.enable = false;

  systemd.services.hermes.serviceConfig.ExecStart = lib.mkForce ''
    ${pkgs.docker}/bin/docker run --rm --name hermes \
      --network host \
      --mount type=bind,source=/srv/agents-state/hermes/data,target=/opt/data \
      --mount type=bind,source=/srv/agents-state/secrets/hermes_ssh,target=/secrets/hermes_ssh,readonly \
      --tmpfs /tmp:rw,nosuid,nodev,mode=1777 \
      --tmpfs /var/tmp:rw,nosuid,nodev,mode=1777 \
      --env-file /srv/agents-state/secrets/hermes-dashboard.env \
      -e HERMES_UID=1000 -e HERMES_GID=100 \
      -e HERMES_DASHBOARD=1 \
      -e TERMINAL_ENV=ssh \
      -e TERMINAL_SSH_HOST=127.0.0.1 \
      -e TERMINAL_SSH_USER=nicolai \
      -e TERMINAL_SSH_PORT=22 \
      -e TERMINAL_SSH_KEY=/secrets/hermes_ssh \
      hermes-agent:latest gateway run
  '';

  systemd.services.hermes.unitConfig.ConditionPathExists = [
    "/srv/agents-state/secrets/hermes-dashboard.env"
    "/srv/agents-state/secrets/hermes_ssh"
  ];

  systemd.services.hermes-serve.unitConfig.ConditionPathExists = [
    "/srv/agents-state/secrets/hermes-dashboard.env"
    "/srv/agents-state/secrets/hermes_ssh"
  ];

  services.nginx = {
    enable = true;
    recommendedProxySettings = true;
    virtualHosts.t3code-cors = {
      default = true;
      listen = [
        {
          addr = "127.0.0.1";
          port = 3774;
        }
      ];
      locations."/" = {
        proxyPass = "http://127.0.0.1:3773";
        proxyWebsockets = true;
        extraConfig = ''
          proxy_hide_header Access-Control-Allow-Origin;
          proxy_hide_header Access-Control-Allow-Credentials;
          add_header Access-Control-Allow-Origin $http_origin always;
          add_header Access-Control-Allow-Credentials "true" always;
          add_header Vary Origin always;
        '';
      };
    };
  };

  systemd.services.tailscale-t3code-serve.script = lib.mkForce ''
    sock=/run/tailscale-t3code/tailscaled.sock
    if ! ${pkgs.tailscale}/bin/tailscale --socket="$sock" status --json | ${pkgs.jq}/bin/jq -e '.BackendState == "Running"' >/dev/null; then
      if [ -s /srv/agents-state/secrets/tailscale.authkey ]; then
        ${pkgs.tailscale}/bin/tailscale --socket="$sock" up --authkey="$(cat /srv/agents-state/secrets/tailscale.authkey)" --hostname=atlas-t3code --accept-dns=false --ssh
      else
        ${pkgs.tailscale}/bin/tailscale --socket="$sock" up --hostname=atlas-t3code --accept-dns=false --ssh
      fi
    fi
    ${pkgs.tailscale}/bin/tailscale --socket="$sock" set --ssh=true
    ${pkgs.tailscale}/bin/tailscale --socket="$sock" serve --bg --https=443 "http://127.0.0.1:3774"
    exec sleep infinity
  '';

  systemd.services.agents-process-watch.serviceConfig.ExecStart = lib.mkForce (pkgs.writeShellScript "agents-process-watch" ''
    set -euo pipefail

    ${pkgs.procps}/bin/ps -eo pid=,ppid=,etimes=,pcpu=,pmem=,comm=,args= |
      ${pkgs.gawk}/bin/awk '
        function emit(reason, line) {
          cmd = "${pkgs.util-linux}/bin/logger -t agents-process-watch -- " q reason ": " line q
          system(cmd)
        }

        BEGIN {
          q = sprintf("%c", 39)
        }

        {
          pid = $1
          ppid = $2
          etimes = $3 + 0
          pcpu = $4 + 0
          pmem = $5 + 0
          comm = $6

          args = $0
          sub(/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+[0-9.]+[[:space:]]+[0-9.]+[[:space:]]+[^[:space:]]+[[:space:]]+/, "", args)

          if ((index(args, "glob.glob(") || index(args, "glob(")) && index(args, "/**/")) {
            emit("root recursive glob", $0)
          } else if (comm ~ /^python/ && args ~ /python3? -/ && etimes > 1800 && pcpu > 80) {
            emit("long high-cpu stdin python", $0)
          } else if (args ~ /(^|[[:space:]])rm[[:space:]]+-[^[:space:]]*i/ && etimes > 900) {
            emit("stuck interactive rm", $0)
          } else if ((args ~ /codex exec/ || args ~ /claude --/) && etimes > 21600 && pcpu > 50) {
            emit("long high-cpu agent subprocess", $0)
          }
        }
      '
  '');

  fileSystems."/var/lib/tailscale" = {
    device = "/srv/agents-state/tailscale";
    fsType = "none";
    options = [
      "bind"
      "x-systemd.requires-mounts-for=/srv/agents-state"
    ];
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

  environment.systemPackages =
    cliTools
    ++ (with pkgs; [
      btrfs-progs
      claude-code
      codex
      chromium
      git
      htop
      jq
      lsof
      opencode
      tailscale
      tmux
      vim
    ]);

  environment.etc."gitconfig".text = ''
    [user]
      name = Nicolai Schmid
      email = nicolai@schmid.uno
    [init]
      defaultBranch = main
  '';

  programs.zsh.enable = true;
  users.defaultUserShell = pkgs.zsh;

  programs.nix-ld.enable = true;
  programs.nix-ld.libraries = with pkgs; [
    stdenv.cc.cc.lib
    zlib
    zstd
    openssl
    curl
    icu
    libgcc
    glib
    nss
    nspr
    atk
    at-spi2-atk
    at-spi2-core
    cups
    dbus
    expat
    cairo
    pango
    gdk-pixbuf
    gtk3
    libdrm
    libxkbcommon
    mesa
    libgbm
    systemd
    alsa-lib
    fontconfig
    freetype
    libGL
    libx11
    libxcomposite
    libxdamage
    libxext
    libxfixes
    libxrandr
    libxrender
    libxtst
    libxi
    libxcb
    libxscrnsaver
    libxshmfence
  ];

  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };

  time.timeZone = "Europe/Berlin";
  system.stateVersion = "25.11";
}
