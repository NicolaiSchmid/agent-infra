#!/usr/bin/env python3
"""Copy the exact shared patches from a reviewed Lawn commit (private repo).

Usage: python3 sync-patches.py /path/to/lawn FULL_COMMIT_SHA
Authenticate the Lawn checkout normally; no credentials enter a Nix derivation.
"""
import hashlib
import json
from pathlib import Path
import subprocess
import sys

repo = Path(sys.argv[1]).resolve()
rev = subprocess.check_output(['git', '-C', str(repo), 'rev-parse', '--verify', sys.argv[2]+'^{commit}'], text=True).strip()
out = Path(__file__).parent / 'patches'
files = ['progressive.patch', 'videotoolbox.patch', 'UPSTREAM-LICENSE']
for name in files:
    data = subprocess.check_output(['git', '-C', str(repo), 'show', f'{rev}:deployment/hovod/{name}'])
    (out / name).write_bytes(data)
(out / 'source.json').write_text(json.dumps({
    'repository':'NicolaiSchmid/lawn', 'revision':rev,
    'files':{name:hashlib.sha256((out/name).read_bytes()).hexdigest() for name in files}
}, indent=2)+'\n')
print(f'Pinned shared patches from Lawn {rev}')
