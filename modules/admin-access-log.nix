# Admin access log (DSFA R2 of the June DSFA in NicolaiSchmid/june): every
# admin access and every change on a June server goes to a store outside the
# server that only accepts new entries and that even the administrator cannot
# delete: an IONOS Object Storage bucket with Object Lock in COMPLIANCE mode,
# 90 days default retention (decision of Nicolai Schmid, 2026-12-16). This
# host holds only a write-only key for the bucket's `host/` prefix; June's
# Convex writes its own operator entries under `june/`.
#
# What is logged: SSH logins over sshd and Tailscale SSH (success and
# failure), sudo and su, every command run with euid 0 from a login session
# (auditd execve), and NixOS system switches. Everything is read from the
# journal, so one cursor covers all sources and the 180-day journal
# (log-retention.nix, within journald's size cap) bridges an outage of the
# store. Bucket setup, key provisioning, verification and the event format:
# runbooks/admin-access-log.md.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.adminAccessLog;
  # Commands from a login session only: auid is set by pam_loginuid at login
  # and inherited, and stays unset (4294967295) for everything systemd,
  # Docker or a timer starts, the shipper included. Without this filter the
  # host's containers alone would flood the log.
  execRule = arch: "-a always,exit -F arch=${arch} -S execve -S execveat -F euid=0 -F auid!=4294967295 -k admin_exec";
in {
  options.services.adminAccessLog = {
    enable = lib.mkEnableOption "shipping admin access and changes to the append-only log bucket";
    endpoint = lib.mkOption {
      type = lib.types.str;
      example = "https://s3.eu-central-3.ionoscloud.com";
      description = "S3 endpoint of the log bucket, path-style";
    };
    region = lib.mkOption {
      type = lib.types.str;
      example = "eu-central-3";
      description = "SigV4 region of the endpoint";
    };
    bucket = lib.mkOption {
      type = lib.types.str;
      description = "Bucket created with Object Lock (COMPLIANCE, default retention)";
    };
    credentialsFile = lib.mkOption {
      type = lib.types.str;
      default = "/root/admin-access-log/host-writer.env";
      description = ''
        Root-only file with AWS_ACCESS_KEY_ID= and AWS_SECRET_ACCESS_KEY=
        lines: the host's write-only key (s3:PutObject on host/* only).
        Provisioned out of band, never in Git or the Nix store.
      '';
    };
    recipient = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "age1…";
      description = ''
        MODUS's public age recipient. Every object is encrypted to it before
        upload, so the bucket holds ciphertext only; the identity that opens
        it stays in the password manager and is used only for an extract.
        The same recipient June's Convex holds (ADMIN_ACCESS_LOG_AGE_RECIPIENT).
      '';
    };
    retentionDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 90;
      description = ''
        Days of the COMPLIANCE lock each upload asks for, the same days as the
        bucket's default (NicolaiSchmid/june shared/admin-access/retention.json).
      '';
    };
    firstRunSince = lib.mkOption {
      type = lib.types.ints.positive;
      default = 86400;
      description = "Seconds of journal history the first run (no cursor yet) ships";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.hasPrefix "https://" cfg.endpoint && cfg.region != "" && cfg.bucket != "";
        message = "services.adminAccessLog needs an https endpoint, a region and a bucket";
      }
      {
        assertion = cfg.recipient != null && builtins.match "age1[02-9ac-hj-np-z]{58}" cfg.recipient != null;
        message = "services.adminAccessLog needs MODUS's age recipient (age1…)";
      }
    ];

    # auditd takes the records from the kernel so they stay out of the kernel
    # log, but writes no file: the journal (which journald's audit socket
    # fills) is the one local copy, subject to the same rotation as every host
    # log. auditd's file rotates by size only and would keep a quiet host's
    # records longer.
    security.auditd = {
      enable = true;
      settings.write_logs = "no";
    };
    security.audit = {
      enable = true;
      # A root shell during a rebuild can exec thousands of processes a
      # second; the kernel holds this many records before it drops one.
      backlogLimit = 8192;
      # 32-bit execve is a separate syscall table on x86_64; listing it
      # closes that bypass. aarch64 kernels here have no 32-bit compat.
      rules = [(execRule "b64")] ++ lib.optional pkgs.stdenv.hostPlatform.isx86_64 (execRule "b32");
    };

    systemd.services.admin-access-log-ship = {
      description = "Ship admin access and changes to the append-only log bucket";
      after = ["network-online.target"];
      wants = ["network-online.target"];
      path = [pkgs.python3 pkgs.curl pkgs.age config.systemd.package];
      serviceConfig = {
        Type = "oneshot";
        # Reads the journal through the group, never as root.
        DynamicUser = true;
        SupplementaryGroups = ["systemd-journal"];
        LoadCredential = ["writer.env:${cfg.credentialsFile}"];
        StateDirectory = "admin-access-log";
        StateDirectoryMode = "0700";
        UMask = "0077";
        ExecStart = lib.escapeShellArgs [
          "${pkgs.python3}/bin/python3"
          "-I"
          "${../scripts/admin-access-log/ship.py}"
          "--state"
          "/var/lib/admin-access-log"
          "--credentials"
          "%d/writer.env"
          "--host"
          config.networking.hostName
          "--endpoint"
          cfg.endpoint
          "--region"
          cfg.region
          "--bucket"
          cfg.bucket
          "--recipient"
          (toString cfg.recipient)
          "--retention-days"
          (toString cfg.retentionDays)
          "--first-run-since"
          (toString cfg.firstRunSince)
        ];
        TimeoutStartSec = "10min";
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        NoNewPrivileges = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
        CapabilityBoundingSet = "";
        MemoryMax = "512M";
      };
    };

    systemd.timers.admin-access-log-ship = {
      description = "Ship admin access and changes every minute";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "1min";
        AccuracySec = "5s";
      };
    };
  };
}
