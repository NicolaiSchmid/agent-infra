"""Archive completed exports and executor and data database dumps; no raw live
database or object-store reads."""
import argparse
from contextlib import ExitStack
import gzip
import hashlib
import json
import os
import re
import stat
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile
import urllib.request


def inspect_export(path):
    with zipfile.ZipFile(path) as archive:
        if archive.testzip() is not None:
            raise ValueError('corrupt export')
        names = archive.namelist()
        if not any(n.endswith('/documents.jsonl') for n in names):
            raise ValueError('no Convex records in export')
        return {'entries': len(names), 'zip_bytes': Path(path).stat().st_size,
                'uncompressed_bytes': sum(i.file_size for i in archive.infolist())}


def bundle_repository(repository, target):
    """Bundle a bare git repository as its owner; root never runs git on it."""
    if not repository.is_dir():
        return {'agent_source': 'absent'}
    owner = repository.stat()
    git = ['git', '-c', 'core.hooksPath=/dev/null', '-C', str(repository)]
    if owner.st_uid != os.geteuid():
        git = ['setpriv', f'--reuid={owner.st_uid}', f'--regid={owner.st_gid}', '--clear-groups', *git]
    env = {'PATH': os.environ['PATH'], 'HOME': '/nonexistent',
           'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null'}
    if not subprocess.check_output([*git, 'for-each-ref'], env=env).strip():
        return {'agent_source': 'empty'}
    with target.open('wb') as output:
        subprocess.run([*git, 'bundle', 'create', '-', '--all'], env=env, stdout=output, check=True)
    # A full bundle lists its heads without a repository.
    subprocess.run(['git', 'bundle', 'list-heads', str(target)], env=env,
                   stdout=subprocess.DEVNULL, check=True)
    with target.open('rb') as source:
        digest = hashlib.file_digest(source, 'sha256').hexdigest()
    return {'agent_source': 'bundled', 'agent_source_sha256': digest}


DIGEST = re.compile(r'sha256:[a-f0-9]{64}')
AGENT = re.compile(r'[a-z0-9][a-z0-9-]{0,62}')
COMMIT_RECORD = re.compile(r'[a-f0-9]{40}\.json')
COMMIT = re.compile(r'[a-f0-9]{40}')


def valid_record(record, agent, name):
    """eve-deployments `parseBuildRecord` (src/agent-source/artifact-store.ts),
    plus the record's own path: its `restore` refuses the whole backup on one
    record that fails it, so such a record never enters the archive."""
    text = lambda key: isinstance(record.get(key), str)
    return (isinstance(record, dict) and record.get('agent') == agent
            and text('commit') and record['commit'] + '.json' == name
            and text('agentTree') and COMMIT.fullmatch(record['agentTree'])
            and all(text(k) and DIGEST.fullmatch(record[k]) for k in ('digest', 'toolchain', 'environment'))
            and record.get('protocol') == 2
            and type(record.get('bytes')) is int and abs(record['bytes']) <= 2 ** 53 - 1
            and text('builtAt'))


def referenced_digests(export):
    """Bundles the snapshot can hand to a runner: active releases and open runs,
    the rule of June's apps/june/convex/hostedRuns/builds.ts `referenced`."""
    digests = set()
    with zipfile.ZipFile(export) as archive:
        names = set(archive.namelist())
        for table, status in (('hostedReleases', 'active'), ('hostedRuns', 'open')):
            if table + '/documents.jsonl' not in names:
                continue
            for line in archive.read(table + '/documents.jsonl').splitlines():
                row = json.loads(line) if line.strip() else {}
                if row.get('status') != status:
                    continue
                if not isinstance(row.get('artifact'), str) or not DIGEST.fullmatch(row['artifact']):
                    raise ValueError(f'invalid artifact digest in {table}')
                digests.add(row['artifact'])
    return sorted(digests)


def retention_references(export):
    """Match June's retentionReferences, including retired releases with open runs."""
    with zipfile.ZipFile(export) as archive:
        def rows(table):
            name = table + '/documents.jsonl'
            if name in archive.namelist():
                with archive.open(name) as stream:
                    for line in stream:
                        if line.strip():
                            yield json.loads(line)
        open_ids = {r['releaseId'] for r in rows('hostedRuns')
                    if r.get('status') == 'open' and r.get('releaseId')}
        return sorted({r['retentionId'] for r in rows('hostedReleases')
                       if r.get('retentionId') and
                       (r.get('status') == 'active' or r.get('_id') in open_ids)})


