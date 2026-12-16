# Admin access log (IONOS Object Lock bucket)

**Status:** prepared 2026-12-16, **not deployed**. Nothing switches until
Nicolai Schmid says so: no `nixos-rebuild switch` of black for this change
before the bucket and the host key exist and he has given the go.

The June DSFA promises (R2) that every admin access and every change on the
June servers is logged in a store outside the servers that only accepts new
entries and that even the administrator cannot delete. Decided by Nicolai
Schmid on 2026-12-16: one IONOS Cloud Object Storage bucket (S3 API; IONOS
has signed a § 203 StGB agreement), created with Object Lock in COMPLIANCE
mode and a default retention of 90 days. The servers hold only write-only
keys.

| Prefix | Writer | Content |
|---|---|---|
| `host/<hostname>/<YYYY-MM-DD>/<YYYYMMDDTHHMMSSZ>-<sha256[:16]>.ndjson` | the host (this repo, `modules/admin-access-log.nix`) | SSH logins, sudo/su, root commands, system switches |
| `june/<deployment>/<tenantId>/<YYYY-MM-DD>/...json` | June's Convex (NicolaiSchmid/june) | operator reads of tenant data |

IONOS is not yet in Anlage 3 (subprocessor list); that is tracked in the June
DSFA pull request (NicolaiSchmid/june #1822).

## What the host ships

`modules/admin-access-log.nix`, enabled on black in
`hosts/black/configuration.nix`; another June host (the dedicated Hetzner
host) imports the module and sets the same options.

- **auditd** with one rule per syscall table (`b64`, plus `b32` on x86_64):
  `execve`/`execveat` with `euid=0` and a set login uid (`auid`), key
  `admin_exec`. pam_loginuid sets the login uid at SSH login, and every
  process of that session inherits it, `sudo` included. Processes that
  systemd, Docker or a timer start have no login uid and stay out, so the
  containers do not flood the log and the shipper does not log itself.
  `nixos-rebuild switch` runs the activation as a transient systemd unit, so
  one switch is the admin's command plus a `system_switch` pair, not
  thousands of activation commands.
  No file watches: `/etc` on NixOS is store symlinks that only activation
  replaces, and activation is already the `system_switch` event.
- **Shipper**: `admin-access-log-ship.timer` runs
  `scripts/admin-access-log/ship.py` every minute as a dynamic user in the
  `systemd-journal` group (no root, no capabilities). It reads the journal
  after its cursor (`/var/lib/admin-access-log/cursor`), builds one JSON line
  per event, PUTs the batch as one NDJSON object with
  `curl --aws-sigv4 "aws:amz:<region>:s3"` and advances the cursor only after
  the store answered 200. A failed upload exits non-zero and the next run
  retries the same entries. The key holds the hash of the body, and Object
  Lock keeps every version, so nothing is ever overwritten.

### Why the journal is the only source

The kernel sends audit records to auditd and, as a multicast copy, to
journald's audit socket (enabled on NixOS by default). auditd runs with
`write_logs = no`: it takes the records so they stay out of the kernel log,
and the journal is the one local copy, deleted after 365 days like every host
log. auditd's own file would rotate by size only, keeping a quiet host's
records longer, and `ausearch --checkpoint` would add a second cursor that
has to advance in step with the first.

The shipper reads the journal. One journal cursor covers every source:
sshd, Tailscale SSH, sudo, su, switch-to-configuration and the audit records,
in one order. The journal is kept up to 365 days
(`modules/log-retention.nix`), but journald's size cap (default 10 % of the
file system, at most 4 GiB) can delete earlier, and the Docker containers log
into the same journal. An outage of the shipper or IONOS is therefore bridged
for days, not reliably for months. If journald deleted entries the shipper
had not yet shipped, the next run logs an error and its unit ends failed (the
gap stays visible in the bucket: no object between the last one before and
the first one after).

After the switch, check once that audit records reach the journal unthrottled:
`auditctl -s` shows `lost 0`, and a burst such as
`for i in $(seq 500); do /run/current-system/sw/bin/true; done` in a root
SSH session yields 500 more
`journalctl _TRANSPORT=audit _AUDIT_TYPE_NAME=EXECVE` entries.

Only entries from these journal sources are read: `_TRANSPORT=audit` and the
syslog identifiers `sshd`, `sshd-session`, `sshd-auth`, `sudo`, `su`, `nixos`
and `tailscaled`. A syslog line counts only if the journal records it from uid
0; anyone can log under those names. Entries younger than 5 seconds wait for
the next run so that all records of one audit event land in one batch; when
a batch hits its cap, it ends before the first command whose audit records
are not all in yet (the kernel writes PROCTITLE last).

