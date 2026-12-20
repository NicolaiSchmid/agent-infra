# agent-infra

NixOS infrastructure for a portable, beefy agent workstation.

This repo defines the machines that run Nicolai's long-lived AI coding setup:
T3 Code, Codex, Claude, Hermes, GitHub auth/cache state, and the working
directories those agents operate in.

## Shape

```text
black   Hetzner bare-metal host
  └─ atlas   NixOS VM for agent workloads
       ├─ t3code
       ├─ hermes
       ├─ codex / claude
       └─ /srv/agents-state

forge   Apple-silicon macOS build host
  ├─ native T3 Code over Tailscale
  └─ native macOS/iOS GitHub Actions runners
```

`black` is intentionally boring: RAID/NixOS, SSH, Tailscale, libvirt, and UDP
forwarding into the VM. Since 2026-10-30 it also runs a capped demo of the
client-data stack (self-hosted Convex, Garage, E2B, Traefik;
`hosts/black/client-data.nix`), which moves to its own server before it
holds client data.

`atlas` is where the work happens. It imports the shared agent environment from
`dotfiles-nix`, owns the persisted state volume, and runs the agent services.
The VM layer keeps the setup cloneable and movable without tying the workstation
directly to one provider or physical install.

`forge` runs T3 Code and the self-hosted macOS/iOS GitHub Actions runners.
Linux CI for `NicolaiSchmid/*` and `apex-cc` runs on Ubicloud managed runners
(`runs-on: ubicloud-standard-N` in each workflow), not on these machines.
macOS jobs run on Forge through each repository's `MACOS_RUNS_ON` variable,
which is set by hand (see `runbooks/forge.md`).

### Naming

- **Black** is the physical host.
- **Atlas** is the only agent VM and runs all agent workloads.
- **Domovoi** is the logical name of the Hermes assistant. It is not a separate
  VM or server: the `hermes` Docker container runs inside Atlas.
- Historical Tailscale devices named `domovoi` and `t3code` belong to the
  retired `one`/Domovoi environment. Current administration goes through
  `black`, `atlas`, and the dedicated `atlas-t3code` UI node.

## What Lives Here

- `hosts/black/` - bare-metal host, disks, libvirt, Atlas VM definition, network forwarding
- `hosts/atlas/` - agent VM, state mounts, Tailscale nodes, T3/Hermes overrides
- `hosts/forge/` - macOS build host, T3 Code, and macOS runner foundations
- `modules/keys.nix` - public SSH keys
- `secrets/` - SOPS notes and encrypted runtime secrets
- `runbooks/` - bootstrap and migration procedures

The repo is public by design. Secrets and mutable runtime data stay out of Git.

## State Model

Durable agent state lives under:

```text
/srv/agents-state
```

Important subtrees include:

- `nicolai/` - user home, CLI auth, caches, shell config
- `t3code/` - T3 Code base dir
- `workspace/` - checked-out working repos and agent worktrees
- `hermes/data/` - Hermes runtime data
- `secrets/` - local secret material mounted into services

Hermes is built from `NousResearch/hermes-agent` by `hermes-image.service` and
runs as one `hermes-agent:latest` container under `hermes.service`. That
container runs both the gateway and dashboard. Its shell backend connects to
Atlas as `nicolai` over loopback SSH, so commands use Atlas's Nix-managed
toolchain and workspace rather than the container filesystem.

The dashboard listens on port `9119` inside Atlas. `hermes-serve.service` owns
its intended Tailscale Serve route, but Serve configuration is mutable; confirm
the live route with `ssh atlas 'tailscale serve status'` instead of assuming an
old `domovoi` hostname still points to it.

Atlas also includes a small `gh` wrapper for T3 Code that collapses repeated
`gh pr list --head ...` polling into a per-repo REST cache. This keeps T3's PR
status checks from burning GitHub GraphQL quota.

## Common Commands

Validate the flake:

```bash
nix flake check --no-build
```

Install `black` from Hetzner rescue:

```bash
nix run github:nix-community/nixos-anywhere -- \
  --flake .#black \
  root@65.109.71.108
```