PIN_FILES = ('pin.json', 'artifact', 'environment.tar')


def check_pin(identity, files):
    pin = json.load(files['pin.json'])
    if not isinstance(pin, dict) or pin.get('id') != identity or not DIGEST.fullmatch(pin.get('artifact', '')):
        raise ValueError('invalid retention identity')
    for name, digest in [('artifact', pin['artifact'][7:]), ('environment.tar', pin.get('imageHash'))]:
        if hashlib.file_digest(files[name], 'sha256').hexdigest() != digest:
            raise ValueError('corrupt retention payload')


def archive_retention(tar, store, expected):
    root = store / 'retention'
    held = set()
    skipped = 0
    if root.is_symlink():
        raise ValueError('unexpected retention symlink')
    for pin in sorted(root.iterdir()) if root.exists() else ():
        # Keep immutable files open across concurrent retirement. Validate the
        # whole pin before adding any member to avoid partial archive entries.
        with ExitStack() as stack:
            try:
                if pin.is_symlink() or not re.fullmatch('[a-f0-9]{64}', pin.name):
                    raise ValueError('invalid retention entry')
                files = {}
                for name in PIN_FILES:
                    fd = os.open(pin / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                    files[name] = stack.enter_context(os.fdopen(fd, 'rb'))
                    if not stat.S_ISREG(os.fstat(fd).st_mode):
                        raise ValueError('invalid retention file')
                check_pin(pin.name, files)
            except (OSError, ValueError, TypeError):
                if pin.name in expected:
                    raise
                skipped += 1
                continue
            for name, source in files.items():
                source.seek(0)
                info = tar.gettarinfo(arcname=f'retention/{pin.name}/{name}', fileobj=source)
                tar.addfile(info, source if info.isfile() else None)
            held.add(pin.name)
    if set(expected) - held:
        raise ValueError('snapshot references missing retention pins')
    return {'retention_inventory': inventory_digest(held), 'retention_skipped': skipped}


def inventory_digest(ids):
    return hashlib.sha256(json.dumps(sorted(ids)).encode()).hexdigest()


def verify_retention(tar, expected, inventory):
    # Platform recovery separately checks runtime identity and loads the image.
    if json.load(tar.extractfile('retention-ids.json')) != expected:
        raise ValueError('retention references differ from snapshot')
    held = set()
    for member in tar:
        if not member.name.startswith('retention/') or not member.name.endswith('/pin.json'):
            continue
        base = member.name.removesuffix('/pin.json')
        identity = base.removeprefix('retention/')
        with ExitStack() as stack:
            files = {name: stack.enter_context(tar.extractfile(f'{base}/{name}')) for name in PIN_FILES}
            check_pin(identity, files)
        held.add(identity)
    if set(expected) - held:
        raise ValueError('missing archived retention pins')
    if inventory_digest(held) != inventory:
        raise ValueError('retention inventory differs from backup')


def read_regular(path):
    """Reads a regular file without following a symlink."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, 'rb') as source:
        if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
            raise ValueError('not a regular file')
        return source.read()


def collect_artifacts(store, digests, target):
    """Copies every referenced bundle, verified against its digest, and its build
    records into `target` in the store's layout (eve-deployments
    docs/agent-source.md, "Backup and restore"). A referenced bundle that is
    missing or damaged does not fail the backup (decided 2026-11-23): the
    archive keeps every other bundle and the snapshot, the manifest names the
    absent digests in `agent_artifact_missing`, and the hourly health check
    alerts on that receipt. `referenced.json` lists only the bundles the
    archive holds, so the restore's `--expect` check stays exact."""
    if not digests:
        return {'agent_artifacts': 'none', 'agent_artifact_digests': []}
    total = 0
    held, missing = [], []
    for digest in digests:
        name = digest[7:]
        relative = Path('objects', 'sha256', name[:2], name)
        try:
            data = read_regular(store / relative)
        except (OSError, ValueError):
            missing.append(digest)
            continue
        if 'sha256:' + hashlib.sha256(data).hexdigest() != digest:
            missing.append(digest)
            continue
        (target / relative).parent.mkdir(parents=True, exist_ok=True)
        (target / relative).write_bytes(data)
        total += len(data)
        held.append(digest)
    if missing:
        print('Referenced bundles missing or damaged, not in this archive: ' + ', '.join(missing),
              file=sys.stderr)
    wanted = set(held)
    builds = store / 'builds'
    for agent in sorted(os.listdir(builds)) if builds.is_dir() else []:
        if not AGENT.fullmatch(agent) or not (builds / agent).is_dir():
            continue
        for name in sorted(os.listdir(builds / agent)):
            if not COMMIT_RECORD.fullmatch(name):
                continue
            # A damaged record, most likely of an unreferenced build, is
            # skipped: the snapshot and the verified bundles still go off-host.
            try:
                text = read_regular(builds / agent / name)
                record = json.loads(text)
            except (OSError, ValueError):
                record = None
            if not isinstance(record, dict) or record.get('digest') not in wanted:
                if record is None:
                    print(f'Skipped unreadable build record builds/{agent}/{name}', file=sys.stderr)
                continue
            if not valid_record(record, agent, name):
                print(f'Skipped invalid build record builds/{agent}/{name}', file=sys.stderr)
                continue
            (target / 'builds' / agent).mkdir(parents=True, exist_ok=True)
            (target / 'builds' / agent / name).write_bytes(text)
            reported = builds / agent / (name[:-5] + '.reported')
            if reported.is_file() and not reported.is_symlink():
                (target / 'builds' / agent / reported.name).write_bytes(read_regular(reported))
    (target / 'referenced.json').write_text(json.dumps(held))
    return {'agent_artifacts': 'incomplete' if missing else 'bundled',
            'agent_artifact_digests': held, 'agent_artifact_missing': missing,
            'agent_artifact_bytes': total}


