import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('ship', Path(__file__).with_name('ship.py'))
ship = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ship)

BOOT = 'b0'
RECIPIENT = 'age1zlzfc0e3zzgp5npgfeev75ae902q5u4trduuud6zmclsaqlju4mqc030zj'
SEALED = b'age-sealed:'
T = '1797418481500247'  # 2026-12-16T10:54:41.500Z


def syslog(ident, message, uid='0', **extra):
    return {'_TRANSPORT': 'syslog', 'SYSLOG_IDENTIFIER': ident, 'MESSAGE': message, '_UID': uid,
            '__REALTIME_TIMESTAMP': T, '__CURSOR': 'c-' + message[:8], **extra}


def audit(audit_id, type_name, message):
    return {'_TRANSPORT': 'audit', '_BOOT_ID': BOOT, '_AUDIT_ID': audit_id,
            '_AUDIT_TYPE_NAME': type_name, 'MESSAGE': f'{type_name} {message}',
            '_SOURCE_REALTIME_TIMESTAMP': T, '__REALTIME_TIMESTAMP': T, '__CURSOR': f'a-{audit_id}-{type_name}'}


def exec_records(audit_id, key='"admin_exec"', argv='argc=2 a0="ls" a1="-la"'):
    return [
        audit(audit_id, 'SYSCALL', 'arch=c000003e syscall=59 success=yes exit=0 a0=55 items=2 ppid=10 pid=11 '
              f'auid=0 uid=0 gid=0 euid=0 suid=0 fsuid=0 egid=0 tty=pts0 ses=4 comm="ls" '
              f'exe="/nix/store/x-coreutils/bin/ls" subj=unconfined key={key}'),
        audit(audit_id, 'EXECVE', argv),
        audit(audit_id, 'CWD', 'cwd="/root"'),
        audit(audit_id, 'PROCTITLE', 'proctitle=6C73002D6C61'),
    ]


