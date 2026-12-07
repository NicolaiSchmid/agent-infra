# Native Hovod on Forge

Hovod v1.0.4 runs natively on the M4; no Docker/Lima is involved. Node 22,
MariaDB, Redis, Garage, FFmpeg and the independent userspace tailscaled come
from the locked nixpkgs. `hosts/forge/hovod-package.nix` fetches upstream commit
`333683eda7ca961384d26adaef71d68805145197`, applies Lawn's progressive and
VideoToolbox patches, and runs the four workspace builds with locked npm
inputs. `system.build.hovod` and `system.build.hovodRuntime` can be built alone.

## Install and first login

Merge the Lawn patch PR, then this infrastructure PR using merge commits.
From your Mac, in a planned Forge deployment window (a system switch can also
reload existing changed services), deploy the reviewed agent-infra revision:

```sh
ssh -t nschmid10049@forge \
  'sudo /run/current-system/sw/bin/darwin-rebuild switch --flake github:NicolaiSchmid/agent-infra/REVIEWED_INFRA_REV#forge'
```

This is the remote equivalent of the checked-out switch in `runbooks/forge.md`.
The sudo password must be entered by the operator. The activation script
creates root-only secrets once; it never replaces existing secrets. There is
no auth key in Git and no change to the Tailscale.app-owned `forge` node.

The `hovod-serve` launchd job runs `tailscale up --hostname=hovod` and logs its
interactive login URL. Read the URL and open it to enroll the **new** node:

```sh
ssh -t nschmid10049@forge 'sudo tail -f /var/log/hovod/serve.error.log /var/log/hovod/serve.log'
```

Approve `hovod` in the intended tailnet. Enable tailnet HTTPS certificates if
Tailscale requests it. No Funnel is configured. If the automatic login attempt
exited, run this on Forge and follow the printed link:

```sh
sudo hovod-service serve
```

After login the job configures HTTPS Serve on port 443, proxying the loopback
gateway. Verify the node name and HTTPS routing:

```sh
sudo /run/current-system/sw/bin/nix shell nixpkgs#tailscale -c tailscale \
  --socket=/Users/Shared/hovod/tailscale/tailscaled.sock status
sudo /run/current-system/sw/bin/nix shell nixpkgs#tailscale -c tailscale \
  --socket=/Users/Shared/hovod/tailscale/tailscaled.sock serve status
curl -fsS https://hovod.takaya-buri.ts.net/health
```

Expected hostname: **https://hovod.takaya-buri.ts.net**. Serve refuses to expose
a different DNS name (for example `hovod-1` after a naming collision); resolve
the collision in Tailscale first. Restrict TCP 443 access in tailnet policy as
appropriate. People in another Tailscale account need this **hovod node shared
with them in the Tailscale admin**, plus permission to reach its HTTPS port.
Hovod invitations alone do not grant network access.

## First owner and invitations

Open the dashboard and register your first account. It becomes owner of its
organization. Upstream allows each open signup to create an organization; it
does not make the first signup a global administrator. **Registration does not
close automatically after the first owner registers.** Register before sharing
the node, then run these exact commands immediately after the owner registers:

```sh
sudo /usr/bin/sed -i '' 's/^REGISTRATION_ENABLED=true$/REGISTRATION_ENABLED=false/' \
  /Users/Shared/hovod/private/runtime.env
sudo launchctl kickstart -k system/org.nixos.hovod-api
```

Create invitations from your organization in the dashboard. Email is not
configured; copy the invitation links. Existing invite acceptance works with
registration disabled. `REGISTRATION_ALLOWED_DOMAINS=example.com` can be added
to the same env before an explicitly planned signup window. Never paste the
env file into a ticket or terminal transcript.

## Services and data

All app/data processes run as `_hovod` (uid/gid 497). The root launchers read
`/Users/Shared/hovod/private/runtime.env` (root:wheel, 0600), drop supplementary
groups, gid and uid, then exec the service. Secrets never enter the Nix store.
The state root and `garage/` parent remain root-owned; the service owns only
`garage/meta`, `garage/data` and the other declared data directories. Activation
opens every directory component with `O_NOFOLLOW` and changes permissions through
its descriptor, never by following a service-controlled path. It rejects symlinks
in all initialized paths. The Garage config is root-written and service-readable.
Only the separate tailscaled/Serve launcher retains root. It uses its own
state/socket below `/Users/Shared/hovod/tailscale`, not the app's system node.

Launchd starts jobs concurrently; readiness gates establish this order:
MariaDB + Redis + Garage → idempotent storage initialization → API/migrations →
worker + gateway → Serve. Long-running jobs restart on exit, and initialization
and Serve jobs retry failures. MariaDB initializes without TCP until its root
and app credentials are installed. Redis requires a generated password.

