#!/usr/bin/env python3
"""Bound launchd-captured logs without restarting an active encoder.

Copy/truncate preserves launchd's open append descriptor. Like logrotate's
copytruncate, a few concurrent log writes can be lost during the copy.
"""
import gzip
from pathlib import Path

for log in Path('/var/log/hovod').glob('*.log'):
    if log.is_symlink() or not log.is_file():
        continue
    size = log.stat().st_size
    if size < 10 * 1024 * 1024:
        continue
    for number in range(6, 0, -1):
        older = log.with_name(log.name + f'.{number}.gz')
        if older.exists():
            older.replace(log.with_name(log.name + f'.{number+1}.gz'))
    with log.open('rb') as source, gzip.open(log.with_name(log.name+'.1.gz'), 'wb') as target:
        remaining = size
        while remaining:
            data = source.read(min(remaining, 1024*1024))
            if not data:
                break
            target.write(data)
            remaining -= len(data)
    with log.open('r+b') as target:
        target.truncate(0)
