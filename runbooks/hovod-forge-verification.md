# Forge Hovod acceptance — 2026-12-07

Prepared for operator deployment; launchd activation and actual tailnet enrollment
remain pending. All media below is generated testsrc2/sine, with no private
footage or external upload.

## Build and fixture

On Forge (Apple M4, 10 cores, 24 GB, macOS 26), the pinned package built with:

```sh
nix build .#darwinConfigurations.forge.config.system.build.hovodRuntime -L
```

This evaluates the Forge module and builds Hovod and its runtime wrapper. The
package output was `/nix/store/jkacil6lmsdksdbiaiaksjirqdf72j72-hovod-1.0.4-forge`.
The four workspaces (db/API/worker/dashboard) built successfully with Node
22.23.1. FFmpeg 8.1.1 reports VideoToolbox decode, h264_videotoolbox, scale_vt,
zscale and tonemap. The separate userspace tailscaled starts on macOS and
returns `BackendState: NeedsLogin`, without altering the Tailscale.app node.

Generated a 9.6-second 3840×2160 60fps HEVC Main10 clip:

```sh
ffmpeg -f lavfi -i testsrc2=size=3840x2160:rate=60 -t 9.6 \
  -vf format=p010le -c:v hevc_videotoolbox -profile:v main10 \
  -allow_sw 0 -b:v 12M -tag:v hvc1 synthetic-4k60-main10.mp4
ffmpeg -i synthetic-4k60-main10.mp4 -f lavfi \
  -i sine=frequency=440:sample_rate=48000 -t 9.6 \
  -c:v copy -c:a aac -b:a 128k synthetic-4k60-main10-audio.mp4
```

Both files have top-level boxes `ftyp, free, mdat, moov`: the metadata is at
the end, not faststart. ffprobe confirms `hevc`, `yuv420p10le`, 60 fps. A
separate HLG fixture with HEVC VUI transfer=18, primaries/matrix=9 exercised
VT decode → CPU zscale/hable/scale → VT encode; the 240p rung completed in
9.62 seconds with the HDR path selected. Its deliberately synthetic content
is a filter-path check, not an HDR colorimetry reference.

## Isolated full pipeline

Ran the **Nix-built package** through the generated runtime as the SSH user on
alternate loopback ports (13307, 16380, 13900–13902, 13905, 13910). The tests
used their own databases, Garage node/bucket/key, Redis, uploads and work dirs
under `/private/tmp/hovod-acceptance/state-package`. No production services
or existing nodes changed. Root privilege dropping is not exercised by this
unprivileged run.

Signed up a synthetic owner, created an asset, uploaded the Main10+AAC fixture
with the authenticated API PUT, and requested processing. API observations:

| Event | Seconds after process request |
| --- | ---: |
| poster row published | 0.35 |
| **240p published** | **2.83** |
| 360p published | 5.47 |
| storyboard published | 6.64 |
| 480p published | 9.12 |
| 720p published | 11.27 |
| 1080p published | 14.08 |
| 1440p published | 18.82 |
| 2160p published | 28.62 |
| asset ready | 28.79 |

The first fetched master contained only `240p/index.m3u8`; the final master
contained all seven video rungs, no poster/storyboard entries. Each rung was
retrieved through `/vod/playback/...` from the local Garage website gateway.
ffprobe confirmed H.264 Main and AAC-LC/48 kHz on the proxy.

Captured actual worker arguments for a 360p rung (local paths abbreviated):

```text
ffmpeg -nostdin -hide_banner -loglevel warning -stats -y
  -hwaccel videotoolbox -hwaccel_output_format videotoolbox_vld -i input.mp4
  -threads 4 -map 0:0 -map 0:1 -vf scale_vt=w=640:h=360
  -c:v h264_videotoolbox -allow_sw 0 -b:v 1000k -bf 0
  -maxrate 1000k -bufsize 2000k -profile:v main -level 3.0
  -force_key_frames expr:gte(t,n_forced*6) -g 360 -c:a aac -b:a 128k
  -f hls -hls_time 6 -hls_playlist_type vod
  -hls_segment_filename 360p/segment_%03d.ts 360p/index.m3u8
```