class EventsTest(unittest.TestCase):
    def one(self, entries):
        out = ship.events(entries, 'black')
        self.assertEqual(len(out), 1, out)
        self.assertEqual(out[0]['v'], 1)
        self.assertEqual(out[0]['source'], 'host')
        self.assertEqual(out[0]['host'], 'black')
        self.assertEqual(out[0]['at'], '2026-12-16T10:54:41.500Z')
        return out[0]

    def test_root_command_from_audit_records(self):
        e = self.one(exec_records('77'))
        self.assertEqual(e['kind'], 'root_command')
        self.assertEqual(e['actor'], 'root')
        self.assertEqual(e['detail']['argv'], ['ls', '-la'])
        self.assertEqual(e['detail']['cwd'], '/root')
        self.assertEqual(e['detail']['exe'], '/nix/store/x-coreutils/bin/ls')
        self.assertTrue(e['detail']['success'])
        self.assertEqual(e['detail']['session'], '4')
        self.assertEqual(e['detail']['audit_id'], 'b0:77')

    def test_hex_and_chunked_arguments(self):
        # "a b" is hex because of the space; a long argument comes in chunks.
        argv = ('argc=4 a0="echo" a1=612062 a2_len=6 a2[0]="abc" a2[1]="def" '
                'a3_len=12 a3[0]=616263 a3[1]=20C3A4')
        e = self.one(exec_records('78', argv=argv))
        self.assertEqual(e['detail']['argv'], ['echo', 'a b', 'abcdef', 'abc \u00e4'])
        self.assertNotIn('argv_incomplete', e['detail'])

    def test_missing_argument_chunk_marks_argv_incomplete(self):
        argv = 'argc=3 a0="echo" a2="x" a1_len=12 a1[0]=616263'
        e = self.one(exec_records('82', argv=argv))
        self.assertEqual(e['detail']['argv'], ['echo', 'abc', 'x'])
        self.assertTrue(e['detail']['argv_incomplete'])
        e = self.one(exec_records('84', argv='a2="x" a1[1]=646566'))
        self.assertEqual((e['detail']['argv'], e['detail']['argv_incomplete']), (['', 'def', 'x'], True))
        self.assertEqual(e['detail']['proctitle'], 'ls -la')
        e = self.one(exec_records('83', argv='argc=2 a0="echo" a1_len=6 a1[0]=616263'))
        self.assertNotIn('argv_incomplete', e['detail'])

    def test_forced_split_halves_are_both_marked(self):
        first, rest = exec_records('600')[:2], exec_records('600')[2:]
        a = self.one(first)['detail']
        self.assertEqual((a['argv'], a['records_incomplete']), (['ls', '-la'], True))
        b = self.one(rest)['detail']
        self.assertEqual((b['argv'], b['syscall_missing'], b['cwd'], b['proctitle']),
                         (None, True, '/root', 'ls -la'))

    def test_long_argv_is_cut(self):
        big = 'x' * (ship.MAX_ARGV_CHARS + 10)
        e = self.one(exec_records('79', argv=f'argc=2 a0="sh" a1="{big}"'))
        self.assertEqual(sum(map(len, e['detail']['argv'])), ship.MAX_ARGV_CHARS)
        self.assertTrue(e['detail']['argv_truncated'])

    def test_other_audit_events_are_ignored(self):
        records = exec_records('80', key='(null)')
        records.append(audit('81', 'USER_LOGIN', "pid=1 uid=0 auid=0 ses=4 msg='op=login acct=\"root\"'"))
        self.assertEqual(ship.events(records, 'black'), [])

    def test_ssh_accepted_with_fingerprint(self):
        e = self.one([syslog('sshd-session', 'Accepted publickey for root from 203.0.113.9 port 52144 ssh2: '
                             'ED25519 SHA256:AbCdEf0123')])
        self.assertEqual((e['kind'], e['actor']), ('ssh_login', 'root'))
        self.assertEqual(e['detail'], {'via': 'sshd', 'method': 'publickey', 'from': '203.0.113.9', 'port': 52144,
                                       'key_type': 'ED25519', 'key_fingerprint': 'SHA256:AbCdEf0123'})

    def test_ssh_failures(self):
        out = ship.events([
            syslog('sshd', 'Invalid user admin from 198.51.100.7 port 4022'),
            syslog('sshd', 'Connection closed by authenticating user root 198.51.100.7 port 4023 [preauth]'),
            syslog('sshd', 'Failed password for invalid user oracle from 198.51.100.7 port 4024 ssh2'),
            syslog('sshd', 'Connection closed by invalid user admin 198.51.100.7 port 4022 [preauth]'),
            syslog('sshd', 'Received disconnect from 198.51.100.7 port 4022:11: Bye Bye [preauth]'),
            syslog('sshd', 'Invalid user test user from 198.51.100.7 port 4025'),
            syslog('sshd', 'Failed publickey for root from 198.51.100.7 port 4026 ssh2: ED25519 SHA256:Zz09'),
            syslog('sshd', 'Disconnected from authenticating user root 198.51.100.7 port 4027 [preauth]'),
        ], 'black')
        self.assertEqual([(e['kind'], e['actor'], e['detail']['reason']) for e in out], [
            ('ssh_login_failed', 'admin', 'invalid_user'),
            ('ssh_login_failed', 'root', 'no_accepted_key'),
            ('ssh_login_failed', 'oracle', 'invalid_user'),
            ('ssh_login_failed', 'test user', 'invalid_user'),
            ('ssh_login_failed', 'root', 'failed_publickey'),
            ('ssh_login_failed', 'root', 'no_accepted_key'),
        ])
        self.assertEqual(out[-2]['detail']['key_fingerprint'], 'SHA256:Zz09')

    def test_lines_not_from_root_are_ignored(self):
        self.assertEqual(ship.events([syslog('sshd', 'Accepted publickey for root from 1.2.3.4 port 1 ssh2',
                                             uid='1000')], 'black'), [])

    def test_tailscale_ssh_login(self):
        e = self.one([syslog('tailscaled', 'audit: SSH login: user=root uid=0 from=100.100.26.94 '
                                           'ts_user=someone@github node=laptop.example.ts.net.')])
        self.assertEqual((e['kind'], e['actor']), ('ssh_login', 'root'))
        self.assertEqual(e['detail']['via'], 'tailscale')
        self.assertEqual(e['detail']['tailnet_user'], 'someone@github')

    def test_tailscale_refusals_and_noise(self):
        out = ship.events([
            syslog('tailscaled', 'ssh-conn-20261216T1-ab: tailnet policy does not permit you to SSH as user "root"'),
            syslog('tailscaled', 'tailssh: rejecting non-Tailscale remote address 203.0.113.4:5555'),
            syslog('tailscaled', 'ssh-session(sess-1): access granted to someone@github as ssh-user "root"'),
            syslog('tailscaled', 'magicsock: home is now derp-4 (fra)'),
            syslog('tailscaled', 'ssh-session(sess-2): starting non-pty command: [/bin/tailscaled be-child ssh '
                                 '--cmd=echo access denied]'),
        ], 'black')
        self.assertEqual([(e['kind'], e['actor'], e['detail']['reason']) for e in out],
                         [('ssh_login_failed', 'root', 'refused'), ('ssh_login_failed', 'unknown', 'refused')])

    def test_tailscale_root_command(self):
        line = ('ssh-session(sess-3): starting non-pty command: [/x/tailscaled be-child ssh --login-shell=/bin/sh '
                '--uid={uid} --gid=0 --local-user=root --remote-user=someone@github --remote-ip=100.1.2.3 '
                '--has-tty=false --cmd=systemctl restart traefik; ls]')
        e = self.one([syslog('tailscaled', line.format(uid=0))])
        self.assertEqual((e['kind'], e['actor']), ('root_command', 'someone@github'))
        self.assertEqual(e['detail']['command'], 'systemctl restart traefik; ls')
        self.assertEqual(ship.events([syslog('tailscaled', line.format(uid=1000))], 'black'), [])
        e = self.one([syslog('tailscaled', line.format(uid=0)[:-1].replace('; ls', '; printf "a'))])
        self.assertEqual((e['detail']['command'], e['detail']['command_incomplete']),
                         ('systemctl restart traefik; printf "a', True))

    def test_sudo_and_su(self):
        out = ship.events([
            syslog('sudo', 'nicolai : TTY=pts/0 ; PWD=/home/nicolai ; USER=root ; COMMAND=/run/wrappers/bin/ls -la /root'),
            syslog('sudo', 'mallory : user NOT in sudoers ; TTY=pts/1 ; PWD=/tmp ; USER=root ; COMMAND=/bin/sh'),
            syslog('sudo', 'pam_unix(sudo:session): session opened for user root(uid=0) by nicolai(uid=1000)'),
            syslog('su', 'pam_unix(su:session): session opened for user root(uid=0) by nicolai(uid=1000)'),
            syslog('sudo', 'nicolai : (command continued) --long-flag value'),
            syslog('sudo', 'nicolai : TTY=pts/0 ; PWD=/tmp/COMMAND=x ; USER=root ; COMMAND=/bin/id'),
        ], 'black')
        self.assertEqual(out[0]['detail'], {'tool': 'sudo', 'command': '/run/wrappers/bin/ls -la /root',
                                            'tty': 'pts/0', 'cwd': '/home/nicolai', 'target_user': 'root'})
        self.assertEqual(out[1]['detail']['denied'], 'user NOT in sudoers')
        self.assertEqual((out[2]['kind'], out[2]['actor'], out[2]['detail']),
                         ('sudo', 'nicolai', {'tool': 'su', 'target_user': 'root'}))
        self.assertEqual(out[3]['detail'], {'tool': 'sudo', 'command_continued': '--long-flag value'})
        self.assertEqual((out[4]['detail']['cwd'], out[4]['detail']['command']), ('/tmp/COMMAND=x', '/bin/id'))
        self.assertEqual(len(out), 5)

    def test_system_switch(self):
        top = '/nix/store/rs1v-nixos-system-black-26.05.20260707.0ad6f47'
        out = ship.events([
            syslog('nixos', f'switching to system configuration {top}', _CMDLINE=f'{top}/bin/switch-to-configuration switch'),
            syslog('nixos', f'finished switching to system configuration {top}'),
            syslog('nixos', f'switching to system configuration {top} failed (status 4)'),
        ], 'black')
        self.assertEqual([(e['kind'], e['detail']['phase']) for e in out],
                         [('system_switch', 'started'), ('system_switch', 'finished'), ('system_switch', 'failed')])
        self.assertEqual(out[2]['detail']['status'], 4)
        self.assertEqual(out[0]['detail']['action'], 'switch')
        self.assertEqual(out[1]['detail']['toplevel'], top)

    def test_byte_array_message(self):
        entry = syslog('sshd', '')
        entry['MESSAGE'] = list(b'Invalid user \xff from 1.2.3.4 port 5')
        self.assertEqual(self.one([entry])['actor'], '�')