### Event format

One JSON object per line:

```json
{"v":1,"source":"host","host":"black","at":"2026-12-16T10:54:41.500Z","kind":"root_command","actor":"root","detail":{"argv":["systemctl","restart","traefik"],"exe":"/nix/store/…/bin/systemctl","cwd":"/root","success":true,"auid":"0","uid":"0","euid":"0","session":"4","tty":"pts0","pid":"812","ppid":"790"}}
```

| `kind` | From | `actor` | `detail` |
|---|---|---|---|
| `ssh_login` | sshd `Accepted …`, tailscaled `audit: SSH login: …` | target user | `via` (`sshd`/`tailscale`), `from`, sshd: `method`, `port`, `key_type`, `key_fingerprint`; Tailscale: `tailnet_user`, `node`, `uid` |
| `ssh_login_failed` | sshd `Invalid user`, `Failed <method>`, `Connection closed by` / `Disconnected from authenticating user … [preauth]`; tailscaled refusal lines (best effort, no fixed format) | attempted user | `via`, `reason` (`invalid_user`, `failed_<method>`, `no_accepted_key`, `refused`), `from`, `port`; Tailscale: `message` |
| `sudo` | sudo `COMMAND=` lines and their `(command continued)` lines, su session opens | invoking user | `tool` (`sudo`/`su`), `target_user`, sudo: `command`, `tty`, `cwd`, `denied` when refused, `command_continued` for the rest of a long line |
| `root_command` | audit `SYSCALL`+`EXECVE`+`CWD` with key `admin_exec`; tailscaled `starting … command` with `--uid=0` | login user (`auid`); Tailscale: tailnet user | `argv` (cut at 16,384 characters, then `argv_truncated`; `argv_incomplete`, `syscall_missing` or `records_incomplete` when audit records were lost or split, then `proctitle` if argv is missing), `exe`, `cwd`, `success`, ids, `session`, `tty`, `audit_id` (`<boot id>:<serial>`, joins split parts); Tailscale: `via`, `session`, `command` |
| `system_switch` | `nixos` lines of switch-to-configuration | `root` | `phase` (`started`/`finished`/`failed` with `status`, `message` for other lines), `toplevel`, `action` (`switch`, `boot`, `test`) |

Port 22 is public on black, so `ssh_login_failed` carries the internet's
login attempts. That is intended: failures are part of the promise.

**Command lines are the content of this log.** Every program an operator
starts as root or through `sudo`, with all its arguments, leaves the server
in the bucket for 90 days and cannot be removed. Never put client data, secrets or tokens on a command line
on a June server: read secrets from files or stdin (`cat > file`, paste,
Ctrl-D), pass client identifiers only where the task needs them, and never
paste document content into `echo`/`printf` arguments.

## 1. Create the bucket (once, IONOS owner account)

On the Mac, with the IONOS owner key in a temporary AWS profile. Confirm the
region first: Object Lock has to be available for the bucket type there; the
values below (`eu-central-3`, Berlin) are the proposal in
`hosts/black/configuration.nix` and change in the same pull request if
another region is chosen.

```sh
export AWS_PROFILE=ionos-owner
E=https://s3.eu-central-3.ionoscloud.com R=eu-central-3 B=modus-admin-access-log

aws s3api create-bucket --endpoint-url $E --region $R --bucket $B \
  --create-bucket-configuration LocationConstraint=$R \
  --object-lock-enabled-for-bucket

aws s3api put-object-lock-configuration --endpoint-url $E --region $R --bucket $B \
  --object-lock-configuration '{"ObjectLockEnabled":"Enabled","Rule":{"DefaultRetention":{"Mode":"COMPLIANCE","Days":90}}}'

aws s3api get-object-lock-configuration --endpoint-url $E --region $R --bucket $B
aws s3api get-bucket-versioning --endpoint-url $E --region $R --bucket $B   # Enabled
```

Object Lock can only be switched on when the bucket is created. COMPLIANCE
means no one, the IONOS account owner included, can delete an object version
or shorten its retention before the 90 days are over.

Object Lock does not delete anything when the 90 days are over. A lifecycle
rule does: it puts a delete marker on each object after 91 days (allowed,
the locked version stays) and removes the then noncurrent version a day
later, once its lock has expired. Entries hold command lines and login data,
so they are kept for the retention period and then deleted. Whether 90 days
is also the deletion deadline the DSFA states is to be confirmed in the DSFA
pull request; the rule changes with it.