Build/install initial Atlas VM images on `black`:

```bash
nix run github:NicolaiSchmid/agent-infra#install-atlas -- \
  --replace-root \
  --replace-state \
  --start
```

Rebuild `black`:

```bash
nixos-rebuild switch --flake github:NicolaiSchmid/agent-infra#black
```

Then check that the system bus survived the switch
([runbook](runbooks/black-dbus-after-switch.md)):

```bash
ssh root@black 'timeout 10 busctl --timeout=5 list | head -3; timeout 10 loginctl --no-pager list-sessions; systemctl is-system-running'
```

Rebuild `atlas`:

```bash
nixos-rebuild switch --flake github:NicolaiSchmid/agent-infra#atlas --target-host root@atlas
```

## Operational Rule

Do not casually restart `t3code`, Hermes, Codex, Claude, or their subprocesses.
They may be carrying active work. Config changes that affect service
environment, PATH, or runtime mounts should be applied in a planned window.

`nixos-rebuild switch` therefore never restarts `t3code` on atlas
(`restartIfChanged = false`). After a rebuild that changed the unit (launcher
pin, environment, PATH), finish the rollout with `systemctl restart t3code`
on atlas once no agent work is in flight.

Atlas, Black and Forge use the restart-aware T3 service launcher. Nix owns the
service definition and protocol-3 launcher; T3 owns the active child version in
`runtime/service-state.json`. The first adoption seeds a checksum-pinned release
and backs up existing SQLite files and settings under
`runtime/pre-launcher-backup.*`. Subsequent starts preserve the selected runtime
and any pending update/rollback. The bootstrap enables automatic thread recovery;
project-specific overrides can still opt out. Background commands and native
subagents can be cancelled even when their parent thread resumes.

Use the in-app updater for subsequent T3 server updates. Do not run `t3 service
install` or `t3 update` against these Nix-managed services: those commands may
install or rewrite an upstream user service. Nix updates to the provider CLIs
and service environment still require a planned restart. Nix generation rollback
does not roll back the T3-selected runtime or its migrated database.

The [fleet update runbook](runbooks/agent-fleet-update-2026-11-16.md) gives the
Mac-run build, switch, restart and verification commands for all four machines.

Agent temp on atlas is `TMPDIR=/srv/agents-state/tmp` (state disk, aged after
10 days); the root-disk `/tmp` is aged after 2 days and cleaned on boot. See
`hosts/atlas/configuration.nix` for the 2026-09-28 root-disk-full incident.

For a quick topology and health check:

```bash
ssh root@black 'virsh list --all'
ssh atlas 'systemctl is-active t3code hermes hermes-serve'
ssh atlas 'docker ps --filter name=hermes'
```

## Runbooks

- [Bootstrap](runbooks/bootstrap.md)
- [Forge operations](runbooks/forge.md)
- [Native Hovod on Forge](runbooks/hovod-forge.md)
- [Atlas I/O priorities and build sweep](runbooks/atlas-build-sweep.md)
- [Client-data stack demo on black (Convex, Garage, E2B, Traefik)](runbooks/black-client-data-demo.md)
- [Historical: one/domovoi to black/atlas migration](runbooks/one-to-black-migration.md)
- [Phone SBC on black](runbooks/black-phone-sbc.md)
- [Black: check the system bus after every switch](runbooks/black-dbus-after-switch.md)
- [Hosted workflow runner on black (E5)](runbooks/black-hosted-runner.md)
- [Agent source, builder and artifact store on black (A1)](runbooks/black-agent-source.md)
- [Hosted runner live acceptance, 2026-11-21](runbooks/hosted-runner-acceptance-2026-11-21.md)
- [Personal messages on black (Synapse, Signal and WhatsApp bridges)](runbooks/black-messages.md)
- [Admin access log to the IONOS Object Lock bucket (DSFA R2)](runbooks/admin-access-log.md)
- [Convex keys on black: holders, read-only log key, residuals](runbooks/convex-scoped-keys.md)
- [Secrets](secrets/README.md)
