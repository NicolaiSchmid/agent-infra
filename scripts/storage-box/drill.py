"""Import one extracted archive into a capped, network-isolated local backend.
Requires the archived backend image locally and an installed Convex CLI main.js.
Never points at production: uses a fresh Docker internal network with no published ports.
A restored copy is removed after use (DSFA section 2.5, OP-43 no. 3): whether the
drill passes or fails, the container, its network, the restored state and the
extracted archive directory itself are deleted. Only a drill that passed and removed
everything writes its receipt, to --receipt outside that directory; it holds counts
and digests, no records.
"""
import argparse
import fcntl
import hashlib
import json
import os
import shutil
import signal
import sys
from pathlib import Path
import subprocess
import tarfile
import time
import urllib.request
import zipfile


# Deferred while a restored copy is being removed.
STOP_SIGNALS = {signal.SIGTERM, signal.SIGINT}


def inventory(path):
    records, blobs = {}, {}
    with zipfile.ZipFile(path) as z:
        for name in z.namelist():
            if name.endswith('/documents.jsonl') and not name.startswith('_tables/'):
                rows = [json.loads(line) for line in z.read(name).splitlines() if line]
                if name == '_storage/documents.jsonl':
                    for row in rows:
                        row.pop('internalId', None)  # backend-local storage address
                records[name] = sorted(json.dumps(row, sort_keys=True) for row in rows)
            elif name.startswith('_storage/') and not name.endswith('/'):
                blobs[name] = hashlib.sha256(z.read(name)).hexdigest()
    return records, blobs


def main():
    p = argparse.ArgumentParser()
    p.add_argument('archive', type=Path)
    p.add_argument('--cli', required=True, type=Path)
    p.add_argument('--receipt', required=True, type=Path,
                   help='where the non-sensitive receipt goes; must be outside ARCHIVE, which is deleted')
    a = p.parse_args()
    # A terminated drill unwinds like a failed one, so its cleanup runs.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    root = a.archive.resolve()
    receipt_path = a.receipt.resolve()
    if receipt_path.is_relative_to(root):
        p.error('--receipt must be outside the archive directory, which the drill deletes')
    if receipt_path.exists():
        p.error(f'{receipt_path} exists; each drill writes a new receipt')
    if not (receipt_path.parent.is_dir() and os.access(receipt_path.parent, os.W_OK)):
        p.error(f'{receipt_path.parent} is not a writable directory for the receipt')
    # Refuse anything that is not exactly an extracted Convex archive before
    # deleting it: its three files, plus at most the age payload. A leftover
    # exercise-* directory means an interrupted drill whose container may still
    # run; it is refused so the operator removes that first.
    # One drill per extraction: the lock is held until the directory is gone.
    try:
        lock = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as error:
        p.error(f'{root} cannot be locked for this drill: {error}')
    entries = {entry.name: entry for entry in root.iterdir()} if root.is_dir() else {}
    required = ('manifest.json', 'recovery.tar', 'export.zip')
    extra = [n for n, e in entries.items() if n not in required
             and not (n == 'payload.tar.age' and e.is_file() and not e.is_symlink())]
    missing = [n for n in required if not (n in entries and entries[n].is_file() and not entries[n].is_symlink())]
    if missing or extra:
        p.error(f'{root} is not an extracted Convex product archive '
                f'(missing {missing}, unexpected {sorted(extra)})')
    leftovers = []
    receipt = None
    try:
        receipt = drill(root, a.cli, leftovers)
    finally:
        # SIGTERM and Ctrl-C wait until the restored copy is gone and reported.
        signal.pthread_sigmask(signal.SIG_BLOCK, STOP_SIGNALS)
        shutil.rmtree(root, ignore_errors=True)
        if root.exists():
            leftovers.append(f'directory {root}')
        if leftovers:
            print('restored copy not fully removed, no receipt written; delete by hand: '
                  + ', '.join(leftovers)
                  + " (every drill's resources: docker ps -a / docker network ls --filter name=product-restore-)",
                  file=sys.stderr)
            sys.exit(1)
        print(f'removed restored copy {root}')
        # Cleanup is done and reported: a stop signal that arrived during it now
        # ends the drill before any receipt is written.
        signal.pthread_sigmask(signal.SIG_UNBLOCK, STOP_SIGNALS)
    # Only a drill that verified the restore and removed every copy gets a receipt.
    with receipt_path.open('x') as out:
        out.write(json.dumps(dict(receipt, restored_copy_removed=True), indent=2))
    print(f"{receipt['deployment']}: records, blob SHA256s, instance access and archived image verified in isolation")


