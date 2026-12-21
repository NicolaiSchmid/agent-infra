# Convex keys on black: who holds which, and why

Every self-hosted Convex deployment on black has one full admin key,
`secrets/convex-<name>-admin-key`, derived from its instance secret
(`hosts/black/convex.nix`). A full key can do everything: deploy, write
data, run internal functions, change environment variables, import
snapshots and create exports. This page lists the jobs that hold a key
permanently, what each one needs, and what is still broader than that.
It was written for the DAS STEUERHAUS DSFA review on 2026-12-21; the
legal assessment of the residuals belongs to the DSFA, not here.

## Read-only keys

The backend also accepts read-only admin keys. The image's
`generate_admin_key.sh` cannot issue one, so
`hosts/black/convex/read-only-key.py` mints it from the instance secret,
exactly as the pinned backend's `KeyBroker::issue_read_only_admin_key`
would. Such a key gets only the operations in `read_only_operations()` at
the image's convex-backend revision (`crates/keybroker/src/operations.rs`):
view environment variables, logs, metrics, integrations, data, backups and
the audit log, download backups, run internal and test queries.

`hosts/black/convex/read-only-key.e2e.sh` runs a backend image with a
throwaway secret and checks what a minted key may do. CI runs it on every
pull request against every image black runs (the template's in
`convex/compose.yaml` and each override in `convex/deployments.nix`, today
June's patched build of the same revision), so an image bump that changes
the key format or the permissions fails there, not on black. Result on
2026-12-21, the same for both images:

| Request | Full key | Read-only key |
|---|---|---|
| `GET /api/stream_function_logs` (the pollers) | 200 | 200 |
| `POST /api/export/request/zip` (CreateBackups) | 200 | 403 |
| `POST /api/update_environment_variables` | 200 | 403 |
| `POST /api/import/start_upload` (ImportBackups) | 200 | 403 |
| `POST /api/mutation` | runs | refused ("do not have permission") |
| `GET /api/v1/list_environment_variables` | 200 | 200 |
| `GET /api/export/zip/<ts>` (an existing export) | 200 | 200 |

## Inventory of permanent key holders

| Holder | Key | Needs | State |
|---|---|---|---|
| Function-log pollers `convex-function-logs-{june-prod,modus-gateway-prod}` (`history-shipping.nix`) | read-only, `secrets/convex-<name>-read-only-key`, minted by `convex-<name>-read-only-key.service` | `ViewLogs` only | Moved from the full key by this change |
| Daily backup `convex-<name>-backup` (`convex.nix`) | full | `CreateBackups`, `DownloadBackups`, a system query | Full key stays: no read-only key may create an export |
| Off-host archive `product-backup` (`scripts/storage-box/backup.py`) | archives the full key and the instance secret into the encrypted recovery tar | the instance secret, to restore a deployment that opens its own files | Stays; the admin key in it is derivable from the secret |
| Hourly `messages-usage` (`messages.nix`) | full, june-prod | runs `messagesUsage:report`, an internal mutation | Not backup or logs; see "Left open" |
| Convex portal (`convex/dashboard.yaml`, `portal.mjs`) | every full key, mounted | operator dashboard | Operator access; the admin-access log covers it |
| `data-db-convex-env`, `executor-db-convex-env`, `messages convex-env` | full, read on demand by an operator | write environment variables | One-off provisioning commands, not running jobs |
| Restore drill and `verify-restore.py` | the restored copy's own key from the archive | the restored copy only | Not a production key in use |

## What a read-only key still allows (residual)

- **Confidentiality is unchanged.** A read-only key reads every table, every
  environment variable (the deployment's provider keys and secrets among
  them) and downloads every existing export, files included. A compromised
  poller could read what it could before; it can no longer deploy, write,
  run mutations or actions, import, create exports or change variables.
- **No revocation of a single key.** Self-hosted keys are encrypted with a
  key derived from the instance secret and carry no expiry; the backend
  checks only that they decrypt. Deleting the file stops its use on black,
  not a copy elsewhere. Revoking means rotating the instance secret, which
  invalidates every key of that deployment.
- **The backup job keeps the full key.** `CreateBackups` exists only for
  full keys on a self-hosted backend (cloud deploy keys with an operation
  list are a Convex cloud feature). The backup runs as root, which reads
  the instance secret anyway for the recovery archive, so a narrower key
  would not narrow what that process can do.

## Left open

- **A keyless log path.** The backend can push function logs to a webhook
  (`/api/v1/create_log_stream`). On a throwaway backend at the pinned
  image the call succeeds and returns an HMAC secret (2026-12-21); delivery
  was not tested. With it the pollers would hold no Convex key, only the
  receiver the HMAC secret. It needs a loopback receiver that checks the
  signature before Vector (Vector's HTTP source cannot), a one-off full-key
  call to create the stream, and a delivery test on black.
- **`messages-usage`.** A public HTTP action guarded by its own shared
  secret, or a Convex cron that reads the usage, would remove the full key
  from this hourly job; both need a June change.

## When the function-log alert fires

June's operators get "Function-log shipping stopped:
convex-function-logs-<name>.service" (check `function-logs`, sent by
`function-logs-failed@`, `history-shipping.nix`) when the poller hits its
start limit (ten starts in ten minutes) and stays failed. A failed
`convex-<name>-read-only-key` shows up the same way: the poller's key
check then fails on every start. A failed poller stays stopped; nothing
restarts it. A report June did not take is retried every minute while the
poller stays failed.

1. `systemctl status convex-function-logs-<name> convex-<name>-read-only-key`
   and `journalctl -u convex-function-logs-<name> -n 50`: "not a read-only
   admin key" (a full key in the file), "cannot read" (no key: see the key
   unit), "backend refused the key" (a rotated instance secret, next
   section), or a crash.
2. Fix the cause (for the key unit, `systemctl restart
   convex-<name>-read-only-key`), then
   `systemctl reset-failed convex-function-logs-<name> && systemctl start convex-function-logs-<name>`.
   The poller's next start reports the alert resolved; started while the
   cause remains (a refused key), it resolves and fires again within about
   two minutes.

## After an instance-secret rotation

Rotating `INSTANCE_SECRET` invalidates every key of that deployment,
the read-only one included: the poller's check then refuses it and the
poller stays stopped. Like the full key (written by `convex-<name>`
only when absent), the read-only key is replaced by hand:

```sh
rm /var/lib/client-data/secrets/convex-<name>-read-only-key
systemctl restart convex-<name>-read-only-key
# Clears the poller's start limit, which its refused starts may have hit.
systemctl reset-failed convex-function-logs-<name>
systemctl restart convex-function-logs-<name>
```

## Rollout (not done; needs a black switch)

1. Merge, then switch black. The switch starts
   `convex-june-prod-read-only-key` and `convex-modus-gateway-prod-read-only-key`
   (each writes its key once) and restarts both pollers. Before every
   start of a poller, automatic restarts included, root reads its key file
   once, checks it is a read-only key and gives the poller exactly that
   copy in `/run/convex-function-logs-<name>/`; a full key in the file
   stops the poller instead of reaching it.
2. Check, on black:
   `systemctl status convex-june-prod-read-only-key convex-function-logs-june-prod`
   and the same for `modus-gateway-prod`; the journal of each poller shows
   no "backend refused the key".
3. Check that function logs still arrive: `runbooks/observability.md`,
   query `{source="convex-function", stream="<name>"}` over the last minutes.
4. Rollback: revert the change and switch; the full key file was never
   touched. Delete `secrets/convex-<name>-read-only-key` if it is no longer
   wanted.
