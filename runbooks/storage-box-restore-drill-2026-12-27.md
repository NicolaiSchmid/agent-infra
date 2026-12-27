# Storage Box restore drill, 2026-12-27

First drill on real archives, and the first one decrypted without the Mac.
Operator: Claude Code agent on Atlas for Nicolai Schmid, approved by him on
2026-12-27. The procedures:
[storage-box-product-recovery.md](storage-box-product-recovery.md) ("Restore
identities", "Isolated restore acceptance") and
[black-agent-source.md](black-agent-source.md) ("Restore drill").

## Setup

- Black switched to agent-infra `1bf671f` (generation 72, 2026-12-27 01:25
  CET), which seals each payload to the Mac key and to the escrow age
  recipient (`hosts/black/storage-box-escrow-recipient.pub`). Both archives
  below carry an `ssh-rsa` and an `X25519` stanza in their age header.
- Black streamed only `payload.tar.age` (ciphertext) out of Borg with its
  writer key, under the backup lock. Decryption ran on Atlas with the escrow
  identity, never on Black. The Mac key was not used.

## june-dev: full data drill

Archive `june-dev-1798331180131132995` (manual `convex-june-dev-backup` run,
2026-12-27 01:26 CET, export `3ffa9bef74ae…`).

- `verify-restore.py`: integrity, recovery configuration and referenced
  bundles verified (the archive references none).
- `drill.py` with the archived image `sha256:207cf95def42…` on an internal
  Docker network, no published ports: 342 tables, 5,715 records, 291 storage
  records and 291 blob SHA256s match the re-export; application environment
  and instance admin access verified; 242 s. Restored copy and extracted
  archive removed by the drill.

## june-prod: decryption and bundle drill

Archive `june-prod-1798344469340285679` (manual `convex-june-prod-backup`
run, 2026-12-27 05:04 CET, after the 03:50 run failed on a 503 from the
overloaded backend while it polled the export).

- Decrypted as a stream; the customer export and `secrets/` were never
  written to Atlas's disk. `export.zip` (1,627,019,837 bytes) matches the
  manifest SHA256 `82097a0b2e83…`; `recovery.tar` (302 members) holds the
  required agent-infra, agent-source and secret entries; all 7 referenced
  bundles match their digests, and `referenced.json` matches the manifest.
  Not run on june-prod: `drill.py` and the snapshot-side check of
  `verify-restore.py`, which both need the plaintext export on disk; they
  belong on an isolated recovery host.
- Restore drill step 2: `agent-source.ts restore` (eve-deployments `c8e7bab`,
  black's pin) into an empty scratch store: 7 objects, 9 build records; a
  second run writes 0 records.
- Step 3: each of the 7 digests resolves through `createArtifactResolver`
  over `storeArtifactRead` to entrypoint `entry.mjs`.
- Step 4: one flipped byte in one bundle of a copy: `restore` refuses
  ("Backup object … fails verification") and writes nothing.
- Scratch copies (ciphertext, bundles, stores) deleted afterwards.

## Open

- Repository access still came from Black's writer key. The history host's
  retention key, the escrowed one, is not yet authorized on the Storage Box
  ("Activate" in the recovery runbook, a Mac step).
- Archives written before the 2026-12-27 switch open only with the Mac key.
- A full application drill of june-prod on an isolated recovery host is
  still owed.
