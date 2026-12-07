# Lawn media worker on Forge

`hosts/forge/lawn-media-worker.nix` runs the OAuth-only encoder as the launchd
daemon `uno.lawn.media-worker`, as `nschmid10049` at boot. It uses VideoToolbox
for video ladders, with JPEG posters and storyboards rendered on Forge too.

No Convex admin key, API key or S3 credential lives on Forge. Runtime state stays
in `~/Library/Application Support/lawn-media-worker/oauth.json` (0600, rotated
atomically under a process lock). Logs stay in `~/Library/Logs/lawn-media-worker/`.
Revoke a grant in Lawn Team settings → Connected apps. The user must approve a new
device grant whenever scope requirements expand; this PR does not grant itself access.

## Default video compute rollout (review + grid support)

The updated daemon advertises `media.review,media.proxy,media.thumbnails` and claims
immediately (`--fallback-after 0`). Tower runs the same OAuth worker with a
120-second delay. All originals, preview outputs and playback stay on Tower.
The worker only receives signed original GET and staging PUT URLs. Queue shows
last heartbeat even when idle; sleeping Forge is safe because leases expire.

This revision vendors the exact Lawn commit in `source.json`, including the shared
`convex/mediaThumbnails.ts` layout. The build reproduces its `scripts/` + `convex/`
import paths, and Nix asserts every listed sha256 before packaging. The source pin
is the reviewed Lawn stack head; merge the Lawn stack before activating this PR.
Do not switch a media worker with an in-flight job; let it finish first.

Deploy the Lawn backend/web/media-gateway and Tower worker changes before enabling
`MEDIA_REVIEW_WORKER`. Keep that flag false until the new grants are approved. The
old Forge grant is proxy-only; a types change cannot grant it review access.

Reauthorize with the **new source** while the existing daemon is stopped. The old
installed wrapper only supports proxy jobs, so use the reviewed vendored script:

```sh
ssh nschmid10049@forge
sudo launchctl bootout system/uno.lawn.media-worker
# From this reviewed agent-infra checkout (Node 24; no running daemon uses its state):
work_dir=$(mktemp -d /tmp/lawn-media-login.XXXXXX)
mkdir -p "$work_dir/scripts" "$work_dir/convex"
cp hosts/forge/lawn-media-worker/*.mjs "$work_dir/scripts/"
cp hosts/forge/lawn-media-worker/mediaThumbnails.ts "$work_dir/convex/mediaThumbnails.ts"
node "$work_dir/scripts/media-worker.mjs" \
  --url https://lawn.takaya-buri.ts.net/_actions --worker-id forge \
  --types media.review,media.proxy,media.thumbnails --login \
  --credentials "$HOME/Library/Application Support/lawn-media-worker/oauth.json"
# A team admin opens the printed URL and approves media:review + media:proxy.
rm -rf "$work_dir"
sudo /run/current-system/sw/bin/darwin-rebuild switch \
  --flake github:NicolaiSchmid/agent-infra/<INFRA_MERGE_SHA>#forge
```

The switch starts the new daemon with the same private credentials and log paths.
Confirm its heartbeat on Queue, then enable `MEDIA_REVIEW_WORKER=true` on Tower and
run a synthetic review upload. For library grid backfill use Tower's ops service:

```sh
docker compose --profile ops run --rm deploy bun scripts/backfill-thumbnails.mjs --dry-run --limit 50
docker compose --profile ops run --rm deploy bun scripts/backfill-thumbnails.mjs --limit 50
# Inspect the result, then omit --limit for the full scan.
```

Rollback: disable the review flag on Tower so new uploads use Hovod/Mux. Keep Tower's
worker to drain already-queued worker jobs, or roll back Forge's configuration after
it is idle. Proxy-only old Forge grants cannot drain review work. Published playback
needs only Tower and survives either Forge configuration. Hovod is retained.

Photos and pipelines are not moved in this PR. Photo conversion needs a new leased
OAuth handler around its RAW conversion/callback contract. No pipeline daemon is
declared in current host modules or Tower's compose; manually started production
processes were not inspected. A separate pinned Darwin sherpa-onnx environment,
model/cache provisioning and label/fallback policy are needed before declaring a
Parakeet service. See Lawn's processing queue documentation for the scoped deferrals.

## Observe

```sh
ssh nschmid10049@forge 'launchctl print system/uno.lawn.media-worker | head -20'
ssh nschmid10049@forge 'tail -n 50 ~/Library/Logs/lawn-media-worker/stdout.log ~/Library/Logs/lawn-media-worker/stderr.log'
```

Queue shows worker heartbeat and preferred/fallback status while idle and working.
For source updates, copy each exact source path listed by `source.json`, regenerate
the sha256 entries and revision, open a PR, wait for the Darwin build, and activate
the merged infrastructure revision. Never edit installed Nix store scripts in place.