| Listener | Purpose |
| --- | --- |
| `127.0.0.1:3307` | Hovod MariaDB, independent data dir |
| `127.0.0.1:6380` | authenticated Redis/AOF |
| `127.0.0.1:3900` | signed Garage S3 API |
| `127.0.0.1:3901` | authenticated Garage RPC |
| `127.0.0.1:3902` | Garage website, never directly exposed |
| `127.0.0.1:3903` | token-authenticated Garage admin API, provisioning only |
| `127.0.0.1:3905` | Hovod API and built dashboard |
| `127.0.0.1:3910` | streaming HTTP gateway for Serve |

HTTPS paths on `hovod`:

- `/`, `/v1/...`, `/watch/...`, `/embed/...`: Hovod API/dashboard/player.
- `/vod/playback/...` and `/vod/settings/...`: GET/HEAD-only playback and logos.
  The gateway strips `/vod`, supplies Garage's fixed bucket website Host, and
  rejects other prefixes, path traversal and writes. Unpredictable playback
  links are readable by anyone who can reach the node, matching Hovod sharing.
- `/hovod-vod/...`: Garage validates SigV4 for browser PUT/GET/HEAD. The gateway
  preserves the complete signed path/query and sets Host to the public hostname.
  Unsigned source reads are denied. Multipart creation/completion goes through
  the authenticated Hovod API; each presigned part PUT uses this same route.

`S3_ENDPOINT` is loopback. `S3_PUBLIC_ENDPOINT` and `APP_URL` use HTTPS at the
node root; `S3_PUBLIC_BASE_URL` is that root plus `/vod`. This avoids leaking
loopback URLs to browsers and avoids breaking SigV4 with a stripped S3 prefix.
`S3_PUBLIC_ACL=false`: Garage's website supplies read access through the guarded
route. `AWS_REQUEST_CHECKSUM_CALCULATION=WHEN_REQUIRED` prevents the AWS SDK
from presigning an empty-body CRC32 for a later nonempty browser upload.

### Disk budget and encoding

Budget **100 GB maximum operational use** on the shared internal disk: Garage
has an enforced 60 GB bucket quota (originals plus all output), allow up to
30 GB for uploads/scratch and 10 GB for databases/logs. Layout capacity is a
placement hint; the bucket quota is the object limit. This is not a dedicated
APFS volume quota. Keep at least 40 GiB free; the gateway rejects new PUTs with
507 below that reserve. Concurrent uploads can overshoot the reserve, so
monitor `df` and the state directory and pause ingestion if scratch grows.
Delete assets through Hovod (not by deleting Garage files). Two concurrent
worker jobs and four CPU filter threads per job leave room for Forge's runners.

```sh
df -h /Users/Shared/hovod
sudo du -sh /Users/Shared/hovod/{garage,mysql,redis,uploads,work}
sudo tail -n 100 /var/log/hovod/worker.log
```

The VT path uses `-hwaccel videotoolbox`, `-hwaccel_output_format videotoolbox_vld`
and `scale_vt` for unrotated H.264/HEVC SDR sources. HDR/rotated/other codec
sources take CPU filters after decode. Encode uses `h264_videotoolbox`,
`-allow_sw 0`, rung `-b:v/-maxrate/-bufsize`, profile/level and `-bf 0`.
`-force_key_frames expr:gte(t,n_forced*6)` and `-g round(fps*6)` align HLS.
HLG/PQ retains upstream's zscale/hable/BT.709 path. libx264 is the shared patch's
default; only Forge's runtime env opts into VT. Set `HOVOD_VIDEO_ENCODER=libx264`
and restart the worker for a CPU fallback. Pause new jobs before a worker
restart; BullMQ can recover interrupted jobs but it restarts the rendition work.

## Logs and troubleshooting

```sh
sudo launchctl print system/org.nixos.hovod-api
sudo launchctl print system/org.nixos.hovod-worker
sudo tail -f /var/log/hovod/{api,worker,garage,storage-init,gateway}.log
sudo tail -f /var/log/hovod/{api,worker,garage,serve}.error.log
```

Each job has stdout and error files; a ten-minute launchd job retains seven compressed
rotations once a log reaches 10 MiB. Copy/truncate keeps service descriptors
valid and can lose a few concurrent log lines during rotation. Root-only logs can contain request metadata and login links;
do not publish raw logs. The generated runtime file also includes DB admin,
app DB, Redis, JWT, API-key pepper, Garage RPC/admin and S3 credentials. First-start
S3 key import uses the authenticated loopback admin API, with the key in the
request body and token in a header; no secret is passed in command-line arguments.
The admin port is never routed through the gateway or Tailscale Serve. Changing the
API-key pepper invalidates issued API keys. Do not regenerate this file against
existing databases or Garage metadata. Automatic root-password repair is
intentionally absent; restore the matching secrets from backup instead.