def main():
    p = argparse.ArgumentParser()
    p.add_argument('deployment')
    p.add_argument('zip', type=Path)
    p.add_argument('export_ts')
    p.add_argument('--deletion-anchor')
    p.add_argument('--started-ms', type=int)
    for name in ('state', 'secrets', 'config'):
        p.add_argument('--' + name, required=True, type=Path)
    p.add_argument('--capture-runtime', action='store_true')
    p.add_argument('--age-recipient-file', type=Path)
    # The deployment's agent source repository and artifact store
    # (hosts/black/agent-source.nix). Builds are not a recovery path: a commit
    # whose toolchain is gone cannot be rebuilt, so the bundles the snapshot
    # references ride along.
    p.add_argument('--agent-source', type=Path)
    p.add_argument('--agent-artifacts', type=Path)
    a = p.parse_args()
    os.umask(0o077)
    repository = json.loads(subprocess.check_output(['borg', 'info', '--json']))
    if repository['encryption']['mode'] != 'repokey-blake2':
        raise ValueError('repository must use repokey-blake2 encryption')
    metrics = inspect_export(a.zip)
    if a.deletion_anchor is not None or a.started_ms is not None:
        if (a.deployment != 'june-prod' or not a.started_ms or
                not re.fullmatch(r'[a-zA-Z0-9_-]+', a.deletion_anchor or '')):
            raise ValueError('invalid deletion anchor')
        metrics.update(deletion_anchor=a.deletion_anchor, started_ms=a.started_ms)
    # A stable filename permits dedup across exports; ZIP compression may still
    # defeat chunk reuse. Borg's actual statistics, not assumptions, size retention.
    with tempfile.TemporaryDirectory(dir=a.zip.parent) as directory:
        work = Path(directory)
        os.link(a.zip, work / 'export.zip')
        required = [a.secrets / f'convex-{a.deployment}.env',
                    a.secrets / f'convex-{a.deployment}-admin-key']
        for secret in required:
            if not secret.is_file() or not secret.stat().st_size:
                raise ValueError('missing recovery secret')
        # Effective systemd overrides and container image/config are recovery
        # inputs too; repository source alone can lag scoped live deployments.
        runtime = work / 'runtime'
        if a.capture_runtime:
            runtime.mkdir()
            unit = subprocess.check_output(['systemctl', 'cat', f'convex-{a.deployment}.service'])
            (runtime / 'backend.service').write_bytes(unit)
            ids = subprocess.check_output(['docker', 'ps', '-q', '--filter',
                f'label=com.docker.compose.project=convex-{a.deployment}', '--filter',
                'label=com.docker.compose.service=backend']).decode().split()
            if len(ids) != 1:
                raise ValueError('expected one running backend')
            container = subprocess.check_output(['docker', 'inspect', ids[0]])
            (runtime / 'container.json').write_bytes(container)
            info = json.loads(container)[0]
            metrics['backend_image'] = info['Image']
            (runtime / 'host-version.json').write_bytes(subprocess.check_output(['/run/current-system/sw/bin/nixos-version', '--json']))
            bindings = info['NetworkSettings']['Ports']['3210/tcp']
            port = next(binding['HostPort'] for binding in bindings if binding['HostIp'] == '127.0.0.1')
            auth = required[1].read_text().strip()
            request = urllib.request.Request(f'http://127.0.0.1:{int(port)}/api/query',
                data=json.dumps({'path': '_system/cli/queryEnvironmentVariables', 'args': {}, 'format': 'json'}).encode(),
                headers={'Authorization': 'Convex ' + auth, 'Content-Type': 'application/json'})
            with urllib.request.urlopen(request, timeout=30) as response:
                environment = json.load(response)
            if environment.get('status') != 'success':
                raise ValueError('failed to capture application environment')
            (runtime / 'application-environment.json').write_text(json.dumps(environment['value']))
            references = set(re.findall(r"/(?:nix/store|var/lib/client-data)/[^\s;\"']+", unit.decode()))
        else:
            references = set()
        if a.agent_source:
            metrics.update(bundle_repository(a.agent_source, work / 'agent-source.bundle'))
        if a.agent_artifacts:
            (work / 'agent-artifacts').mkdir()
            metrics.update(collect_artifacts(a.agent_artifacts, referenced_digests(a.zip),
                                             work / 'agent-artifacts'))
        with tarfile.open(work / 'recovery.tar', 'w') as tar:
            # Each deployment's env already contains its scoped Garage key.
            # Shared host/admin secrets are outside product recovery authority.
            for secret in required:
                tar.add(secret, arcname='secrets/' + secret.name)
            tar.add(a.config, arcname='agent-infra')
            if metrics.get('agent_source') == 'bundled':
                tar.add(work / 'agent-source.bundle', arcname='agent-source/repo.bundle')
            if metrics.get('agent_artifacts') in ('bundled', 'incomplete'):
                tar.add(work / 'agent-artifacts', arcname='agent-artifacts')
            if a.agent_artifacts:
                expected = retention_references(a.zip)
                metrics.update(archive_retention(tar, a.agent_artifacts, expected))
                (work / 'retention-ids.json').write_text(json.dumps(expected))
                tar.add(work / 'retention-ids.json', arcname='retention-ids.json')
            if a.capture_runtime:
                tar.add(runtime, arcname='runtime')
                # Only files named by the service, never state directories,
                # database mounts or the live object store.
                for name in sorted(references):
                    path = Path(name)
                    if path.is_file() and path.suffix in {'.env', '.json', '.yaml', '.yml', '.toml'}:
                        tar.add(path, arcname='runtime/files' + name)
        if a.agent_artifacts:
            with tarfile.open(work / 'recovery.tar') as archive:
                verify_retention(archive, expected, metrics['retention_inventory'])
        with a.zip.open('rb') as source:
            digest = hashlib.file_digest(source, 'sha256').hexdigest()
        metrics.update(deployment=a.deployment, export_ts=a.export_ts,
                       infrastructure_source_revision=os.environ.get('PRODUCT_BACKUP_SOURCE_REVISION', 'unknown'),
                       sha256=digest,
                       scope='Convex product export including storage, secrets and deployment source')
        (work / 'manifest.json').write_text(json.dumps(metrics))
        archive_payload(work, ['export.zip', 'recovery.tar', 'manifest.json'], a.deployment,
                        metrics, a.state, a.age_recipient_file)


