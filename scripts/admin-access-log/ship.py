"""Ship admin access and changes on this host to the append-only log bucket.

Usage: ship.py --state DIR --credentials FILE --host NAME --endpoint URL
               --region REGION --bucket NAME --recipient AGE1...
               [--retention-days DAYS] [--first-run-since SECONDS]

Reads new journal entries since the cursor in DIR/cursor, turns the ones that
record an admin access or change into one JSON line each, PUTs them as one
NDJSON object to s3://<bucket>/host/<host>/<YYYY-MM-DD>/<stamp>-<sha16>.ndjson
and advances the cursor only after the store answered 200. Nothing is ever
overwritten: the key carries the body's hash, and the bucket's Object Lock
keeps every version. Each object is encrypted with `age` to MODUS's public
recipient first, so the bucket (IONOS Cloud) holds ciphertext only and the
plaintext never touches the disk; only the extract holds the identity. Each
upload asks for its own COMPLIANCE lock of --retention-days, whatever the
bucket's default says. Why the journal is the only source, which entries count
and how the bucket is set up: runbooks/admin-access-log.md.

The credentials file holds AWS_ACCESS_KEY_ID=... and AWS_SECRET_ACCESS_KEY=...
lines (a write-only key). It is passed to curl on stdin, never on a command
line, in the environment or in a log. This script logs counts only, never an
event, so the shipped content does not reach the journal a second time.
"""
import argparse
import base64
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import subprocess
import sys
import tempfile
import time

# Journal entries that can hold an event; everything else is never read.
# Audit records come from the kernel; the syslog sources must come from uid 0.
JOURNAL_MATCHES = [
    '_TRANSPORT=audit', '+',
    'SYSLOG_IDENTIFIER=sshd', 'SYSLOG_IDENTIFIER=sshd-session', 'SYSLOG_IDENTIFIER=sshd-auth',
    'SYSLOG_IDENTIFIER=sudo', 'SYSLOG_IDENTIFIER=su',
    'SYSLOG_IDENTIFIER=nixos', 'SYSLOG_IDENTIFIER=tailscaled',
]
# The audit rule key of hosts/../modules/admin-access-log.nix.
AUDIT_KEY = 'admin_exec'
# Entries newer than this stay for the next run, so that every record of one
# audit event (SYSCALL, EXECVE, CWD, ...) lands in the same batch.
SETTLE_SECONDS = 5
MAX_ENTRIES = 5000
# A batch that one unfinished audit event spans is read again this many
# times larger at most (entries are slimmed to KEEP_FIELDS, so memory stays
# well under the unit's limit) before that event counts as having lost records.
MAX_GROWTH = 8
KEEP_FIELDS = ('_TRANSPORT', 'SYSLOG_IDENTIFIER', 'MESSAGE', '_UID', '_BOOT_ID', '_AUDIT_ID',
               '_AUDIT_TYPE_NAME', '_SOURCE_REALTIME_TIMESTAMP', '__REALTIME_TIMESTAMP', '__CURSOR',
               '_CMDLINE')  # last: kept for the nixos switch lines only
# Raw journal JSON one batch may hold, besides the entry count.
MAX_BATCH_BYTES = 8 * 1024 * 1024
# An audit event still missing records after this long has lost them.
STALE_SECONDS = 60
# An idle host still uploads an empty object this often.
HEARTBEAT_SECONDS = 900
MAX_BATCHES = 50
# One command's argv is cut at this many characters in total.
MAX_ARGV_CHARS = 16384
UNSET_ID = '4294967295'
HOST = re.compile(r'[a-z0-9][a-z0-9-]{0,62}')
# An X25519 recipient as age-keygen prints it (June: shared/admin-access/seal.ts).
RECIPIENT = re.compile(r'age1[02-9ac-hj-np-z]{58}')