class FakeJournal:
    """journalctl double: serves the given entries after the cursor."""

    def __init__(self, entries, oldest='0'):
        self.entries = entries
        self.oldest = oldest
        self.calls = []

    def __call__(self, args, stdout=None, text=None):
        self.calls.append(args)
        if not any(a.startswith('--until=') for a in args):
            lines = [json.dumps({'__REALTIME_TIMESTAMP': self.oldest}) + '\n']  # gap check
            return type('P', (), {'stdout': io.StringIO(''.join(lines)), 'kill': lambda s: None,
                                  'wait': lambda s: 0})()
        after = next((a.split('=', 1)[1] for a in args if a.startswith('--after-cursor=')), None)
        cursors = [e['__CURSOR'] for e in self.entries]
        start = 0 if after is None else cursors.index(after) + 1 if after in cursors else len(cursors)
        lines = [json.dumps(e) + '\n' for e in self.entries[start:]]

        class Proc:
            stdout = io.StringIO(''.join(lines))

            def kill(self):
                pass

            def wait(self):
                return 0
        return Proc()


class MainTest(unittest.TestCase):
    now = int(T) / 1e6 + 10

    def setUp(self):
        self.beats = []

    def test_heartbeat_when_idle(self):
        journal = FakeJournal([])
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(self.run_main(d, journal, []), [])
            self.run_main(d, journal, [])
            self.now += ship.HEARTBEAT_SECONDS
            self.run_main(d, journal, [])
            self.assertEqual(len(self.beats), 2)
            self.assertTrue(self.beats[0].endswith(ship.hashlib.sha256(b'').hexdigest()[:16] + '.ndjson'))
    def run_main(self, d, journal, statuses):
        creds = Path(d) / 'creds'
        creds.write_text('AWS_ACCESS_KEY_ID=AKID\nAWS_SECRET_ACCESS_KEY=s3cr/et+\n')
        puts = []

        def fake_run(args, input=None, capture_output=None, text=None):
            if args[0] == 'age':
                # Stands in for age: marks the body as sealed for this recipient.
                self.assertEqual(args[1:], ['--encrypt', '--recipient', RECIPIENT])
                return subprocess.CompletedProcess(args, 0, stdout=SEALED + input, stderr=b'')
            body = Path(args[args.index('--upload-file') + 1]).read_bytes()
            self.assertTrue(body.startswith(SEALED))
            body = body[len(SEALED):]
            if not body:  # heartbeat
                self.beats.append(args[-1])
                return subprocess.CompletedProcess(args, 0, stdout='200', stderr='')
            puts.append((args, input, body))
            return subprocess.CompletedProcess(args, 0, stdout=statuses.pop(0), stderr='')
        with patch.object(ship.subprocess, 'Popen', journal), patch.object(ship.subprocess, 'run', fake_run), \
                patch.object(ship.time, 'time', side_effect=lambda: self.now):
            ship.main(['--state', d, '--credentials', str(creds), '--host', 'black',
                       '--endpoint', 'https://s3.example.test/', '--region', 'eu-test', '--bucket', 'log',
                       '--recipient', RECIPIENT])
        return puts

    def test_cursor_advances_only_after_200(self):
        journal = FakeJournal([syslog('sshd', 'Invalid user a from 1.2.3.4 port 5'), syslog('sudo', 'noise')])
        with tempfile.TemporaryDirectory() as d:
            with self.assertRaises(SystemExit):
                self.run_main(d, journal, ['503'])
            self.assertFalse((Path(d) / 'cursor').exists())
            puts = self.run_main(d, journal, ['200'])
            self.assertEqual((Path(d) / 'cursor').read_text(), 'c-noise')
        args, config, body = puts[0]
        url = args[-1]
        self.assertRegex(url, r'^https://s3\.example\.test/log/host/black/\d{4}-\d{2}-\d{2}/'
                              r'\d{8}T\d{6}Z-[0-9a-f]{16}\.ndjson$')
        self.assertTrue(url.endswith(ship.hashlib.sha256(body).hexdigest()[:16] + '.ndjson'))
        self.assertIn('aws:amz:eu-test:s3', args)
        # Its own 90-day compliance lock, whatever the bucket's default says.
        self.assertIn('x-amz-object-lock-mode: COMPLIANCE', args)
        until = next(a for a in args if a.startswith('x-amz-object-lock-retain-until-date: '))
        self.assertEqual(until.split(': ')[1], ship.dt.datetime.fromtimestamp(
            int(self.now) + 90 * 86400, ship.dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))
        # The secret goes to curl on stdin only.
        self.assertEqual(config, 'user = "AKID:s3cr/et+"\n')
        self.assertFalse(any('s3cr' in a for a in args))
        self.assertEqual([json.loads(x)['kind'] for x in body.splitlines()], ['ssh_login_failed'])

    def test_nothing_to_ship_advances_without_upload(self):
        journal = FakeJournal([syslog('sudo', 'pam_unix(sudo:session): session closed for user root')])
        with tempfile.TemporaryDirectory() as d:
            puts = self.run_main(d, journal, [])
            self.assertEqual(puts, [])
            self.assertEqual((Path(d) / 'cursor').read_text(), 'c-pam_unix')
            self.assertTrue(any(a.startswith('--since=@') for call in journal.calls for a in call))

    def test_cap_keeps_interleaved_audit_events_together(self):
        early = str(int(T) - 10_000_000)
        records = [syslog('sshd', f'Invalid user u{i} from 1.2.3.4 port {i}', __REALTIME_TIMESTAMP=early,
                          __CURSOR=f'c{i}') for i in range(3)]
        a, b = exec_records('90'), exec_records('91')
        # Two commands' records interleaved, a syslog line between them.
        tail = [a[0], b[0], syslog('sshd', 'Invalid user mid from 1.2.3.4 port 9', __CURSOR='cm'),
                a[1], b[1], a[2], b[2], a[3], b[3]]
        journal = FakeJournal(records + tail)
        with tempfile.TemporaryDirectory() as d, patch.object(ship, 'MAX_ENTRIES', 5):
            puts = self.run_main(d, journal, ['200', '200', '200'])
        shipped = [json.loads(x) for _, _, body in puts for x in body.splitlines()]
        self.assertEqual(sorted(e['kind'] for e in shipped), ['root_command'] * 2 + ['ssh_login_failed'] * 4)
        self.assertTrue(all(e['detail']['argv'] == ['ls', '-la'] for e in shipped if e['kind'] == 'root_command'))

    def test_cut_moves_back_past_events_that_cross_it(self):
        now = int(T) / 1e6
        a, b = exec_records('1'), exec_records('2')
        # A starts, B starts, A finishes, B is still open.
        entries = [a[0], b[0], a[1], a[2], a[3], b[1]]
        self.assertEqual(ship.incomplete_from(entries), 0)
        self.assertEqual(ship.incomplete_from([syslog('sshd', 'x')] + entries, now), 1)
        self.assertEqual(ship.incomplete_from(a + b), 8)
        self.assertEqual(ship.incomplete_from(entries, now + ship.STALE_SECONDS + 1), 6)

    def test_first_run_start_survives_failed_uploads(self):
        journal = FakeJournal([syslog('sshd', 'Invalid user a from 1.2.3.4 port 5')])
        with tempfile.TemporaryDirectory() as d:
            self.now = 1_000_000.0
            with self.assertRaises(SystemExit):
                self.run_main(d, journal, ['500'])
            self.now = 1_090_000.0
            self.run_main(d, journal, ['200'])
        since = [a for call in journal.calls for a in call if a.startswith('--since=')]
        self.assertEqual(since, ['--since=@913600', '--since=@913600'])

    def test_young_journal_is_no_gap(self):
        journal = FakeJournal([syslog('sshd', 'Invalid user a from 1.2.3.4 port 5')], oldest=str(int(T) - 3_600_000_000))
        with tempfile.TemporaryDirectory() as d:
            with self.assertRaises(SystemExit) as failed:
                self.run_main(d, journal, ['500'])
            self.assertNotEqual(failed.exception.code, 1)
            self.assertEqual((Path(d) / 'since').read_text(), str(int(T) // 1_000_000 - 3600))
            self.assertEqual((Path(d) / 'scanned').read_text(), str(int(T) - 3_600_000_000))
            self.run_main(d, journal, ['200'])  # no gap reported

    def test_lost_scan_watermark_falls_back_to_the_start(self):
        journal = FakeJournal([syslog('sshd', 'Invalid user a from 1.2.3.4 port 5')])
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 'since').write_text(str(int(self.now) - 600))
            self.run_main(d, journal, ['200'])
            self.assertTrue((Path(d) / 'cursor').exists())

    def test_gap_before_the_first_upload_fails_the_run(self):
        journal = FakeJournal([syslog('sshd', 'Invalid user a from 1.2.3.4 port 5')])
        with tempfile.TemporaryDirectory() as d:
            with self.assertRaises(SystemExit):
                self.run_main(d, journal, ['500'])
            journal.oldest = str(int(T) + 1)  # journald deleted everything up to now
            with self.assertRaises(SystemExit) as failed:
                self.run_main(d, journal, ['200'])
            self.assertEqual(failed.exception.code, 1)

    def test_open_event_at_the_settle_edge_waits(self):
        a = exec_records('5')
        journal = FakeJournal([syslog('sshd', 'Invalid user a from 1.2.3.4 port 5', __CURSOR='c0')] + a[:2])
        with tempfile.TemporaryDirectory() as d:
            self.run_main(d, journal, ['200'])
            self.assertEqual((Path(d) / 'cursor').read_text(), 'c0')
            journal.entries += a[2:]
            puts = self.run_main(d, journal, ['200'])
            self.assertEqual((Path(d) / 'cursor').read_text(), a[3]['__CURSOR'])
        self.assertEqual(json.loads(puts[0][2])['detail']['argv'], ['ls', '-la'])

    def test_event_missing_records_ships_after_the_stale_limit(self):
        journal = FakeJournal(exec_records('6')[:1])
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(self.run_main(d, journal, []), [])
            self.now += ship.STALE_SECONDS
            puts = self.run_main(d, journal, ['200'])
        event = json.loads(puts[0][2])
        self.assertEqual((event['kind'], event['detail']['argv']), ('root_command', None))

    def test_crossing_events_at_the_start_of_a_capped_batch(self):
        a, b = exec_records('1'), exec_records('2')
        journal = FakeJournal([a[0], b[0], a[1], a[2], a[3], b[1], b[2], b[3]])
        with tempfile.TemporaryDirectory() as d, patch.object(ship, 'MAX_ENTRIES', 3):
            puts = self.run_main(d, journal, ['200'] * 3)
        shipped = [json.loads(x) for _, _, body in puts for x in body.splitlines()]
        self.assertEqual([e['detail']['argv'] for e in shipped], [['ls', '-la']] * 2)

    def test_capped_backlog_older_than_the_stale_limit(self):
        journal = FakeJournal([r for i in range(4) for r in exec_records(str(200 + i))])
        self.now += 3600
        with tempfile.TemporaryDirectory() as d, patch.object(ship, 'MAX_ENTRIES', 6):
            puts = self.run_main(d, journal, ['200'] * 4)
        shipped = [json.loads(x) for _, _, body in puts for x in body.splitlines()]
        self.assertEqual([e['detail']['argv'] for e in shipped], [['ls', '-la']] * 4)

    def test_byte_budget_ends_a_batch(self):
        records = [syslog('sshd', f'Invalid user u{i} from 1.2.3.4 port {i}', __CURSOR=f'c{i}') for i in range(4)]
        journal = FakeJournal(records)
        size = len(json.dumps(records[0])) + 1
        with tempfile.TemporaryDirectory() as d, patch.object(ship, 'MAX_BATCH_BYTES', 2 * size + 5):
            puts = self.run_main(d, journal, ['200'] * 2)
        self.assertEqual([len(body.splitlines()) for _, _, body in puts], [2, 2])

    def test_growth_bound_forces_only_the_blocking_event(self):
        lost = exec_records('300')[:1]  # SYSCALL only; the rest never came
        whole = [r for i in range(3) for r in exec_records(str(301 + i))]
        journal = FakeJournal(lost + whole)
        self.now += 3600
        with tempfile.TemporaryDirectory() as d, patch.object(ship, 'MAX_ENTRIES', 3), \
                patch.object(ship, 'MAX_GROWTH', 2):
            puts = self.run_main(d, journal, ['200'] * 6)
        shipped = [json.loads(x) for _, _, body in puts for x in body.splitlines()]
        self.assertEqual([e['detail']['argv'] for e in shipped], [None] + [['ls', '-la']] * 3)

    def test_quiet_host_rotation_is_no_gap(self):
        journal = FakeJournal([syslog('sshd', 'Invalid user a from 1.2.3.4 port 5', __CURSOR='s=a;i=1;t=1')])
        with tempfile.TemporaryDirectory() as d:
            self.run_main(d, journal, ['200'])
            journal.entries = []  # nothing new; unrelated logs rotated the old entry away
            journal.oldest = str(int(self.now) * 1_000_000 - 30_000_000)
            self.now += 60
            self.run_main(d, journal, [])  # no SystemExit: the scan reached past the oldest entry

    def test_orphan_execve_ships_as_partial_command(self):
        e = ship.events(exec_records('400')[1:], 'black')
        self.assertEqual(len(e), 1)
        self.assertEqual((e[0]['kind'], e[0]['detail']['argv'], e[0]['detail']['syscall_missing']),
                         ('root_command', ['ls', '-la'], True))
        self.assertIsNone(e[0]['detail']['success'])
        # An orphaned EXECVE still holds the batch end like a SYSCALL does.
        self.assertEqual(ship.incomplete_from(exec_records('401')[1:2]), 0)

    def test_overlapping_chain_past_the_growth_bound_still_moves(self):
        # Each event opens before the previous one closes, across every read.
        events = [exec_records(str(500 + i)) for i in range(6)]
        chain = [events[0][0]]
        for i in range(6):
            chain += events[i][1:3] + ([events[i + 1][0]] if i < 5 else []) + events[i][3:]
        journal = FakeJournal(chain)
        with tempfile.TemporaryDirectory() as d, patch.object(ship, 'MAX_ENTRIES', 2), \
                patch.object(ship, 'MAX_GROWTH', 2):
            puts = self.run_main(d, journal, ['200'] * 20)
            self.assertEqual((Path(d) / 'cursor').read_text(), chain[-1]['__CURSOR'])
        shipped = [json.loads(x) for _, _, body in puts for x in body.splitlines()]
        self.assertGreaterEqual(len(shipped), 6)

    def test_cap_inside_a_burst_of_commands(self):
        # A batch that starts with audit records and ends mid-event.
        journal = FakeJournal([r for i in range(4) for r in exec_records(str(100 + i))])
        with tempfile.TemporaryDirectory() as d, patch.object(ship, 'MAX_ENTRIES', 6):
            puts = self.run_main(d, journal, ['200'] * 4)
        shipped = [json.loads(x) for _, _, body in puts for x in body.splitlines()]
        self.assertEqual(len(shipped), 4)

    def test_journal_gap_from_cursor_time(self):
        def proc():
            oldest = io.StringIO(json.dumps({'__REALTIME_TIMESTAMP': str(0x200)}) + '\n')
            return type('P', (), {'stdout': oldest, 'kill': lambda s: None, 'wait': lambda s: 0})()
        with patch.object(ship.subprocess, 'Popen', side_effect=lambda *a, **k: proc()):
            self.assertTrue(ship.journal_gap('s=a;i=1;b=c;m=1;t=1ff;x=0', 0))
            self.assertFalse(ship.journal_gap('s=a;i=1;b=c;m=1;t=200;x=0', 0))
            self.assertFalse(ship.journal_gap(None, 0x200))
            self.assertTrue(ship.journal_gap(None, 0x1ff))

    def test_curl_error_after_200_is_a_failed_upload(self):
        done = subprocess.CompletedProcess([], 18, stdout='200', stderr='')
        args = type('A', (), {'region': 'r', 'endpoint': 'https://e', 'bucket': 'b', 'retention_days': 90})()
        with patch.object(ship.subprocess, 'run', return_value=done):
            self.assertEqual(ship.put(args, ('k', 's'), 'host/x', b'{}\n', 0), '')

if __name__ == '__main__':
    unittest.main()