def archive_payload(work, files, series, metrics, state, age_recipient_file):
    """Archives `files` from `work` as SERIES-<ns> (retention.py's naming), age
    sealed when a recipient is given, and only then writes the receipt
    `state/SERIES.json` that health.py reads."""
    if age_recipient_file:
        # Only public recipient material is present on the writer. Fresh
        # randomized age ciphertext intentionally sacrifices deduplication.
        payload = work / 'payload.tar.age'
        with payload.open('wb') as output:
            process = subprocess.Popen(['age', '--encrypt', '--recipients-file',
                str(age_recipient_file)], stdin=subprocess.PIPE, stdout=output)
            try:
                with tarfile.open(fileobj=process.stdin, mode='w|') as tar:
                    for name in files:
                        tar.add(work / name, arcname=name)
            finally:
                process.stdin.close()
            if process.wait() != 0:
                raise RuntimeError('public-key payload encryption failed')
        files = ['payload.tar.age']
    archive = f'{series}-{time.time_ns()}'
    result = subprocess.run(['borg', 'create', '--remote-path=borg-1.4', '--stats', '--json',
                             '--compression', 'none' if age_recipient_file else 'lz4', '::' + archive,
                             *files],
                            cwd=work, check=True, capture_output=True)
    # Exit 1 (warning) also fails closed: no success timestamp.
    receipt = dict(metrics, archive=archive, completed_at=time.time(),
                   public_key_payload=bool(age_recipient_file),
                   borg=json.loads(result.stdout))
    if 'deletion_anchor' in metrics:
        # Publish only after Borg succeeds, under the same writer lock.
        index = state / 'deletion-anchors.json'
        entries = json.loads(index.read_text()) if index.exists() else []
        entries.append({k: metrics[k] for k in
                        ('deployment', 'export_ts', 'sha256', 'deletion_anchor', 'started_ms')})
        cutoff = time.time_ns() // 1_000_000 - 30 * 86400000
        staged = index.with_suffix('.tmp')
        staged.write_text(json.dumps([e for e in entries if e['started_ms'] > cutoff]))
        staged.replace(index)
    target = state / (series + '.json')
    temporary = target.with_suffix('.tmp')
    temporary.write_text(json.dumps(receipt))
    temporary.replace(target)


