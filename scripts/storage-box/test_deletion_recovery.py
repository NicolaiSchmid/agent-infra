import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import backup
import deletion_recovery as recovery


CONVEX = Path(__file__).resolve().parents[2] / 'hosts/black/convex.nix'


class AnchorHook(unittest.TestCase):
    @unittest.skipUnless(CONVEX.exists() and shutil.which('jq'), 'requires repository and jq')
    def test_only_successful_anchor_reaches_export(self):
        source = CONVEX.read_text()
        self.assertLess(source.index('deletionRecovery:anchor'), source.index('/api/export/request/zip'))
        hook = source.split("lib.optionalString anchored ''", 1)[1].split("''}", 1)[0]
        script = """
        url=fixture
        auth=fixture
        answer=$1
        curl() { echo "$answer"; }
        """ + hook + 'echo "export $anchor"'
        for status, value, allowed in [('success', 'anchor1', True), ('error', 'anchor1', False),
                                       ('success', None, False), ('success', '', False)]:
            answer = json.dumps(dict(status=status, value=value))
            result = subprocess.run(['bash', '-euo', 'pipefail', '-c', script, 'test', answer],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode == 0, allowed)
            self.assertEqual(result.stdout, 'export anchor1\n' if allowed else '')


class Recovery(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.state = self.root / 'state'
        self.state.mkdir()
        self.bundle = self.root / 'bundle'
        self.export = self.root / 'export.zip'
        self.manifest = self.root / 'manifest.json'
        with zipfile.ZipFile(self.export, 'w') as archive:
            archive.writestr('table/documents.jsonl', '{}')
        self.entry = dict(deployment='june-prod', export_ts='123', started_ms=recovery.now()-1000,
                          deletion_anchor='first', sha256=recovery.digest(self.export))
        self.manifest.write_text(json.dumps(self.entry))
        self.entries = [self.entry]
        self.collect = ['13220', 'key', 'recipient', self.state]
        self.calls = []
        self.count = 2
        self.fail = None
        self.enterContext(patch.object(subprocess, 'check_output', side_effect=lambda *a, **k: json.dumps(self.entries)))
        self.enterContext(patch.object(subprocess, 'run', side_effect=self.run_command))

    def run_command(self, command, **kwargs):
        self.calls.append(command)
        if command[0] == '/cutover':
            return
        self.assertEqual(command[:4], ['pnpm', 'exec', 'tsx', 'scripts/deletion-recovery/operator.ts'])
        if command[4] == self.fail:
            raise subprocess.CalledProcessError(1, command)
        if command[4] == 'collect':
            port, key, anchor, recipient, path = command[5:]
            self.assertEqual((port, key, recipient), ('13220', 'key', 'recipient'))
            ledger = Path(path)
            self.assertFalse(ledger.exists())
            ledger.write_text(f'ciphertext-{anchor}-{self.count}')
            result = dict(throughMs=recovery.now(), count=self.count, sha256=recovery.digest(ledger))
            return subprocess.CompletedProcess(command, 0, stdout=json.dumps(result))
        self.assertEqual(command[4], 'replay')
        return subprocess.CompletedProcess(command, 0, stdout='')

    def invoke(self, *args):
        with patch.object(sys, 'argv', ['operator', *map(str, args)]):
            recovery.main()

    def freeze(self):
        self.invoke('refresh', *self.collect)
        self.invoke('freeze', *self.collect, self.bundle, self.manifest)
        self.receipt = self.bundle / 'receipt.json'
        self.expected = recovery.digest(self.receipt)
        self.promote = ['promote', 3333, 'isolated-key', self.bundle, 'identity',
                        self.root, self.expected, '/cutover']

    def test_backup_manifest_and_index_only_after_borg_success(self):
        for suffix in ('-admin-key', '.env'):
            (self.root / ('convex-june-prod' + suffix)).write_text('fixture')
        index = self.state / 'deletion-anchors.json'
        args = ['backup', 'june-prod', str(self.export), '123', '--state', str(self.state),
                '--config', str(self.root), '--secrets', str(self.root), '--deletion-anchor',
                'first', '--started-ms', str(self.entry['started_ms'])]

        def borg(command, **kwargs):
            manifest = json.loads((kwargs['cwd'] / 'manifest.json').read_text())
            self.assertEqual(recovery.binding(manifest), self.entry)
            return subprocess.CompletedProcess(command, 0, stdout='{}')

        with patch.object(sys, 'argv', args), patch.object(subprocess, 'check_output',
                return_value='{"encryption":{"mode":"repokey-blake2"}}'), patch.object(subprocess, 'run') as run:
            run.side_effect = subprocess.CalledProcessError(1, 'borg')
            with self.assertRaises(subprocess.CalledProcessError):
                backup.main()
            self.assertFalse(index.exists())
            run.side_effect = borg
            backup.main()
            self.assertEqual(json.loads(index.read_text()), self.entries)

    def test_rollover_preserves_good_copy_on_regression_and_expires_during_outage(self):
        older = dict(self.entry, started_ms=self.entry['started_ms']-recovery.DAY, deletion_anchor='older')
        self.entries.append(older)
        self.invoke('refresh', *self.collect)
        self.assertEqual([cmd[7] for cmd in self.calls], ['first', 'older'])
        self.count = 1
        with self.assertRaises(ValueError):
            self.invoke('refresh', *self.collect)
        self.assertEqual(sorted(p.read_text() for p in self.state.glob('*/*.age')),
                         ['ciphertext-first-2', 'ciphertext-older-2'])
        self.count = 3
        self.invoke('refresh', *self.collect)
        self.assertEqual(len(list(self.state.glob('*/*.age'))), 2)
        with patch.object(recovery, 'now', return_value=older['started_ms']+recovery.WINDOW), \
                patch.object(subprocess, 'check_output', side_effect=TimeoutError):
            with self.assertRaises(TimeoutError):
                self.invoke('refresh', *self.collect)
        self.assertEqual([p.read_text() for p in self.state.glob('*/*.age')], ['ciphertext-first-3'])

    def test_only_verified_replay_allows_cutover(self):
        self.freeze()
        self.fail = 'replay'
        with self.assertRaises(subprocess.CalledProcessError):
            self.invoke(*self.promote)
        self.assertFalse(any(c[0] == '/cutover' for c in self.calls))
        self.fail = None
        self.invoke(*self.promote)
        info = json.loads(self.receipt.read_text())
        self.assertEqual(self.calls[-2][4:], ['replay', '3333', 'isolated-key', str(self.bundle / 'ledger.age'),
                                              'identity', info['sha256'], 'first', str(info['freezeMs'])])
        self.assertEqual(self.calls[-1], ['/cutover', '3333'])

    def test_bad_evidence_never_reaches_replay_or_cutover(self):
        self.freeze()
        self.calls.clear()
        info = json.loads(self.receipt.read_text())
        for change in (dict(freezeMs=None), dict(throughMs=info['freezeMs']-1),
                       dict(throughMs=recovery.now()+60000), dict(backup=dict(self.entry, deletion_anchor='other'))):
            self.receipt.write_text(json.dumps(dict(info, **change)))
            self.promote[-2] = recovery.digest(self.receipt)
            with self.assertRaises(ValueError):
                self.invoke(*self.promote)
        self.receipt.write_text(json.dumps(info))
        with self.assertRaises(ValueError):
            self.invoke(*self.promote)
        self.promote[-2] = self.expected
        for path in (self.export, self.manifest, self.bundle / 'ledger.age'):
            original = path.read_bytes()
            path.write_bytes(b'{}')
            with self.assertRaises((ValueError, KeyError)):
                self.invoke(*self.promote)
            path.write_bytes(original)
        self.assertEqual(self.calls, [])

    def test_failed_final_poll_cannot_issue_bundle(self):
        self.invoke('refresh', *self.collect)
        self.fail = 'collect'
        with self.assertRaises(subprocess.CalledProcessError):
            self.invoke('freeze', *self.collect, self.bundle, self.manifest)
        self.assertFalse(self.bundle.exists())
