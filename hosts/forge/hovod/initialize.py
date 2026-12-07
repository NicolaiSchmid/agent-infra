#!/usr/bin/env python3
"""Initialize only Hovod's declared paths, using descriptors that reject links.

Every service-owned directory is a leaf below a root-owned parent. Root never
walks or changes metadata below those leaves, including on later activations.
"""
import json
import os
from pathlib import Path
import pwd
import stat
import sys
import tempfile


def open_directory(parent, name):
    return os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)


def directory(parent, name, uid, gid, mode, allowed_owners):
    try:
        os.mkdir(name, 0o700, dir_fd=parent)
    except FileExistsError:
        pass
    fd = open_directory(parent, name)
    try:
        if os.fstat(fd).st_uid not in allowed_owners:
            raise PermissionError(f'Refusing unexpected owner of {name}')
        # Operate on the opened inode, never a service-replaceable pathname.
        if os.geteuid() == 0:
            os.fchown(fd, uid, gid)
        os.fchmod(fd, mode)
        return fd
    except BaseException:
        os.close(fd)
        raise


def initialize(state, envfile, service_user):
    state = Path(state)
    envfile = Path(envfile)
    if not state.is_absolute() or '..' in state.parts:
        raise ValueError('Hovod state must be an absolute path without ..')
    if envfile.parent != state / 'private' or envfile.name in ('', '.', '..'):
        raise ValueError('Hovod env must be a direct child of its private directory')
    owner = os.geteuid()
    service = pwd.getpwnam(service_user)
    if owner != 0 and service.pw_uid != owner:
        raise PermissionError('Unprivileged initialization must use the current user')
    owner_gid = os.getegid()
    parent = os.open('/', os.O_RDONLY | os.O_DIRECTORY)
    try:
        for part in state.parts[1:-1]:
            child = open_directory(parent, part)
            os.close(parent)
            parent = child
        root = directory(parent, state.name, owner, owner_gid, 0o711, {owner})
    finally:
        os.close(parent)
    try:
        private = directory(root, 'private', owner, owner_gid, 0o700, {owner})
        try:
            try:
                fd = os.open(envfile.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=private)
            except FileNotFoundError:
                pass
            else:
                try:
                    info = os.fstat(fd)
                    if not stat.S_ISREG(info.st_mode) or info.st_uid != owner or info.st_nlink != 1:
                        raise PermissionError('Refusing unsafe Hovod runtime env')
                    os.fchmod(fd, 0o600)
                finally:
                    os.close(fd)
        finally:
            os.close(private)
        os.close(directory(root, 'tailscale', owner, owner_gid, 0o700, {owner}))
        for name in ('mysql', 'redis', 'uploads', 'work', 'home'):
            os.close(directory(root, name, service.pw_uid, service.pw_gid, 0o700, {owner, service.pw_uid}))
        # Take ownership before opening children. This also safely migrates the
        # old service-owned garage parent; fchown immediately revokes its write.
        garage = directory(root, 'garage', owner, owner_gid, 0o711, {owner, service.pw_uid})
        try:
            for name in ('meta', 'data'):
                os.close(directory(garage, name, service.pw_uid, service.pw_gid, 0o700, {owner, service.pw_uid}))
            try:
                existing = os.stat('config.toml', dir_fd=garage, follow_symlinks=False)
            except FileNotFoundError:
                pass
            else:
                if not stat.S_ISREG(existing.st_mode):
                    raise PermissionError('Refusing symlinked or nonregular Garage config')
            def port(name, default):
                value = int(os.environ.get(name, default))
                if not 1 <= value <= 65535:
                    raise ValueError('Invalid Hovod port')
                return value
            config = f'''metadata_dir = {json.dumps(str(state / 'garage/meta'))}
data_dir = {json.dumps(str(state / 'garage/data'))}
db_engine = "lmdb"
replication_factor = 1
rpc_bind_addr = "127.0.0.1:{port('HOVOD_RPC_PORT', 3901)}"
rpc_public_addr = "127.0.0.1:{port('HOVOD_RPC_PORT', 3901)}"
[s3_api]
s3_region = "garage"
api_bind_addr = "127.0.0.1:{port('HOVOD_S3_PORT', 3900)}"
[s3_web]
bind_addr = "127.0.0.1:{port('HOVOD_WEB_PORT', 3902)}"
root_domain = ".web.hovod.invalid"
index = "index.html"
[admin]
api_bind_addr = "127.0.0.1:{port('HOVOD_ADMIN_PORT', 3903)}"
'''
            # The root-owned parent protects this replacement; the config has
            # no secrets and is readable, but not writable, by the service.
            fd, temp = tempfile.mkstemp(prefix='.config.', dir=state / 'garage')
            try:
                with os.fdopen(fd, 'w') as stream:
                    stream.write(config)
                    stream.flush()
                    os.fchmod(stream.fileno(), 0o644)
                os.replace(temp, state / 'garage/config.toml')
            finally:
                Path(temp).unlink(missing_ok=True)
        finally:
            os.close(garage)
    finally:
        os.close(root)


if __name__ == '__main__':
    try:
        initialize(*sys.argv[1:])
    except (OSError, ValueError) as error:
        raise SystemExit(f'Hovod initialization refused: {error}') from None
