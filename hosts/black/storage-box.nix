# Product recovery only; never reads Atlas disks or live Convex SQLite/Garage.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.productBackup;
  names = builtins.attrNames (import ./convex/deployments.nix).deployments;
  # Per deployment: its agent source repository and its artifact store
  # (hosts/black/agent-source.nix), each only where one is declared.
  agentArgs =
    lib.genAttrs (lib.unique (builtins.attrNames cfg.agentSourceRepositories ++ builtins.attrNames cfg.agentArtifactStores))
    (name:
      lib.optionals (cfg.agentSourceRepositories ? ${name}) ["--agent-source" cfg.agentSourceRepositories.${name}]
      ++ lib.optionals (cfg.agentArtifactStores ? ${name}) ["--agent-artifacts" cfg.agentArtifactStores.${name}]);
  # The Borg/SSH environment both runners share; one lock, so only one Borg
  # job reaches the repository at a time.
  borgEnvironment = ''
    export BORG_REPO=${lib.escapeShellArg cfg.repository}
    export BORG_PASSCOMMAND="cat /run/secrets/product-backup/passphrase"
    export BORG_RSH="ssh -i /run/secrets/product-backup/writer-key -p 23 -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=${pkgs.writeText "storage-box-known-hosts" cfg.knownHosts}"
    export BORG_REMOTE_PATH=borg-1.4
    export PRODUCT_BACKUP_SOURCE_REVISION=${lib.escapeShellArg (
      if config.system.configurationRevision == null
      then "unknown"
      else config.system.configurationRevision
    )}
    export BORG_CACHE_DIR=/var/lib/product-backup/cache
    export BORG_SECURITY_DIR=/var/lib/product-backup/security
  '';
  # One recipient per line; age seals every payload to all of them, so any
  # one private identity decrypts it.
  recipient = lib.optionalString (cfg.publicRecipients != []) "--age-recipient-file ${pkgs.writeText "product-backup-public-recipients" (lib.concatMapStrings (r: lib.removeSuffix "\n" r + "\n") cfg.publicRecipients)}";
  runner = pkgs.writeShellApplication {
    name = "product-backup";
    runtimeInputs = [pkgs.borgbackup pkgs.age pkgs.git pkgs.openssh pkgs.python3 pkgs.util-linux config.virtualisation.docker.package pkgs.systemd];
    text = ''
      extra=()
      case "$1" in
        ${lib.concatStrings (lib.mapAttrsToList (name: args: "${name}) extra=(${lib.escapeShellArgs args}) ;;\n") agentArgs)}
      esac
      ${borgEnvironment}
      exec flock -w 7200 /var/lib/product-backup/lock python3 ${../../scripts/storage-box/backup.py} "$@" "''${extra[@]}" --capture-runtime ${recipient} --state /var/lib/product-backup --secrets /var/lib/client-data/secrets --config ${../..}
    '';
  };
  # `product-backup-executor-db <instance> <dump.sql.gz>`, run by
  # executor-db-<instance>-backup (executor-db.nix) after its Garage upload:
  # archive series executor-db-<instance>, receipt beside the Convex ones.
  executorDbRunner = pkgs.writeShellApplication {
    name = "product-backup-executor-db";
    runtimeInputs = [pkgs.borgbackup pkgs.age pkgs.openssh pkgs.python3 pkgs.util-linux];
    text = ''
      ${borgEnvironment}
      exec flock -w 7200 /var/lib/product-backup/lock python3 ${../../scripts/storage-box/backup.py} executor-db "$@" ${recipient} --state /var/lib/product-backup --secrets /var/lib/client-data/secrets
    '';
  };
  # `product-backup-data-db <instance> <directory of <ns>.sql.gz>`, run by
  # data-db-<instance>-backup (data-db.nix) after its Garage upload: one
  # archive of every namespace's dump, series data-db-<instance>.
  dataDbRunner = pkgs.writeShellApplication {
    name = "product-backup-data-db";
    runtimeInputs = [pkgs.borgbackup pkgs.age pkgs.openssh pkgs.python3 pkgs.util-linux];
    text = ''
      ${borgEnvironment}
      exec flock -w 7200 /var/lib/product-backup/lock python3 ${../../scripts/storage-box/backup.py} data-db "$@" ${recipient} --state /var/lib/product-backup --secrets /var/lib/client-data/secrets
    '';
  };
  # Receipts the hourly health check expects: every Convex deployment, every
  # executor database instance and every data database instance.
  executorDbNames = map (n: "executor-db-${n}") (builtins.attrNames (import ./executor-db/instances.nix).instances);
  dataDbNames = map (n: "data-db-${n}") (builtins.attrNames (import ./data-db/instances.nix).instances);
in {
  options.services.productBackup = {
    enable = lib.mkEnableOption "encrypted Storage Box product backups (requires provisioned repository)";
    publicRecipients = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "Optional age or SSH public recipients, each able to decrypt alone; keep their private keys off the writer";
    };
    agentSourceRepositories = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {};
      description = "Deployment name to the agent source repository bundled into its backup";
    };
    agentArtifactStores = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {};
      description = "Deployment name to the artifact store whose referenced bundles go into its backup";
    };
    repository = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "ssh://dedicated-subaccount@host:23/./repo";
    };
    knownHosts = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = "Out-of-band verified [host]:23 SSH host key";
    };
  };
  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.hasPrefix "ssh://" cfg.repository && lib.hasInfix ":23/./" cfg.repository && cfg.knownHosts != "";
        message = "Provision Storage Box repository and verified host key first";
      }
    ];
    sops.secrets = lib.genAttrs ["product-backup/writer-key" "product-backup/passphrase"] (_: {
      mode = "0400";
      sopsFile = ../../secrets/product-backup.yaml;
    });
    sops.useSystemdActivation = true;
    system.build.productBackupRunner = runner;
    system.build.productBackupExecutorDbRunner = executorDbRunner;
    system.build.productBackupDataDbRunner = dataDbRunner;
    environment.systemPackages = [runner executorDbRunner dataDbRunner];
    systemd.tmpfiles.rules = ["d /var/lib/product-backup 0700 root root -"];
    # Reports both checks to June's prod deployment on every run, firing or
    # resolved (scripts/june-alert.py); June dedupes, writes the text and
    # alerts its staff. Reads only local receipts and the runner key file.
    systemd.services.product-backup-health = {
      description = "Report absent, stale or bundle-incomplete off-host product backup to June";
      after = ["network-online.target"];
      wants = ["network-online.target"];
      serviceConfig = {
        Type = "oneshot";
        UMask = "0077";
      };
      path = [pkgs.python3];
      script = ''
        # Bit 1: missing or stale backup. Bit 2: the latest archive lacks
        # referenced hosted-workflow bundles; the backup itself succeeded.
        status=0
        python3 ${../../scripts/storage-box/health.py} /var/lib/product-backup ${lib.concatStringsSep " " (names ++ executorDbNames ++ dataDbNames)} || status=$?
        delivery=0
        report() {
          python3 ${../../scripts/june-alert.py} june-prod "$1" "" "$2" || delivery=1
        }
        if (( status & 1 )); then report product-backup firing; else report product-backup resolved; fi
        if (( status & 2 )); then report product-backup-bundles firing; else report product-backup-bundles resolved; fi
        if (( status != 0 || delivery != 0 )); then
          exit 1
        fi
      '';
    };
    systemd.timers.product-backup-health = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "10min";
        OnUnitActiveSec = "1h";
      };
    };
  };
}
