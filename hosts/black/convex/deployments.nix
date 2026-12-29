# The self-hosted Convex deployments on black, read by convex.nix (one
# backend per entry) and routes.nix (which projects may route to which
# deployment). Adding a deployment: runbooks/black-client-data-demo.md.
#
# Every setting a deployment does not share with the template
# (convex/compose.yaml) lives in its entry here, and `nixos-rebuild switch`
# is the only way it reaches black (convex.nix removes hand-made systemd
# overrides on activation). Per entry:
# - cloudPort, sitePort, memory, cpus, pids: required (pids is the
#   container's pids_limit; a sliced entry's slice gets twice that);
# - image: replaces the template's backend image;
# - environment: added to or replacing the template's backend environment;
# - slice: runs the backend in its own <slice>.slice with the entry's memory,
#   cpus and pids as hard limits, outside the shared client-data slice
#   (client-data.nix).
{
  # One hostname per origin under this domain, each with its own DNS
  # record in NicolaiSchmid/dns (no wildcard).
  baseDomain = "convex.modusservice.com";
  deployments = {
    june-dev = {
      cloudPort = 13210;
      sitePort = 13211;
      # 4G in its own slice since 2026-12-16: at 768m inside client-data a
      # `convex deploy` of June main OOM-killed the backend twice
      # (2026-12-15), so dev ran old code. Its own slice keeps a dev deploy
      # from starving the gateway and E2B containers that share client-data.
      memory = "4G";
      cpus = "1";
      pids = 256;
      slice = "junedev";
    };
    june-prod = {
      cloudPort = 13220;
      sitePort = 13221;
      # The production bundle and stopped-checkpoint recovery passed under
      # these bounds on 2026-11-03. 8G since 2026-11-05: at 4G the backend sat
      # at its ceiling within hours of a restart (4.2 GB anonymous, 6,756 hits
      # on memory.max), every function ran into Convex's 1 s limit and
      # junepartner.com's chat failed. Atlas gave up 5 GiB for it (libvirt.nix).
      # 12G since 2026-11-19: at 8G the backend idled at 5.4 GB and the slice
      # OOM-killed it during a deploy push (10:05 UTC), failing the deploy and
      # dropping every client connection. Atlas gave up another 4 GiB.
      memory = "12G";
      # 3 since 2026-12-28: at 2 the backend averaged 0.57 cores over 120 s
      # but was throttled in 15% of CFS periods, when the per-minute bursts of
      # scheduler mutations hit the quota.
      cpus = "3";
      pids = 256;
      slice = "juneprod";
      # The callback transport fix (patches/convex-callback-headers): source
      # 46334ae, build 41885580642, isolated acceptance 41891541466,
      # digest-preserving publication 41893296684. Only by registry digest
      # (scripts/june-callback-build/README.md).
      image = "ghcr.io/nicolaischmid/june-convex-backend@sha256:fc6f1b18d8e4ed81b9f77dffe131bc58c333c85557f51501324418fd6a2eb2bb";
      environment = {
        # Headroom for reactive sidebar queries under shared-host load.
        DATABASE_UDF_USER_TIMEOUT_SECONDS = "5";
        # User ceiling 1800s; local executor has another 5s of system overhead.
        NODE_ACTION_USER_TIMEOUT_SECS = "1800";
        # Keep the HTTP request envelope above the 1805s executor deadline.
        HTTP_SERVER_TIMEOUT_SECONDS = "2100";
        # The Node executor (local.cjs) inherits the backend's environment.
        # Its default heap limit (2240 MiB with this image's Node 24) ran out
        # during a deploy's analyze on 2026-11-13. Only modestly above it: the
        # backend itself peaks near 5.4 GB anonymous, and the slice OOM-killed
        # the whole backend at that level four times from 2026-11-08 to
        # 2026-11-13, so a 4 GB heap would not fit in 8G. The slice is 12G since
        # 2026-11-19; the heap limit stays until a deploy needs more.
        NODE_OPTIONS = "--max-old-space-size=2560";
        # Two glibc malloc arenas instead of one per thread (91 threads on 16
        # CPUs). From 2026-12-01 to 2026-12-12 the backend grew about 40 MB/min
        # after every restart into fully used 64 MB per-thread arenas (8.0 GB
        # private heap, no jemalloc in the binary) until the nightly backup's
        # export pushed the slice past 12G: OOM kills 12-07, 12-08, 12-10 and
        # 12-12 around 02:35-03:00 UTC, and 12-11 during a deploy push.
        MALLOC_ARENA_MAX = "2";
        # Web chat turns run as scheduled actions since the detached-turns
        # change (june .plans/2026-12-12-turn-lifecycle-state-machine.md) and
        # hold a scheduler slot for their whole length. At the default 8, eight
        # long turns would queue titles, stream collection and approval
        # continuations behind them; 32 stays below the V8 action ceiling.
        SCHEDULED_JOB_EXECUTION_PARALLELISM = "32";
        # Pinned so an image bump cannot lower the turn ceiling below the
        # Node executor's 1800 s.
        V8_ACTION_USER_TIMEOUT_SECS = "1800";
        # Prometheus /metrics for the status checker's collector
        # (metrics.nix); Traefik denies the path on every public host
        # (traefik/dynamic/metrics-deny.yml).
        DISABLE_METRICS_ENDPOINT = "false";
      };
    };
    # The MODUS AI token gateway. 1536m since 2026-11-09: its Node actions
    # read PDFs and decode scanned pages for OCR in this container, and one
    # 12-page 300 dpi scan took gateway-dev past 512m (modus repository,
    # .plans/2026-11-09-gateway-file-parser.md).
    modus-gateway-dev = {
      cloudPort = 13230;
      sitePort = 13231;
      memory = "1536m";
      cpus = "0.5";
      # 2026-12-29: 28 (dev) and 41 (prod) at most over 3 h; none was set.
      pids = 256;
    };
    modus-gateway-prod = {
      cloudPort = 13240;
      sitePort = 13241;
      memory = "1536m";
      cpus = "1";
      pids = 256;
      # Prometheus /metrics for the status checker, as for june-prod.
      environment.DISABLE_METRICS_ENDPOINT = "false";
    };
    # modus-dev and modus-prod (13250-13261) were retired empty on 2026-11-05:
    # the MODUS site's backend moved into June's (modus repository,
    # .plans/2026-11-02-modus-shared-convex.md). Their exports stay on black
    # in backups/modus-retirement-20261105.
  };
}