## Upgrades and verification

The shared source pin is in `hosts/forge/hovod/patches/source.json`. Lawn is a
private repository, so patches are vendored with exact commit and file hashes
rather than requiring credentials in a Nix fetcher. Refresh them from an
authenticated local Lawn checkout and reviewed immutable commit:

```sh
python3 hosts/forge/hovod/sync-patches.py /path/to/lawn FULL_LAWN_SHA
```

For upstream upgrades, bump the revision and source hash in `hovod-package.nix`,
refresh the patches and npm dependency hash as needed, and build on Forge:

```sh
nix build .#darwinConfigurations.forge.config.system.build.hovod --no-link -L
nix build .#darwinConfigurations.forge.system --no-link -L
node --test hosts/forge/hovod/gateway.test.mjs
```

Do not run full project checks on Atlas; use the PR's CI. Linux CI checks gateway
routing; macOS CI builds Forge's configuration including Hovod. Before switching,
back up state and repeat the synthetic acceptance in the companion
[verification record](hovod-forge-verification.md). Verify early 240p publication,
HLG, audio, browser playback, signed upload/download and segment IDRs. On Forge,
Lawn's `deployment/hovod/verify-hls.py` checks every segment's first keyframe with
ffprobe and IDR NAL type with FFmpeg trace_headers, plus cross-rung timestamps.

## Backup and rollback

The database, Garage metadata/data, Redis/AOF and matching runtime secrets are
one backup set. Garage is single-node, not redundant storage. Before upgrades,
wait for active jobs to finish and stop ingestion. For a consistent cold backup,
stop services without deleting state (running `bootout` prevents KeepAlive):

```sh
for job in serve gateway worker api storage-init garage redis mariadb; do
  sudo launchctl bootout system/org.nixos.hovod-$job || true
done
sudo /bin/sh <<'ROOT'
set -eu
umask 077
backup_dir=$(mktemp -d /Volumes/YOUR_ENCRYPTED_BACKUP/hovod.XXXXXX)
chmod 700 "$backup_dir"
tar -cpf "$backup_dir/hovod-state.tar" -C /Users/Shared hovod
printf 'Private backup directory: %s\n' "$backup_dir"
ROOT
```

Use a mounted encrypted backup destination with sufficient free space, not
another large copy on Forge's almost-full internal disk. Copy the running
agent-infra revision alongside it. The root shell sets `umask 077` **before**
creating the archive, inside a fresh root-owned 0700 directory, so the tar is
0600 throughout writing. The tar contains secrets; keep it private. Do not copy
it into a less restrictive directory.
To restart, bootstrap the installed plist for each job (dependencies will wait):

```sh
for job in mariadb redis garage storage-init api worker gateway serve; do
  sudo launchctl bootstrap system /Library/LaunchDaemons/org.nixos.hovod-$job.plist
done
```

For code rollback switch to the prior reviewed agent-infra revision. An upstream
migration may make old code incompatible: in that case stop these jobs again,
move the current Hovod state aside, restore the **entire** matching backup, and
switch to the saved revision. Any restore staging must also stay private from
its creation; after stopping the jobs, extract into a fresh root-owned directory:

```sh
sudo /bin/sh <<'ROOT'
set -eu
umask 077
restore_dir=$(mktemp -d /Users/Shared/hovod-restore.XXXXXX)
chmod 700 "$restore_dir"
tar -xpf /Volumes/YOUR_ENCRYPTED_BACKUP/hovod.REPLACE/hovod-state.tar -C "$restore_dir"
printf 'Private restore staging: %s\n' "$restore_dir"
ROOT
```

Keep the staging directory 0700 while inspecting and installing the restored
`hovod` tree. Never downgrade MariaDB's data format or mix an
old DB with new Garage metadata/secrets. Preserve Tailscale state when possible;
restoring its saved identity should not require sharing a new node.

## Future Lawn integration

No Lawn credential or deployment points here. To adopt this later, create a
scoped API key in the user's Hovod organization and provision it via Lawn's
secret management. Lawn's server must be able to reach this shared tailnet node;
its browsers must also reach the HTTPS playback hostname. A public Lawn site
cannot give off-tailnet viewers playback without a separately designed delivery
path. Do not add Funnel as a shortcut. Tower and black remain unchanged.
