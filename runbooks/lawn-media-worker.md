# Lawn media worker on Forge

`hosts/forge/lawn-media-worker.nix` runs Lawn's remote encoder as the launchd
daemon `uno.lawn.media-worker` (user `nschmid10049`, starts at boot). It claims
`media.proxy` jobs from https://lawn.takaya-buri.ts.net and renders library HLS
ladders (240p/360p/720p/1080p, CMAF) with VideoToolbox. Protocol, rung table and
Tower fallback: `docs/processing-queue.md` in the Lawn repo.

The scripts are vendored in `hosts/forge/lawn-media-worker/` at the Lawn revision
named in `source.json` (sha256 per file). To upgrade, copy `scripts/media-worker.mjs`,
`scripts/proxy-encode.mjs` and `scripts/credential-lock.mjs` from the merged Lawn
revision, update `source.json`, open a PR, and switch Forge.

## Credentials

No admin key, API key or S3 credential lives on Forge. The worker holds a
team-scoped OAuth grant with only `media:proxy` in
`~/Library/Application Support/lawn-media-worker/oauth.json` (0600, rotated
in place). Create or replace it before activation, or whenever it is revoked:

```sh
ssh nschmid10049@forge
lawn-media-worker --login   # after the first switch; before it, run the vendored
                            # script with node 24 and the same --url/--credentials
```

A Lawn team admin opens the printed device URL and approves **only
`media:proxy`**. Revoke from Team settings → Connected apps.

## Operate

```sh
ssh nschmid10049@forge 'launchctl print system/uno.lawn.media-worker | head -20'
ssh nschmid10049@forge 'tail -n 50 ~/Library/Logs/lawn-media-worker/stdout.log ~/Library/Logs/lawn-media-worker/stderr.log'
```

Lawn's Queue page shows worker `forge` on completed jobs. If Forge sleeps or the
daemon stops, its leases expire after 120 s and the Tower fallback worker takes over.
To disable, remove the module from `flake.nix` and switch.