The 240p proxy uses the same path with its 200k target/max, 400k buffer and
48k AAC. Higher rungs use their respective ladder bitrates/profile/level.

### Same-machine timing comparison

An earlier isolated encode of the same synthetic **video-only** fixture compared
the patched worker's VT path against its libx264 default on this same M4,
sequential rungs, four encoder threads. These timings exclude probing/upload.

| Rung | VT seconds | libx264 seconds |
| --- | ---: | ---: |
| 240p | 2.56 | 1.46 |
| 360p | 2.56 | 1.48 |
| 480p | 2.62 | 1.78 |
| 720p | 2.21 | 2.04 |
| 1080p | 2.74 | 3.37 |
| 1440p | 4.61 | 5.13 |
| 2160p | 9.71 | 11.18 |

Simple synthetic content favors software compression, especially the ultrafast
240p preset; this does not demonstrate the speedup of the separately supplied
real-clip benchmark. VT offloads encoding and is faster here at the top three
rungs. The Nix-package full run with audio recorded VT times of 2.44, 2.43,
2.40, 2.19, 2.75, 4.60 and 9.69 seconds respectively.

### Playback, IDRs and storage routing

Lawn's `verify-hls.py` passed on all 14 published TS segments: first frame was
key/I, first VCL NAL was IDR type 5, and every rung had starts
`[1.421333, 7.421333]` (six seconds apart). Video-only outputs similarly shared
`[1.4, 7.4]`. The check uses ffprobe frames and FFmpeg trace_headers rather than
assuming a keyframe flag proves IDR.

The shared browser loaded Hovod's real Watch page through an SSH-forwarded
loopback gateway, loaded the bundled hls.js chunk, fetched master/rung/segments
with HTTP 200, and completed playback (ended=true, currentTime=duration=9.621333 seconds),
automatically reached 3840×2160, and had readyState 4 with no media error. This validates HTTP HLS playback; it does not validate the
pending tailnet HTTPS certificate or node sharing.

A separate presigned upload/download round-trip passed through the gateway's
unaltered `/hovod-vod/...` route. Unsigned S3 reads returned 403; `/vod/sources`
returned 403; PUT to the playback path returned 403. Testing identified and
fixed AWS SDK optional empty-body CRC32 signing by setting
`AWS_REQUEST_CHECKSUM_CALCULATION=WHEN_REQUIRED`. A targeted Node test covers
routing, Host/path/query preservation, traversal denial and method restrictions.
Lawn PR CI also built the Docker image with libx264 still the default.

## Remaining operator checks

- Root activation, creation of `_hovod` and actual launchd lifecycle need the
  operator's sudo-backed switch. The package/runtime build passed, but that is
  not a substitute for switching.
- Approve the new `hovod` node's interactive login, verify its HTTPS certificate
  and hostname, then test from a second tailnet device/shared account.
- Register the real owner, disable signup and exercise an invitation.
- Test real sustained concurrent uploads and long clips before increasing the
  60 GB object budget or two-job concurrency. Synthetic short clips do not
  establish throughput under other Forge runner workloads.
- Backups, restore and rollback procedures are documented but not executed.

The isolated stack, its test tailscaled and SSH forward are stopped after
acceptance. Synthetic fixtures/results may be removed from `/tmp` after review.

## Security review follow-up

Privileged setup now uses `O_DIRECTORY | O_NOFOLLOW` for every component and
`fchown`/`fchmod` on opened directory descriptors. The Garage parent stays
root-owned, with only `meta` and `data` service-owned; its config is root-written.
Five targeted regression tests pass on Atlas and Forge, covering each initialized
symlink path, a symlinked ancestor, a pathname swap after opening a directory,
private env permissions, and HTTP provisioning without secret output.

Forge configuration evaluation and `nix build --dry-run` passed with these
changes, and the updated runtime wrapper built. An isolated user-owned Garage
instance on ports 14900–14903 successfully imported the root-generated S3 key
through its token-authenticated loopback admin API. A second initialization was
idempotent, the stored key matched the generated secret, and captured logs
contained neither the S3 secret nor the admin token. The instance was stopped.
No activation, sudo operation or deployment was performed during this follow-up.
Backup and restore examples now create private 0700 directories under a root
shell with `umask 077` before writing any archive or staging extracted secrets.
