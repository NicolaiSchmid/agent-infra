"""External June operator. Run from a pinned June checkout with absolute file paths."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

DAY = 86400000
WINDOW = 30 * DAY
CLI = ['pnpm', 'exec', 'tsx', 'scripts/deletion-recovery/operator.ts']


def now():
    return time.time_ns() // 1_000_000


def require(condition):
    if not condition:
        raise ValueError('invalid recovery evidence')


def digest(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def binding(record):
    require(record['deployment'] == 'june-prod')
    require(re.fullmatch('[0-9]+', record['export_ts']))
    require(re.fullmatch('[0-9a-f]{64}', record['sha256']))
    require(re.fullmatch('[a-zA-Z0-9_-]+', record['deletion_anchor']))
    require(type(record['started_ms']) is int and 0 < record['started_ms'] <= now())
    return {k: record[k] for k in ('deployment', 'export_ts', 'sha256', 'deletion_anchor', 'started_ms')}


def validate(info, earliest):
    require(re.fullmatch('[0-9a-f]{64}', info['sha256']))
    require(type(info['count']) is int and info['count'] >= 0)
    require(type(info['throughMs']) is int and earliest <= info['throughMs'] <= now())


def operator(*args):
    return subprocess.run([*CLI, *map(str, args)], check=True, capture_output=True,
                          timeout=900).stdout


def location(state, entry):
    return state / f"{entry['started_ms']}-{entry['sha256']}"


def collect(args, entry, freeze=None):
    folder = location(args.state, entry)
    require(now() - entry['started_ms'] < WINDOW)
    folder.mkdir(mode=0o700, exist_ok=True)
    current = folder / 'receipt.json'
    if freeze is not None:
        require(current.is_file())
    with tempfile.TemporaryDirectory(dir=folder) as temp:
        ledger = Path(temp) / 'ledger.age'
        start = now()
        result = json.loads(operator('collect', args.port, args.key, entry['deletion_anchor'],
                                     args.recipient, ledger))
        validate(result, start)
        require(ledger.stat().st_size and digest(ledger) == result['sha256'])
        if current.exists():
            old = json.loads(current.read_text())
            require(old['backup'] == entry and result['count'] >= old['count']
                    and result['throughMs'] >= old['throughMs'])
        receipt = dict(backup=entry, freezeMs=freeze,
                       **{k: result[k] for k in ('throughMs', 'count', 'sha256')})
        staged = Path(temp) / 'receipt.json'
        staged.write_text(json.dumps(receipt))
        ledger.replace(folder / (result['sha256'] + '.age'))
        staged.replace(current)
    for path in folder.glob('*.age'):
        if path.stem != result['sha256']:
            path.unlink()
    if freeze is not None:
        args.bundle.mkdir(mode=0o700)
        shutil.copyfile(folder / (result['sha256'] + '.age'), args.bundle / 'ledger.age')
        shutil.copyfile(current, args.bundle / 'receipt.json')
        print(digest(current))


def update(args):
    with (args.state / 'lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        # Expire by backup start even during source outages. Never infer
        # expiration from a missing entry or from the last successful poll.
        for folder in args.state.iterdir():
            if re.fullmatch('[0-9]+-[0-9a-f]{64}', folder.name):
                if int(folder.name.split('-')[0]) <= now() - WINDOW:
                    shutil.rmtree(folder)
        if args.action == 'freeze':
            entry = binding(json.loads(args.manifest.read_text()))
            collect(args, entry, now())
            return
        raw = subprocess.check_output(['ssh', '-oBatchMode=yes', '-oStrictHostKeyChecking=yes',
                                       'june-anchor-index'], timeout=60, stderr=subprocess.DEVNULL)
        entries = json.loads(raw)
        require(isinstance(entries, list))
        failed = 0
        newest = 0
        for record in entries:
            try:
                entry = binding(record)
                start = entry['started_ms']
                if start <= now() - WINDOW:
                    continue
                collect(args, entry)
                newest = max(newest, start)
            except Exception:
                failed += 1
        print(f'collection failures={failed}', flush=True)
        require(not failed and newest >= now() - 36 * 3600000)


def promote(args):
    receipt = args.bundle / 'receipt.json'
    raw = receipt.read_bytes()
    require(hashlib.sha256(raw).hexdigest() == args.receipt_sha256)
    info = json.loads(raw)
    entry = binding(json.loads((args.restore / 'manifest.json').read_text()))
    require(entry == info['backup'] and now() - entry['started_ms'] < WINDOW)
    require(digest(args.restore / 'export.zip') == entry['sha256'])
    freeze = info['freezeMs']
    require(type(freeze) is int and entry['started_ms'] <= freeze)
    validate(info, freeze)
    ledger = args.bundle / 'ledger.age'
    require(digest(ledger) == info['sha256'])
    require(args.command and Path(args.command[0]).is_absolute())
    operator('replay', args.port, args.key, ledger, args.identity,
             info['sha256'], entry['deletion_anchor'], freeze)
    require(now() - entry['started_ms'] < WINDOW)
    subprocess.run([*args.command, str(args.port)], check=True)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='action', required=True)
    for action in ('refresh', 'freeze', 'promote'):
        p = commands.add_parser(action)
        p.add_argument('port', type=int)
        p.add_argument('key', type=Path)
        if action != 'promote':
            p.add_argument('recipient', type=Path)
            p.add_argument('state', type=Path)
        if action != 'refresh':
            p.add_argument('bundle', type=Path)
            if action == 'freeze':
                p.add_argument('manifest', type=Path)
            else:
                p.add_argument('identity', type=Path)
                p.add_argument('restore', type=Path)
                p.add_argument('receipt_sha256')
                p.add_argument('command', nargs='+')
    args = parser.parse_args()
    require(0 < args.port <= 65535)
    if args.action != 'promote':
        update(args)
    else:
        promote(args)


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        sys.exit(f'Recovery stopped ({type(error).__name__})')