INSERT = re.compile(rb'INSERT INTO "?([^" (]+)"? ')


def inspect_dump(path):
    """A gzip sqld `/dump` (hosts/black/executor-db.nix): whole, ending in
    COMMIT. Counts INSERT lines per table, the restore drill's reference
    (runbooks/black-executor-db.md), so a receipt names them without the
    archive being decrypted."""
    inserts, last, size = {}, b'', 0
    with gzip.open(path, 'rb') as dump:
        for line in dump:
            size += len(line)
            if line.strip():
                last = line.strip()
            match = INSERT.match(line)
            if match:
                table = match[1].decode()
                inserts[table] = inserts.get(table, 0) + 1
    if last != b'COMMIT;':
        raise ValueError('dump does not end in COMMIT')
    return {'dump_bytes': Path(path).stat().st_size, 'sql_bytes': size, 'inserts': inserts}


def executor_db(argv):
    """One executor database dump off-host, as series executor-db-NAME: the
    dump, the instance's JWT key (so the Convex token in its Convex backup
    keeps working after a host restore) and the manifest."""
    p = argparse.ArgumentParser(prog='backup.py executor-db')
    p.add_argument('instance')
    p.add_argument('dump', type=Path)
    for name in ('state', 'secrets'):
        p.add_argument('--' + name, required=True, type=Path)
    p.add_argument('--age-recipient-file', type=Path)
    a = p.parse_args(argv)
    os.umask(0o077)
    repository = json.loads(subprocess.check_output(['borg', 'info', '--json']))
    if repository['encryption']['mode'] != 'repokey-blake2':
        raise ValueError('repository must use repokey-blake2 encryption')
    series = 'executor-db-' + a.instance
    metrics = inspect_dump(a.dump)
    key = a.secrets / f'{series}-jwt.key'
    if not key.is_file() or not key.stat().st_size:
        raise ValueError('missing recovery secret')
    with tempfile.TemporaryDirectory(dir=a.dump.parent) as directory:
        work = Path(directory)
        os.link(a.dump, work / 'dump.sql.gz')
        with tarfile.open(work / 'recovery.tar', 'w') as tar:
            tar.add(key, arcname='secrets/' + key.name)
        with a.dump.open('rb') as source:
            digest = hashlib.file_digest(source, 'sha256').hexdigest()
        metrics.update(instance=a.instance,
                       infrastructure_source_revision=os.environ.get('PRODUCT_BACKUP_SOURCE_REVISION', 'unknown'),
                       sha256=digest, scope='Executor database SQL dump and its JWT signing key')
        (work / 'manifest.json').write_text(json.dumps(metrics))
        archive_payload(work, ['dump.sql.gz', 'recovery.tar', 'manifest.json'], series,
                        metrics, a.state, a.age_recipient_file)