def drill(root, cli, leftovers):
    os.umask(0o077)
    manifest = json.loads((root / 'manifest.json').read_text())
    with tarfile.open(root / 'recovery.tar') as tar:
        info = json.load(tar.extractfile('runtime/container.json'))[0]
        key = tar.extractfile(f"secrets/convex-{manifest['deployment']}-admin-key").read().decode().strip()
        environment = dict(value.split('=', 1) for value in info['Config']['Env'])
        env_member = 'runtime/application-environment.json'
        app_env = json.load(tar.extractfile(env_member)) if env_member in tar.getnames() else None
    image = info['Image']
    subprocess.run(['docker', 'image', 'inspect', image], stdout=subprocess.DEVNULL, check=True)
    suffix = str(time.time_ns())
    name, network = 'product-restore-' + suffix, 'product-restore-net-' + suffix
    work = root / ('exercise-' + suffix)
    work.mkdir(mode=0o700)
    (work / 'data').mkdir(mode=0o700)
    (work / 'backend.env').write_text('\n'.join([
        'INSTANCE_NAME=' + environment['INSTANCE_NAME'],
        'INSTANCE_SECRET=' + environment['INSTANCE_SECRET'],
        'CONVEX_CLOUD_ORIGIN=http://127.0.0.1:3210',
        'CONVEX_SITE_ORIGIN=http://127.0.0.1:3211',
        'DISABLE_BEACON=true', 'DISABLE_METRICS_ENDPOINT=true', 'RUST_LOG=warn']) + '\n')
    started = time.monotonic()
    try:
        subprocess.run(['docker', 'network', 'create', '--internal', network], stdout=subprocess.DEVNULL, check=True)
        subprocess.run(['docker', 'run', '-d', '--name', name, '--network', network,
                        '--memory', '3072m', '--memory-swap', '3072m', '--cpus', '2',
                        '--pids-limit', '256', '--log-driver', 'json-file', '--log-opt', 'max-size=5m',
                        '--env-file', str(work / 'backend.env'),
                        '--mount', f'type=bind,source={work / "data"},target=/convex/data',
                        image], stdout=subprocess.DEVNULL, check=True)
        network_info = json.loads(subprocess.check_output(['docker', 'network', 'inspect', network]))[0]
        assert network_info['Internal'] is True
        inspect = json.loads(subprocess.check_output(['docker', 'inspect', name]))[0]
        address = inspect['NetworkSettings']['Networks'][network]['IPAddress']
        assert address and not inspect['HostConfig']['PortBindings']
        url = 'http://' + address + ':3210'

        def request(path, body=None):
            req = urllib.request.Request(url + path,
                data=json.dumps(body).encode() if body is not None else None,
                headers={'Authorization': 'Convex ' + key, 'Content-Type': 'application/json'})
            return urllib.request.urlopen(req, timeout=120)

        for _ in range(60):
            try:
                with request('/version') as response:
                    assert response.status == 200
                break
            except OSError:
                time.sleep(1)
        else:
            raise RuntimeError('isolated backend did not start')
        env = os.environ.copy()
        # Explicit isolated-address credentials prevent accidental production selection.
        for var in list(env):
            if var.startswith('CONVEX_'):
                env.pop(var)
        env.update(CONVEX_SELF_HOSTED_URL=url, CONVEX_SELF_HOSTED_ADMIN_KEY=key,
                   CONVEX_DISABLE_TELEMETRY='1')
        (work / 'package.json').write_text('{"name":"isolated-product-restore","private":true,"dependencies":{"convex":"*"}}')
        with (work / 'import.log').open('wb') as log:
            subprocess.run(['node', str(cli.resolve()), 'import', '--replace-all', '-y',
                            str(root / 'export.zip')], cwd=work, env=env, stdout=log,
                           stderr=subprocess.STDOUT, check=True, timeout=1800)
        if app_env is not None:
            changes = [{'name': row['name'], 'value': row['value']} for row in app_env]
            with request('/api/update_environment_variables', {'changes': changes}) as response:
                assert response.status == 200
            with request('/api/query', {'path': '_system/cli/queryEnvironmentVariables', 'args': {}, 'format': 'json'}) as response:
                restored_env = json.load(response)
            assert {row['name']: row['value'] for row in restored_env['value']} == {row['name']: row['value'] for row in app_env}
        with request('/api/export/request/zip?includeStorage=true', {}) as response:
            assert response.status == 200
        for _ in range(180):
            with request('/api/query', {'path': '_system/cli/exports:getLatest', 'args': {}, 'format': 'json'}) as response:
                export = json.load(response)['value']
            if export['state'] == 'completed':
                break
            if export['state'] == 'failed':
                raise RuntimeError('isolated re-export failed')
            time.sleep(1)
        else:
            raise RuntimeError('isolated export timed out')
        with request('/api/export/zip/' + str(export['start_ts'])) as response:
            (work / 'restored.zip').write_bytes(response.read())
        expected, expected_blobs = inventory(root / 'export.zip')
        actual, actual_blobs = inventory(work / 'restored.zip')
        assert expected == actual, 'restored records differ'
        assert expected_blobs == actual_blobs, 'restored blob SHA256s differ'
        receipt = dict(deployment=manifest['deployment'], archive=manifest,
                       verified_records=sum(len(rows) for table, rows in expected.items() if table != '_storage/documents.jsonl'),
                       verified_storage_records=len(expected.get('_storage/documents.jsonl', [])),
                       verified_tables=len(expected), verified_blobs=len(expected_blobs),
                       application_environment_verified=app_env is not None,
                       instance_secret_admin_access=True, isolated_network=True,
                       image=image, elapsed_seconds=round(time.monotonic() - started, 2))
        return receipt
    except BaseException:
        # Only the backend's exit state, never its log lines: they can name
        # restored records and would outlive the restored copy.
        try:
            state = subprocess.run(['docker', 'inspect', '--format',
                                    '{{.State.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}}', name],
                                   capture_output=True, text=True, timeout=30).stdout.strip()
        except Exception:
            state = 'unknown'
        print(f'isolated backend: {state or "not created"}', file=sys.stderr)
        raise
    finally:
        # Only resources created by this invocation; never global prune. Stop
        # signals wait until cleanup is done (unblocked in main); every Docker
        # call is time-limited so a hung daemon cannot hold the cleanup.
        signal.pthread_sigmask(signal.SIG_BLOCK, STOP_SIGNALS)
        helper = name + '-cleanup'
        pending = {f'container {c}': (['rm', '-f', '-v', c], ['ps', '-a', '-q', '--filter', f'name=^/{c}$'])
                   for c in (name, helper)}
        pending[f'network {network}'] = (['network', 'rm', network], ['network', 'ls', '-q', '--filter', f'name=^{network}$'])
        leftovers.extend(pending)
        # The backend wrote the restored database as its own user; a named helper
        # with the same image removes it, so the directory can be deleted
        # without root. Whether files are left is checked once the whole
        # directory is removed.
        try:
            subprocess.run(['docker', 'rm', '-f', '-v', name], capture_output=True, timeout=120)
            subprocess.run(['docker', 'run', '--rm', '--name', helper, '--network', 'none',
                            '--entrypoint', '/bin/sh',
                            '--mount', f'type=bind,source={work / "data"},target=/data',
                            image, '-c', 'rm -rf /data/* /data/.[!.]*'], capture_output=True, timeout=120)
        except Exception:
            pass
        # Every Docker resource counts as left over until a listing confirms it
        # is gone, even if a Docker command raises on the way.
        for label, (remove, listing) in pending.items():
            try:
                subprocess.run(['docker', *remove], capture_output=True, timeout=120)
                check = subprocess.run(['docker', *listing], capture_output=True, timeout=120)
                if check.returncode == 0 and not check.stdout.strip():
                    leftovers.remove(label)
            except Exception:
                pass

if __name__ == '__main__':
    main()