KV = re.compile(r'([A-Za-z_][A-Za-z0-9_]*(?:\[\d+\])?)=("[^"]*"|\S*)')
SSH_ACCEPTED = re.compile(
    r'Accepted (?P<method>\S+) for (?P<user>\S+) from (?P<ip>\S+) port (?P<port>\d+) [^\s:]+'
    r'(?:: (?P<key_type>\S+) (?P<fingerprint>\S+))?')
# Attempted user names are attacker text and may hold spaces; the address
# and port at the end anchor them.
SSH_FAILED = re.compile(
    r'Failed (?P<method>\S+) for (?P<invalid>invalid user )?(?P<user>.*?) from (?P<ip>\S+) port (?P<port>\d+)'
    r'(?: [^\s:]+(?:: (?P<key_type>\S+) (?P<fingerprint>\S+))?)?$')
SSH_INVALID = re.compile(r'Invalid user (?P<user>.*?) from (?P<ip>\S+) port (?P<port>\d+)$')
SSH_PREAUTH = re.compile(
    r'(?:Connection (?:closed|reset) by|Disconnected from) authenticating user (?P<user>\S+) (?P<ip>\S+) '
    r'port (?P<port>\d+) \[preauth\]')
TAILSCALE_LOGIN = re.compile(
    r'audit: SSH login: user=(?P<user>\S+) uid=(?P<uid>\d+) from=(?P<ip>\S+) '
    r'ts_user=(?P<ts_user>\S+) node=(?P<node>\S+)')
# tailscaled's own SSH lines only; a session's command line (`be-child ...
# --cmd=...`) is user text and never matches.
TAILSCALE_REFUSED = re.compile(
    r'(?:ssh-conn-\S+|ssh-session\(\S+\)|tailssh): (?!.*\bbe-child\b)'
    r'.*(?:does not permit|rejecting|rejected|access denied)', re.I)
TAILSCALE_COMMAND = re.compile(
    r'ssh-session\((?P<session>[^)]*)\): starting (?:non-pty |pty )?command: \[(?P<args>.*?)(?P<close>\])?$', re.S)
TAILSCALE_AS_USER = re.compile(r'(?:ssh-user|as user) "([^"]*)"')
SU_OPENED = re.compile(
    r'pam_unix\(su(?:-l)?:session\): session opened for user (?P<target>[^\s(]+)(?:\(uid=\d+\))?'
    r' by (?P<user>[^\s(]*)(?:\(uid=(?P<uid>\d+)\))?')
SWITCH = re.compile(r'(?P<finished>finished )?switching to system configuration (?P<toplevel>/nix/store/\S+)'
                    r'(?: failed \(status (?P<status>\d+)\))?')


def field(entry, name):
    """A journal field as text; journalctl gives bytes as int lists, repeats as lists."""
    value = entry.get(name)
    if isinstance(value, list):
        if value and all(isinstance(v, int) for v in value):
            return bytes(value).decode('utf-8', 'replace')
        value = value[0] if value else None
        if isinstance(value, list):
            return bytes(value).decode('utf-8', 'replace')
    return value


def realtime(entry):
    return int(field(entry, '_SOURCE_REALTIME_TIMESTAMP') or field(entry, '__REALTIME_TIMESTAMP'))