NAMESPACE_DUMP = re.compile(r'[A-Za-z0-9_-][A-Za-z0-9._-]*\.sql\.gz')


def data_db(argv):
    """One run of a data database server off-host, as series data-db-NAME:
    every namespace's dump (`dumps/<ns>.sql.gz`, hosts/black/data-db.nix),
    the instance's JWT and admin keys (so the signing and admin keys in its
    Convex deployment's backed-up environment keep working after a host
    restore) and the manifest. The receipt names each namespace with the
    size and SHA256 of its dump, never table names or content. A server
    without namespaces still archives the keys and writes a receipt."""
    p = argparse.ArgumentParser(prog='backup.py data-db')
    p.add_argument('instance')
    p.add_argument('dumps', type=Path)
    for name in ('state', 'secrets'):
        p.add_argument('--' + name, required=True, type=Path)
    p.add_argument('--age-recipient-file', type=Path)
    a = p.parse_args(argv)
    os.umask(0o077)
    repository = json.loads(subprocess.check_output(['borg', 'info', '--json']))
    if repository['encryption']['mode'] != 'repokey-blake2':
        raise ValueError('repository must use repokey-blake2 encryption')
    series = 'data-db-' + a.instance
    keys = [a.secrets / f'{series}-{kind}.key' for kind in ('jwt', 'admin')]
    if not all(key.is_file() and key.stat().st_size for key in keys):
        raise ValueError('missing recovery secret')
    namespaces = {}
    for dump in sorted(a.dumps.iterdir()):
        if not NAMESPACE_DUMP.fullmatch(dump.name):
            raise ValueError('unexpected file in the dump directory')
        metrics = inspect_dump(dump)
        with dump.open('rb') as source:
            digest = hashlib.file_digest(source, 'sha256').hexdigest()
        namespaces[dump.name.removesuffix('.sql.gz')] = {
            'dump_bytes': metrics['dump_bytes'], 'sql_bytes': metrics['sql_bytes'], 'sha256': digest}
    with tempfile.TemporaryDirectory(dir=a.dumps.parent) as directory:
        work = Path(directory)
        (work / 'dumps').mkdir()
        for name in namespaces:
            os.link(a.dumps / (name + '.sql.gz'), work / 'dumps' / (name + '.sql.gz'))
        with tarfile.open(work / 'recovery.tar', 'w') as tar:
            for key in keys:
                tar.add(key, arcname='secrets/' + key.name)
        metrics = {'instance': a.instance, 'namespaces': namespaces,
                   'dump_bytes': sum(n['dump_bytes'] for n in namespaces.values()),
                   'infrastructure_source_revision': os.environ.get('PRODUCT_BACKUP_SOURCE_REVISION', 'unknown'),
                   'scope': 'Data database SQL dumps, one per namespace, and the JWT and admin keys'}
        (work / 'manifest.json').write_text(json.dumps(metrics))
        archive_payload(work, ['dumps', 'recovery.tar', 'manifest.json'], series,
                        metrics, a.state, a.age_recipient_file)


if __name__ == '__main__':
    if sys.argv[1:2] == ['executor-db']:
        executor_db(sys.argv[2:])
    elif sys.argv[1:2] == ['data-db']:
        data_db(sys.argv[2:])
    else:
        main()