```sh
aws s3api put-bucket-lifecycle-configuration --endpoint-url $E --region $R --bucket $B \
  --lifecycle-configuration '{"Rules":[
    {"ID":"delete-after-retention","Status":"Enabled","Filter":{"Prefix":""},
     "Expiration":{"Days":91},"NoncurrentVersionExpiration":{"NoncurrentDays":1}},
    {"ID":"drop-expired-markers","Status":"Enabled","Filter":{"Prefix":""},
     "Expiration":{"ExpiredObjectDeleteMarker":true}}]}'
aws s3api get-bucket-lifecycle-configuration --endpoint-url $E --region $R --bucket $B
```

## 2. Keys and bucket policy

Three IONOS users without any other Object Storage grants, one S3 key each:

| User | Key lives | May |
|---|---|---|
| `aal-host-writer` | `/root/admin-access-log/host-writer.env` on each June host | `s3:PutObject` on `host/*` |
| `aal-june-writer` | June's Convex deployment env (June repo) | `s3:PutObject` on `june/*` |
| `aal-reader` | the password manager only, never on a server | read and list, for extracts |

Take each principal's exact form from IONOS's bucket policy documentation for
the bucket type (user-owned: `arn:aws:iam:::user/<canonical user id>`,
contract-owned: `arn:aws:iam:::user/<contract number>:<user uuid>`).

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {"Sid": "HostWritesHost", "Effect": "Allow", "Principal": {"AWS": ["<host-writer>"]},
     "Action": ["s3:PutObject"], "Resource": ["arn:aws:s3:::modus-admin-access-log/host/*"]},
    {"Sid": "JuneWritesJune", "Effect": "Allow", "Principal": {"AWS": ["<june-writer>"]},
     "Action": ["s3:PutObject"], "Resource": ["arn:aws:s3:::modus-admin-access-log/june/*"]},
    {"Sid": "ReaderReads", "Effect": "Allow", "Principal": {"AWS": ["<reader>"]},
     "Action": ["s3:GetObject", "s3:GetObjectVersion", "s3:GetObjectRetention", "s3:ListBucket", "s3:ListBucketVersions"],
     "Resource": ["arn:aws:s3:::modus-admin-access-log", "arn:aws:s3:::modus-admin-access-log/*"]},
    {"Sid": "WritersOnlyPut", "Effect": "Deny", "Principal": {"AWS": ["<host-writer>", "<june-writer>"]},
     "NotAction": ["s3:PutObject"],
     "Resource": ["arn:aws:s3:::modus-admin-access-log", "arn:aws:s3:::modus-admin-access-log/*"]}
  ]
}
```

```sh
aws s3api put-bucket-policy --endpoint-url $E --region $R --bucket $B --policy file://policy.json
```

If IONOS rejects `NotAction`, drop that statement: the writers then hold only
what the two Allow statements grant, which the checks in step 4 prove.

## 3. Put the host key on black

The key goes from the password manager straight into the file; it never
appears in a command line (which would ship it to the bucket), the Nix store
or Git.

```sh
ssh root@black
install -d -m 0700 -o root -g root /root/admin-access-log
(umask 077; cat > /root/admin-access-log/host-writer.env)
# paste, then Ctrl-D:
# AWS_ACCESS_KEY_ID=…
# AWS_SECRET_ACCESS_KEY=…
chmod 0400 /root/admin-access-log/host-writer.env
```

systemd hands the file to the shipper as a credential
(`LoadCredential=writer.env:…`); the shipper gives it to curl on stdin.
Without the file the unit fails every minute and ships nothing; the journal
keeps the entries until it can.

## 4. Switch and verify (only after Nicolai's go)

```sh
# On black, after the switch:
auditctl -s | grep enabled            # enabled 1
auditctl -l                           # the admin_exec rules
systemctl list-timers admin-access-log-ship.timer
journalctl -u admin-access-log-ship -n 5   # "shipped N events"

# Make events: a login and a root command, then wait a minute.
ssh root@black 'true'