def iso(entry):
    usec = realtime(entry)
    stamp = dt.datetime.fromtimestamp(usec // 1_000_000, dt.timezone.utc)
    return stamp.strftime('%Y-%m-%dT%H:%M:%S') + f'.{usec % 1_000_000 // 1000:03d}Z'


def user_name(uid):
    if uid in (None, '', UNSET_ID):
        return uid
    try:
        return pwd.getpwuid(int(uid)).pw_name
    except (KeyError, ValueError):
        return uid


def audit_fields(message):
    """key=value pairs of one audit record; quoted values lose their quotes."""
    out = {}
    for key, value in KV.findall(message or ''):
        out.setdefault(key, value)
    return out


def raw_bytes(value):
    if len(value) >= 2 and value[0] == value[-1] == '"':
        return value[1:-1].encode()
    try:
        return bytes.fromhex(value)
    except ValueError:
        return value.encode()


def unquote(value):
    """A quoted audit value is literal; an unquoted one is hex (or a token like (null))."""
    if len(value) >= 2 and value[0] == value[-1] == '"':
        return value[1:-1]
    try:
        return bytes.fromhex(value).decode('utf-8', 'replace')
    except ValueError:
        return value


def execve_argv(records):
    """(argv, truncated, incomplete) from the EXECVE record(s). Long arguments
    come in chunks a<n>[<k>] with their encoded length in a<n>_len; a missing
    argument or chunk marks the argv incomplete instead of shortening it."""
    fields = {}
    for record in records:
        fields.update(audit_fields(record))
    argc = fields.get('argc', '')
    # Without argc the first EXECVE record is lost: nothing says how many
    # arguments there were.
    chunked = {}
    for key, value in fields.items():
        if m := re.fullmatch(r'a(\d+)\[(\d+)\]', key):
            chunked.setdefault(int(m[1]), []).append((int(m[2]), value))
    argv, incomplete = [], not argc.isdigit()
    if argc.isdigit():
        argc = int(argc)
    else:  # keep the arguments that survived, by their numbers
        numbers = [int(m[1]) for k in fields if (m := re.fullmatch(r'a(\d+)(?:\[\d+\])?', k))]
        argc = max(numbers) + 1 if numbers else 0
    for i in range(argc):
        if f'a{i}' in fields:
            argv.append(unquote(fields[f'a{i}']))
            continue
        # Every surviving chunk in order; a lost one shows in the length check.
        chunks = [value for _, value in sorted(chunked.get(i, []))]
        # Each chunk is quoted or hex on its own; join the bytes, then decode.
        data = b''.join(map(raw_bytes, chunks))
        # a<n>_len counts the encoded characters (hex digits, or the text
        # inside the quotes), all chunks together.
        encoded = sum(len(c) - 2 if c.startswith('"') else len(c) for c in chunks)
        length = fields.get(f'a{i}_len', '')
        if not chunks or not length.isdigit() or encoded != int(length):
            incomplete = True
        argv.append(data.decode('utf-8', 'replace'))
    total, cut = 0, []
    for arg in argv:
        if total + len(arg) > MAX_ARGV_CHARS:
            cut.append(arg[:MAX_ARGV_CHARS - total])
            return cut, True, incomplete
        cut.append(arg)
        total += len(arg)
    return cut, False, incomplete


def root_command(entries):
    """One event from the records of one audit event, or None if not ours."""
    by_type = {}
    for entry in entries:
        by_type.setdefault(field(entry, '_AUDIT_TYPE_NAME') or '', []).append(field(entry, 'MESSAGE') or '')
    syscall = audit_fields((by_type.get('SYSCALL') or [''])[0])
    if 'SYSCALL' not in by_type and by_type.keys() & {'EXECVE', 'CWD', 'PATH', 'PROCTITLE'}:
        # Only the admin_exec rule produces syscall records here; its SYSCALL
        # record was lost or sits in an earlier forced batch, so ship what
        # is left.
        syscall = {'key': f'"{AUDIT_KEY}"'}
    if unquote(syscall.get('key', '')) != AUDIT_KEY:
        return None
    # Without EXECVE (records lost, see incomplete_from) the command is still
    # recorded, its argv as missing.
    argv, truncated, incomplete = execve_argv(by_type['EXECVE']) if 'EXECVE' in by_type else (None, False, True)
    cwd = audit_fields((by_type.get('CWD') or [''])[0]).get('cwd')
    auid = syscall.get('auid')
    detail = {
        'argv': argv,
        'exe': unquote(syscall['exe']) if 'exe' in syscall else None,
        'cwd': unquote(cwd) if cwd is not None else None,
        'success': {'yes': True, 'no': False}.get(syscall.get('success')),
        'auid': auid, 'uid': syscall.get('uid'), 'euid': syscall.get('euid'),
        'session': syscall.get('ses'), 'tty': syscall.get('tty'),
        'pid': syscall.get('pid'), 'ppid': syscall.get('ppid'),
        # Joins the two parts of an event a forced batch split.
        'audit_id': f"{field(entries[0], '_BOOT_ID')}:{field(entries[0], '_AUDIT_ID')}",
    }
    if truncated:
        detail['argv_truncated'] = True
    if incomplete:
        detail['argv_incomplete'] = True
    if 'SYSCALL' not in by_type:
        detail['syscall_missing'] = True
    if 'PROCTITLE' not in by_type:
        detail['records_incomplete'] = True  # the kernel writes PROCTITLE last
    if (argv is None or incomplete) and 'PROCTITLE' in by_type:
        title = audit_fields(by_type['PROCTITLE'][0]).get('proctitle', '')
        detail['proctitle'] = raw_bytes(title).replace(b'\0', b' ').decode('utf-8', 'replace')
    return iso(entries[0]), 'root_command', user_name(auid), detail


def syslog_event(entry):
    """(kind, actor, detail) for one syslog line from a trusted source, else None."""
    if field(entry, '_UID') != '0':
        return None  # anyone can log under these names; only root's lines count
    ident = field(entry, 'SYSLOG_IDENTIFIER')
    message = field(entry, 'MESSAGE') or ''
    if ident in ('sshd', 'sshd-session', 'sshd-auth'):
        if m := SSH_ACCEPTED.match(message):
            detail = {'via': 'sshd', 'method': m['method'], 'from': m['ip'], 'port': int(m['port'])}
            if m['fingerprint']:
                detail.update(key_type=m['key_type'], key_fingerprint=m['fingerprint'])
            return 'ssh_login', m['user'], detail
        if m := SSH_FAILED.match(message):
            detail = {'via': 'sshd', 'reason': 'invalid_user' if m['invalid'] else 'failed_' + m['method'],
                      'from': m['ip'], 'port': int(m['port'])}
            if m['fingerprint']:
                detail.update(key_type=m['key_type'], key_fingerprint=m['fingerprint'])
            return 'ssh_login_failed', m['user'], detail
        if m := SSH_INVALID.match(message):
            return 'ssh_login_failed', m['user'], {
                'via': 'sshd', 'reason': 'invalid_user', 'from': m['ip'], 'port': int(m['port'])}
        if m := SSH_PREAUTH.match(message):
            return 'ssh_login_failed', m['user'], {
                'via': 'sshd', 'reason': 'no_accepted_key', 'from': m['ip'], 'port': int(m['port'])}
        return None
    if ident == 'tailscaled':
        if m := TAILSCALE_LOGIN.match(message):
            return 'ssh_login', m['user'], {
                'via': 'tailscale', 'uid': m['uid'], 'from': m['ip'],
                'tailnet_user': m['ts_user'], 'node': m['node']}
        if (m := TAILSCALE_COMMAND.match(message)) and \
                ' --uid=0 ' in m['args'].partition(' --cmd=')[0] + ' ':
            # A command over Tailscale SSH as root, as tailscaled starts it;
            # covers root sessions that carry no login uid for auditd.
            remote = re.search(r' --remote-user=(\S+)', m['args'])
            command = m['args'].partition(' --cmd=')[2]
            detail = {'via': 'tailscale', 'session': m['session'], 'command': command[:MAX_ARGV_CHARS]}
            if len(command) > MAX_ARGV_CHARS:
                detail['argv_truncated'] = True
            if not m['close']:  # a newline in the command split tailscaled's line
                detail['command_incomplete'] = True
            return 'root_command', remote[1] if remote else 'unknown', detail
        if TAILSCALE_REFUSED.match(message):
            # Best effort: tailscaled's refusal lines have no fixed format.
            user = TAILSCALE_AS_USER.search(message)
            return 'ssh_login_failed', user[1] if user else 'unknown', {
                'via': 'tailscale', 'reason': 'refused', 'message': message[:500]}
        return None
    if ident == 'sudo':
        return sudo_event(message)
    if ident == 'su':
        if m := SU_OPENED.match(message):
            return 'sudo', m['user'] or m['uid'], {'tool': 'su', 'target_user': m['target']}
        return None
    if ident == 'nixos':
        if m := SWITCH.match(message):
            cmdline = (field(entry, '_CMDLINE') or '').split()
            detail = {
                'phase': 'failed' if m['status'] else 'finished' if m['finished'] else 'started',
                'toplevel': m['toplevel'],
                'action': cmdline[1] if len(cmdline) > 1 else None}
            if m['status']:
                detail['status'] = int(m['status'])
            return 'system_switch', 'root', detail
        return 'system_switch', 'root', {'phase': 'message', 'message': message}
    return None


def sudo_event(message):
    """`user : [problem ; ]TTY=.. ; PWD=.. ; USER=.. ; COMMAND=..` as a sudo event."""
    user, sep, rest = message.partition(' : ')
    if sep and rest.startswith('(command continued) '):
        # sudo splits a long line; the rest of the command follows here.
        return 'sudo', user.strip(), {'tool': 'sudo', 'command_continued': rest[len('(command continued) '):]}
    # COMMAND is the last field; search for it after USER= so a working
    # directory holding "COMMAND=" does not end the fields early.
    start = rest.find(' ; USER=')
    at = rest.find(' ; COMMAND=', max(start, 0))
    if not sep or at < 0:
        return None  # pam_unix session lines and the like; the COMMAND line covers them
    head, command = rest[:at], rest[at + len(' ; COMMAND='):]
    detail = {'tool': 'sudo', 'command': command}
    for part in head.split(' ; '):
        part = part.strip()
        if not part:
            continue
        key, eq, value = part.partition('=')
        if eq and key in ('TTY', 'PWD', 'USER', 'GROUP'):
            detail[{'TTY': 'tty', 'PWD': 'cwd', 'USER': 'target_user', 'GROUP': 'target_group'}[key]] = value
        elif not eq:
            detail['denied'] = part
    return 'sudo', user.strip(), detail


def events(entries, host):
    """Events from journal entries, in journal order."""
    out, groups, order = [], {}, []
    for entry in entries:
        if field(entry, '_TRANSPORT') == 'audit':
            key = (field(entry, '_BOOT_ID'), field(entry, '_AUDIT_ID'))
            if key[1] is None:
                continue
            if key not in groups:
                groups[key] = []
                order.append(('audit', key))
            groups[key].append(entry)
        else:
            order.append(('syslog', entry))
    for kind, item in order:
        if kind == 'audit':
            found = root_command(groups[item])
            if found:
                at, name, actor, detail = found
                out.append(line(host, at, name, actor, detail))
        else:
            found = syslog_event(item)
            if found:
                name, actor, detail = found
                out.append(line(host, iso(item), name, actor, detail))
    return out


def line(host, at, kind, actor, detail):
    return {'v': 1, 'source': 'host', 'host': host, 'at': at, 'kind': kind,
            'actor': actor if actor is not None else 'unknown', 'detail': detail}


def incomplete_from(entries, now=None, stale_before=None):
    """Index where a batch may end without splitting an audit event: before
    the earliest syscall event that lacks its PROCTITLE record (the last one
    the kernel writes for it), moved back while an earlier event still has
    records past it. With `now` an event older than STALE_SECONDS counts as
    complete (its missing records are not coming), but only if it starts
    before index `stale_before`: a capped read leaves its trailing events,
    whose records may follow past the cap, alone."""
    first, last, started, done = {}, {}, set(), set()
    for i, entry in enumerate(entries):
        if field(entry, '_TRANSPORT') != 'audit':
            continue
        key = (field(entry, '_BOOT_ID'), field(entry, '_AUDIT_ID'))
        first.setdefault(key, i)
        last[key] = i
        kind = field(entry, '_AUDIT_TYPE_NAME')
        if kind in ('SYSCALL', 'EXECVE'):  # EXECVE too: its SYSCALL may be lost
            started.add(key)
        elif kind == 'PROCTITLE':
            done.add(key)
    stale = -1 if now is None else (now - STALE_SECONDS) * 1_000_000
    stale_before = len(entries) if stale_before is None else stale_before
    open_events = [k for k in started - done
                   if first[k] >= stale_before or realtime(entries[first[k]]) > stale]
    cut = min((first[k] for k in open_events), default=len(entries))
    while True:
        crossing = [first[k] for k in first if first[k] < cut <= last[k]]
        if not crossing:
            return cut
        cut = min(crossing)


def read_entries(cursor, since, now):
    """Journal entries after the cursor (or since the epoch second `since` on
    the first run), settled for SETTLE_SECONDS, ending where no audit event is
    split (incomplete_from).

    Returns (entries, more, complete): more is True when the cap cut the read
    short; complete is True when everything up to the settle edge is in
    entries (nothing held back). An empty list with more False means nothing
    can be committed yet.
    """
    limit = MAX_ENTRIES
    while True:
        entries, more = read_journal(cursor, since, now, limit)
        # A capped read may end inside an event, so the stale rule waits until
        # a read reaches the edge, or an event that never completes would
        # otherwise make the reads grow without end.
        give_up = not more or limit >= MAX_ENTRIES * MAX_GROWTH
        # At the growth bound only events in the batch's first half may count
        # as stale: those block progress, the trailing ones continue next read.
        cut = incomplete_from(entries, now if give_up else None,
                              None if not more else len(entries) // 2)
        if cut > 0 or not entries:
            return entries[:cut], more, not more and cut == len(entries)
        if not more:
            return [], False, False  # only open events so far; the next run sees them whole
        if give_up:
            # Overlapping events chain across the largest read: ship it whole
            # so the cursor moves. A split event ships in two parts, marked
            # argv_incomplete and syscall_missing; nothing is dropped.
            print('<4>audit events overlap across a whole batch; one may ship in two marked parts',
                  file=sys.stderr)
            return entries, more, False
        limit *= 2  # one event spans the whole batch: read further


def read_journal(cursor, since, now, limit):
    """Up to `limit` matching journal entries; (entries, more)."""
    # --all: without it journalctl prints null for fields over 4096 bytes,
    # which would drop a long command's EXECVE record.
    args = ['journalctl', '--system', '--output=json', '--all', '--no-pager', '--quiet',
            f'--until=@{int(now) - SETTLE_SECONDS}']
    args.append(f'--after-cursor={cursor}' if cursor else f'--since=@{since}')
    proc = subprocess.Popen(args + JOURNAL_MATCHES, stdout=subprocess.PIPE, text=True)
    entries, more, size = [], False, 0
    budget = MAX_BATCH_BYTES * limit // MAX_ENTRIES
    try:
        for raw in proc.stdout:
            size += len(raw)
            if len(entries) == limit or (entries and size > budget):
                more = True
                break
            entry = json.loads(raw)
            keep = KEEP_FIELDS if entry.get('SYSLOG_IDENTIFIER') == 'nixos' else KEEP_FIELDS[:-1]
            entries.append({k: entry[k] for k in keep if k in entry})
    finally:
        if more:
            proc.kill()
        proc.stdout.close()
        status = proc.wait()
    if not more and status != 0:
        raise SystemExit(f'journalctl exited {status}')
    return entries, more


def oldest_entry():
    """Realtime (microseconds) of the oldest entry journald still holds, or None."""
    proc = subprocess.Popen(['journalctl', '--system', '--output=json', '--no-pager', '--quiet'],
                            stdout=subprocess.PIPE, text=True)
    oldest = ''
    try:
        oldest = proc.stdout.readline()
    finally:
        if oldest:
            proc.kill()
        proc.stdout.close()
        status = proc.wait()
    if not oldest:
        if status != 0:  # a failed query must not pass for an empty journal
            raise SystemExit(f'journalctl exited {status}')
        return None
    return int(json.loads(oldest)['__REALTIME_TIMESTAMP'])


def journal_gap(cursor, scanned):
    """True when journald already deleted entries newer than both the cursor
    and the scan watermark `scanned` (microseconds), so the bucket misses
    them. A cursor's t= field is its realtime."""
    after = scanned
    stamp = dict(part.partition('=')[::2] for part in (cursor or '').split(';')).get('t')
    if stamp:
        after = max(after, int(stamp, 16))
    oldest = oldest_entry()
    return oldest is not None and oldest > after


def read_credentials(path):
    values = {}
    for raw in Path(path).read_text().splitlines():
        key, eq, value = raw.strip().partition('=')
        if eq:
            values[key] = value.strip().strip('"')
    try:
        key_id, secret = values['AWS_ACCESS_KEY_ID'], values['AWS_SECRET_ACCESS_KEY']
    except KeyError:
        raise SystemExit('Credentials file lacks AWS_ACCESS_KEY_ID or AWS_SECRET_ACCESS_KEY') from None
    if not key_id or not secret or any(c in key_id + secret for c in '"\\:\n'):
        raise SystemExit('Credentials file holds an empty or malformed key')
    return key_id, secret


def object_key(host, body, now):
    stamp = dt.datetime.fromtimestamp(int(now), dt.timezone.utc)
    digest = hashlib.sha256(body).hexdigest()[:16]
    return f'host/{host}/{stamp:%Y-%m-%d}/{stamp:%Y%m%dT%H%M%SZ}-{digest}.ndjson'


def seal(args, body):
    """The batch encrypted with age to MODUS's recipient, never on disk in clear."""
    result = subprocess.run(['age', '--encrypt', '--recipient', args.recipient],
                            input=body, capture_output=True)
    if result.returncode != 0 or not result.stdout:
        # age's message names no content; the batch stays in the journal.
        raise SystemExit(f'age exited {result.returncode}; cursor kept')
    return result.stdout


def put(args, credentials, key, body, now):
    """PUT one sealed object with curl's SigV4; returns the HTTP status code."""
    key_id, secret = credentials
    retain_until = dt.datetime.fromtimestamp(int(now) + args.retention_days * 86400, dt.timezone.utc)
    with tempfile.NamedTemporaryFile(prefix='batch-', suffix='.age') as tmp:
        tmp.write(body)
        tmp.flush()
        result = subprocess.run(
            ['curl', '--silent', '--show-error', '--config', '-',
             '--aws-sigv4', f'aws:amz:{args.region}:s3',
             '--upload-file', tmp.name,
             '--header', 'Content-Type: application/octet-stream',
             # Object Lock buckets require an integrity header on PutObject.
             '--header', 'Content-MD5: ' + base64.b64encode(hashlib.md5(body).digest()).decode(),
             '--header', 'x-amz-content-sha256: ' + hashlib.sha256(body).hexdigest(),
             '--header', 'x-amz-object-lock-mode: COMPLIANCE',
             '--header', f'x-amz-object-lock-retain-until-date: {retain_until:%Y-%m-%dT%H:%M:%SZ}',
             '--connect-timeout', '10', '--max-time', '120',
             '--output', '/dev/null', '--write-out', '%{http_code}',
             f'{args.endpoint.rstrip("/")}/{args.bucket}/{key}'],
            input=f'user = "{key_id}:{secret}"\n', capture_output=True, text=True)
    if result.returncode != 0:
        # A transfer error counts as a failed upload even after a 200.
        print(f'curl exited {result.returncode}', file=sys.stderr)
        return ''
    return result.stdout.strip()


def upload(args, credentials, body, now, what):
    """PUT one object or exit with the cursor kept; marks the last upload."""
    # The key hashes the plaintext, so a retried batch lands on the same key;
    # its fresh ciphertext is a new version the extract compares by text.
    status = put(args, credentials, object_key(args.host, body, now), seal(args, body), now)
    if status != '200':
        raise SystemExit(f'Upload of {what} answered {status or "no response"}; cursor kept')
    save(args.state / 'last-upload', str(int(now)))


def save(path, text):
    tmp = path.with_name(path.name + '.tmp')
    with open(tmp, 'w') as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument('--state', type=Path, required=True)
    parser.add_argument('--credentials', required=True)
    parser.add_argument('--host', required=True)
    parser.add_argument('--endpoint', required=True)
    parser.add_argument('--region', required=True)
    parser.add_argument('--bucket', required=True)
    parser.add_argument('--recipient', required=True)
    parser.add_argument('--retention-days', type=int, default=90)
    parser.add_argument('--first-run-since', type=int, default=86400)
    args = parser.parse_args(argv)
    if not HOST.fullmatch(args.host):
        raise SystemExit('Host name must be lower-case letters, digits and dashes')
    if not RECIPIENT.fullmatch(args.recipient):
        raise SystemExit('Recipient must be an age X25519 recipient (age1...)')
    if args.retention_days < 1:
        raise SystemExit('Retention must be at least one day')
    cursor_file = args.state / 'cursor'
    # The first run's start is fixed once, so retries while the store is
    # unreachable do not let the oldest entries slide out of the window.
    since_file = args.state / 'since'
    # Microsecond up to which every matching entry was read, even when none
    # came: journald deleting only entries older than that is no gap.
    scanned_file = args.state / 'scanned'
    if cursor_file.exists() or since_file.exists():
        # scanned is written before since; if a crash lost it anyway, since
        # is the safe floor.
        scanned = int(scanned_file.read_text().strip()) if scanned_file.exists() else \
            int(since_file.read_text().strip()) * 1_000_000 if since_file.exists() else 0
        gap = journal_gap(cursor_file.read_text().strip() if cursor_file.exists() else None, scanned)
    else:
        # Never before the oldest entry, so a young host's journal is no gap.
        oldest = oldest_entry()
        start = int(time.time()) - args.first_run_since
        if oldest and oldest > start * 1_000_000:
            save(scanned_file, str(oldest))
            save(since_file, str(oldest // 1_000_000))
        else:
            save(scanned_file, str(start * 1_000_000))
            save(since_file, str(start))
        gap = False
    # After the first-run start is saved, so a bad key file does not move it.
    credentials = read_credentials(args.credentials)
    if gap:
        print('<3>journald deleted entries after the cursor before they were shipped; '
              'the bucket has a gap (runbooks/admin-access-log.md)', file=sys.stderr)
    shipped = 0
    for _ in range(MAX_BATCHES):
        cursor = cursor_file.read_text().strip() if cursor_file.exists() else None
        since = None if cursor else int(since_file.read_text().strip())
        now = time.time()
        entries, more, complete = read_entries(cursor, since, now)
        if not entries:
            if complete:
                save(scanned_file, str((int(now) - SETTLE_SECONDS) * 1_000_000))
            break
        batch = events(entries, args.host)
        if batch:
            body = b''.join(json.dumps(e, ensure_ascii=False, separators=(',', ':')).encode() + b'\n'
                            for e in batch)
            upload(args, credentials, body, now, f'{len(batch)} events')
            shipped += len(batch)
        save(cursor_file, field(entries[-1], '__CURSOR'))
        if complete:
            save(scanned_file, str((int(now) - SETTLE_SECONDS) * 1_000_000))
        if not more:
            break
    # An empty object at least every HEARTBEAT_SECONDS tells an idle host
    # from a stopped shipper: a gap in the objects then means no runs.
    beat = args.state / 'last-upload'
    now = time.time()
    if not beat.exists() or now - int(beat.read_text().strip() or 0) >= HEARTBEAT_SECONDS:
        upload(args, credentials, b'', now, 'heartbeat')
    print(f'shipped {shipped} events')
    if gap:
        raise SystemExit(1)


if __name__ == '__main__':
    main()
