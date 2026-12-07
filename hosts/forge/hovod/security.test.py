"""Targeted regressions for privileged path setup and secret provisioning."""
import http.server
import importlib.util
import json
import os
from pathlib import Path
import pwd
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('hovod_initialize', HERE / 'initialize.py')
initializer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(initializer)


class InitializationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.state = self.base / 'state'
        self.envfile = self.state / 'private/runtime.env'
        self.user = pwd.getpwuid(os.geteuid()).pw_name

    def initialize(self):
        initializer.initialize(str(self.state), str(self.envfile), self.user)

    def test_root_controlled_parents_and_private_env(self):
        self.initialize()
        self.envfile.write_text('UNCHANGED=synthetic\n')
        self.envfile.chmod(0o644)
        self.initialize()
        for path, mode in [('garage', 0o711), ('garage/meta', 0o700), ('garage/data', 0o700),
                           ('private', 0o700), ('private/runtime.env', 0o600)]:
            self.assertEqual(stat.S_IMODE((self.state / path).stat().st_mode), mode)
        self.assertEqual(self.envfile.read_text(), 'UNCHANGED=synthetic\n')

    def test_rejects_links_at_every_initialized_path_without_touching_target(self):
        for relative in ['', 'private', 'private/runtime.env', 'tailscale', 'mysql', 'redis',
                         'garage', 'garage/meta', 'garage/data', 'garage/config.toml',
                         'uploads', 'work', 'home']:
            with self.subTest(path=relative):
                if self.state.exists():
                    shutil.rmtree(self.state)
                self.initialize()
                path = self.state / relative
                target = self.base / 'outside'
                target.mkdir(exist_ok=True)
                target.chmod(0o751)
                (target / 'sentinel').write_text('must stay unchanged')
                if path.is_dir():
                    shutil.rmtree(path)
                elif path.exists():
                    path.unlink()
                path.symlink_to(target, target_is_directory=True)
                with self.assertRaises((OSError, ValueError)):
                    self.initialize()
                self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o751)
                self.assertEqual((target / 'sentinel').read_text(), 'must stay unchanged')
                path.unlink()

    def test_rejects_symlinked_ancestor(self):
        real = self.base / 'real'
        real.mkdir()
        (self.base / 'alias').symlink_to(real, target_is_directory=True)
        with self.assertRaises(OSError):
            initializer.initialize(str(self.base / 'alias/state'), str(self.base / 'alias/state/private/runtime.env'), self.user)
        self.assertEqual(list(real.iterdir()), [])

    def test_open_descriptor_cannot_be_redirected_by_path_swap(self):
        parent = self.base / 'parent'
        parent.mkdir()
        (parent / 'leaf').mkdir()
        outside = self.base / 'outside'
        outside.mkdir(mode=0o751)
        original_open = initializer.open_directory
        def swap_after_open(fd, name):
            opened = original_open(fd, name)
            (parent / 'leaf').rename(parent / 'original')
            (parent / 'leaf').symlink_to(outside, target_is_directory=True)
            return opened
        fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            with mock.patch.object(initializer, 'open_directory', side_effect=swap_after_open):
                child = initializer.directory(fd, 'leaf', os.geteuid(), os.getegid(), 0o700, {os.geteuid()})
                os.close(child)
        finally:
            os.close(fd)
        self.assertEqual(stat.S_IMODE(outside.stat().st_mode), 0o751)
        self.assertEqual(stat.S_IMODE((parent / 'original').stat().st_mode), 0o700)


class ProvisioningTests(unittest.TestCase):
    def test_secret_only_in_loopback_body_and_errors_do_not_echo_it(self):
        requests = []
        reply_status = 200
        secret = 'synthetic-secret-never-in-argv'
        token = 'synthetic-admin-token'
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                requests.append((self.path, self.headers['Authorization'], json.loads(self.rfile.read(int(self.headers['Content-Length'])))))
                self.send_response(reply_status)
                self.end_headers()
                self.wfile.write(secret.encode())
            def log_message(self, *_):
                pass
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            env = os.environ | {'HOVOD_ADMIN_PORT': str(server.server_port), 'S3_ACCESS_KEY_ID': 'GKsynthetic',
                                'S3_SECRET_ACCESS_KEY': secret, 'GARAGE_ADMIN_TOKEN': token,
                                'HTTP_PROXY': 'http://127.0.0.1:1'}
            for reply_status in (200, 500):
                result = subprocess.run([sys.executable, str(HERE / 'provision-key.py')], env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode == 0, reply_status == 200)
                self.assertNotIn(secret, result.stdout + result.stderr)
                self.assertNotIn(token, result.stdout + result.stderr)
                self.assertEqual(requests[-1], ('/v1/key/import', 'Bearer ' + token,
                    {'accessKeyId': 'GKsynthetic', 'secretAccessKey': secret, 'name': 'hovod'}))
        finally:
            server.shutdown()
            thread.join()
            server.server_close()


if __name__ == '__main__':
    unittest.main()
