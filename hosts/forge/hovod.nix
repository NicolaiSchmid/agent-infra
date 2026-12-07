{
  config,
  pkgs,
  lib,
  ...
}: let
  state = "/Users/Shared/hovod";
  hovod = import ./hovod-package.nix {inherit pkgs;};
  runtime = pkgs.writeShellScript "hovod-runtime" ''
    export PATH=${lib.makeBinPath [pkgs.bash pkgs.coreutils pkgs.openssl pkgs.python3 pkgs.jq pkgs.curl pkgs.nodejs_22 pkgs.mariadb pkgs.redis pkgs.garage pkgs.ffmpeg pkgs.tailscale]}:/usr/bin:/bin:/usr/sbin:/sbin
    export HOVOD_INITIALIZER=${./hovod/initialize.py}
    export HOVOD_KEY_PROVISIONER=${./hovod/provision-key.py}
    export HOVOD_APP=${hovod}/lib/hovod
    export HOVOD_GATEWAY=${./hovod/gateway.mjs}
    export HOVOD_RUNTIME="$0"
    exec ${pkgs.bash}/bin/bash ${./hovod/runtime.sh} "$@"
  '';
  daemon = name: oneshot: {
    command = "${runtime} ${name}";
    serviceConfig = {
      # The launcher reads root-only secrets then irreversibly drops to _hovod
      # before exec, except for the separate root-owned Tailscale node.
      UserName = "root";
      Umask = 63;
      RunAtLoad = true;
      KeepAlive =
        if oneshot
        then {SuccessfulExit = false;}
        else true;
      ThrottleInterval = 10;
      ExitTimeOut = 90;
      ProcessType = "Background";
      AbandonProcessGroup = false;
      StandardOutPath = "/var/log/hovod/${name}.log";
      StandardErrorPath = "/var/log/hovod/${name}.error.log";
    };
  };
in {
  users.knownUsers = ["_hovod"];
  users.knownGroups = ["_hovod"];
  users.groups._hovod.gid = 497;
  users.users._hovod = {
    uid = 497;
    gid = 497;
    description = "Hovod video service";
    home = "${state}/home";
    shell = "/usr/bin/false";
  };

  system.build.hovod = hovod;
  system.build.hovodRuntime = runtime;
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "hovod-service" ''exec ${runtime} "$@"'')
  ];
  system.activationScripts.postActivation.text = ''
    install -d -o root -g wheel -m 0700 /var/log/hovod
    ${runtime} init
  '';
  launchd.daemons =
    (lib.listToAttrs (map (name: {
      name = "hovod-${name}";
      value = daemon name (builtins.elem name ["storage-init" "serve"]);
    }) ["mariadb" "redis" "garage" "storage-init" "api" "worker" "gateway" "tailscaled" "serve"]))
    // {
      # Copy/truncate preserves launchd's captured descriptors, so log rotation
      # never restarts an encoder or leaves it writing into an unlinked old log.
      hovod-log-rotation = {
        command = "${pkgs.python3}/bin/python3 ${./hovod/rotate-logs.py}";
        serviceConfig = {
          UserName = "root";
          Umask = 63;
          RunAtLoad = true;
          StartInterval = 600;
        };
      };
    };
}