# From the Mac, with the read key (password manager):
AWS_PROFILE=aal-reader aws s3 ls --endpoint-url $E --region $R s3://$B/host/black/$(date -u +%F)/
AWS_PROFILE=aal-reader aws s3 cp --endpoint-url $E --region $R s3://$B/host/black/<day>/<object> - | jq -c .
AWS_PROFILE=aal-reader aws s3api get-object-retention --endpoint-url $E --region $R --bucket $B --key host/black/<day>/<object>
# Mode COMPLIANCE, RetainUntilDate about 90 days ahead.
```

Prove the promise, each command must answer AccessDenied:

```sh
# Host key (temporary profile on the Mac, removed afterwards):
AWS_PROFILE=aal-host aws s3 ls --endpoint-url $E --region $R s3://$B/
AWS_PROFILE=aal-host aws s3api get-object --endpoint-url $E --region $R --bucket $B --key host/black/<day>/<object> /dev/null
AWS_PROFILE=aal-host aws s3api delete-object --endpoint-url $E --region $R --bucket $B --key host/black/<day>/<object>
echo x | AWS_PROFILE=aal-host aws s3 cp --endpoint-url $E --region $R - s3://$B/june/probe.json
# Owner key: a locked version cannot be deleted.
AWS_PROFILE=ionos-owner aws s3api list-object-versions --endpoint-url $E --region $R --bucket $B --prefix host/black/<day>/
AWS_PROFILE=ionos-owner aws s3api delete-object --endpoint-url $E --region $R --bucket $B --key host/black/<day>/<object> --version-id <id>
```

(A plain `delete-object` without `--version-id` by the owner only adds a
delete marker in a versioned bucket; the locked version stays and remains
listable with `list-object-versions`.)

Tailscale SSH (`--ssh` on black) starts shells through tailscaled. Check
that such a session gets a login uid, or its root commands are not logged:

```sh
tailscale ssh root@black 'cat /proc/self/loginuid'   # must not print 4294967295
```

If it prints 4294967295, the shipper still records the command tailscaled
starts for a root session (`root_command` with `via: tailscale`), but not
what is typed inside an interactive shell. Root over Tailscale SSH then has to
go (sshd over the tailnet stays) before this log can carry the promise.
Also try one refused Tailscale SSH login (a user the tailnet policy does not
allow) and check that it arrives as `ssh_login_failed`; tailscaled's refusal
lines are matched by wording, not by a documented format.

## Operations

- An event whose audit records are still incomplete waits for the next run;
  after 60 seconds it ships with what arrived (`argv: null` if EXECVE is
  missing).
- An empty object (zero events) is the heartbeat: uploaded when nothing
  else was uploaded for 15 minutes.
- Backlog after an outage: each run ships up to 50 objects of at most 5,000
  journal entries and continues next minute; the cursor never skips.
- First run on a new host ships the last 24 hours (`firstRunSince`). That
  start is written to `/var/lib/private/admin-access-log/since` once, so
  failed uploads before the first success do not move it. A missing key
  file stops the unit before that first run, so the 24 hours then count
  from the first run with the key: put the key on the host before the
  switch (step 3), or raise `firstRunSince` for that host until it ran.
- Reset is never needed; deleting `cursor`, `since` and `scanned` there re-ships
  the last 24 hours as new objects (duplicates, never loss).
- Extracts for a client or an auditor: read key, list every version
  (`aws s3api list-object-versions --prefix host/<hostname>/`), fetch each
  by `--version-id` (a plain `aws s3 sync` sees current versions only), then
  `jq` filter on each event's `at`. The day in the object key is the
  upload day, not the event day: take the day after the range too, and after
  an outage every day up to its recovery. The read key never goes onto a
  server.

## Known limits

- The unit of the log is the program started, not the keystroke. Shell
  builtins and redirections inside a root shell (`echo … > /etc/file`, `cd`,
  `export`) start no program and leave no `root_command`; the session's
  login, its shell and every program it starts are recorded. Recording
  keystrokes (pam_tty_audit) would also record typed secrets and was left
  out; file-write rules for paths that hold client data are the option if
  the DSFA needs more (open question below).
- Commands run inside containers through `docker exec` show only the
  `docker exec …` command itself; the container processes have no login uid.
- A root admin can stop the timer or delete the audit rules. The command
  that does so is recorded like any other, but it reaches the bucket only if
  the shipper runs once more. The trace is then a gap in the objects: an
  idle host still uploads an empty heartbeat object at least every
  15 minutes, so more than 20 minutes without any object under
  `host/<hostname>/` (15 plus the minute timer and its jitter, with margin)
  means the shipper did not run or could not upload. A
  failing shipper does not alert anyone yet (follow-up below).
- auditd's rules are not locked (`-e 2`): a lock would make every
  `nixos-rebuild switch` that touches the rules fail until a reboot.

## Open

- Whether R2 needs changes by shell builtins too (file-write audit rules on
  the client-data paths), or the program-level record above suffices.

- Region and endpoint of the bucket (Object Lock availability per IONOS
  bucket type), bucket name.
- Alert when the shipper fails or the cursor falls behind: needs a check in
  June's `hostedRuns/alerts:report` before `scripts/june-alert.py` can send
  it.
- Tailscale SSH login uid (step 4).
- The dedicated Hetzner June host imports the module when it is built.
