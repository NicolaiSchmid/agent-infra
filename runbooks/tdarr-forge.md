# Tdarr node on Forge

Forge runs a Tdarr node (`hosts/forge/tdarr-node.nix`) for VideoToolbox encodes queued by
the Tdarr server on tower (`http://tower:8265`, compose project `tdarr` under
`/boot/config/plugins/compose.manager/projects/tdarr/`).

## What it does

- 1080p SDR fallback for 4K/HDR movies: tower's Radarr 1080p instance downloads SDR 1080p
  versions into `/mnt/big/media/movies-1080p`. A daily cron on tower
  (`/boot/config/plugins/dynamix/sdr-fallback.cron` → `/mnt/fast/appdata/tdarr/fallback-wanted.sh`)
  lists movies Radarr 1080p has had for 7+ days with no file and nothing queued in
  `movies-1080p/.fallback-wanted.txt` and asks Tdarr to re-check library `fallback4k`.
  Flow `sdrfallback` then encodes `<folder> - HDTV-1080p.mkv` on Forge. Radarr 1080p imports it
  and replaces it when a real release appears (HDTV-1080p is below its cutoff).

## Layout on Forge

- `~/Tdarr/Tdarr_Node/` – node build. Activation installs 3.14.00 when missing; afterwards the
  server auto-updates it to its own version, so it is deliberately outside the Nix store.
- `~/Tdarr/mnt/media` – tower's guest SMB share `media` (`/mnt/user/media`), mounted by the
  launchd wrapper before the node starts. This is the node's `/media` path translation.
- `~/Tdarr/cache` – local transcode cache (`/temp` on the server).
- Logs: `~/Library/Logs/tdarr-node/`, plus Tdarr's own `~/Tdarr/logs/`.

## Checks

```sh
sudo launchctl print system/io.tdarr.node | grep -E 'state|pid'
mount | grep Tdarr/mnt/media
ssh root@tower 'curl -s http://127.0.0.1:8265/api/v2/get-nodes | jq "to_entries[].value.nodeName"'
```

Tdarr's free tier rejects unmapped nodes for files over 10 MB, which is why the node is
mapped over SMB.
