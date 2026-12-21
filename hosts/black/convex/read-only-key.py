"""Mint a read-only admin key for one self-hosted Convex deployment.

The image's generate_admin_key.sh only issues full admin keys. The backend
also accepts read-only ones (keybroker `issue_read_only_admin_key`), which
it grants only the operations in `read_only_operations()`
(crates/keybroker/src/operations.rs): reading data, logs, metrics,
environment variables and backups, and running queries, but no deploys,
writes, mutations, actions, imports, environment changes or new exports.
The function-log pollers (history-shipping.nix) use such a key, so a
compromised poller cannot change a deployment.

This reproduces `KeyBroker::issue_key(Some(member), true)` at the image's
pinned convex-backend revision (convex/compose.yaml): the AdminKey proto
(crates/pb/protos/convex_keys.proto) encrypted with AES-128-GCM-SIV under a
key derived from the instance secret by KBKDF in counter mode with
HMAC-SHA256 and the label "admin key" (crates/keybroker/src/encryptor.rs),
version byte 1 as associated data, formatted "<instance>|<hex>".

Usage: convex-read-only-key <instance name> <env file with INSTANCE_SECRET>
       convex-read-only-key --check <instance name> <env file> <key file>
       convex-read-only-key --install <instance name> <env file> <key file> <destination>

--check decrypts a key and says whether it is read-only, so a key on disk
can be checked without sending it anywhere. --install reads the key file
once, checks those bytes and writes the same bytes to the destination,
mode 0400, owned by the owner of the destination's directory: the copy a
service reads is the copy that was checked. None prints a key or the
instance secret.
"""

import hashlib
import hmac
import os
import sys
import time

from cryptography.hazmat.primitives.ciphers.aead import AESGCMSIV

ADMIN_KEY_VERSION = 1
LABEL = b"admin key"
NONCE_LEN = 12


def derive_key(secret: bytes) -> bytes:
    """aws-lc's KBKDF_ctr_hmac: HMAC(secret, counter_be32 || info), counter
    from 1, truncated to the 16 bytes AES-128-GCM-SIV takes."""
    return hmac.new(secret, (1).to_bytes(4, "big") + LABEL, hashlib.sha256).digest()[:16]


def varint(n: int) -> bytes:
    out = bytearray()
    while True:
        byte = n & 0x7F
        n >>= 7
        if n:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def encode(issued_s: int, member_id: int, read_only: bool) -> bytes:
    """AdminKey{issued_s = 2, member_id = 3 (oneof, so encoded even as 0),
    is_read_only = 5}; instance_name (1) stays unset, as issue_key leaves it."""
    proto = b"\x10" + varint(issued_s) + b"\x18" + varint(member_id)
    if read_only:
        proto += b"\x28\x01"
    return proto


def decode(proto: bytes) -> dict:
    fields: dict = {}
    i = 0
    while i < len(proto):
        tag, i = read_varint(proto, i)
        number, wire = tag >> 3, tag & 7
        if wire == 0:
            fields[number], i = read_varint(proto, i)
        elif wire == 2:
            length, i = read_varint(proto, i)
            fields[number] = proto[i:i + length]
            i += length
        else:
            raise ValueError(f"unexpected wire type {wire}")
    return fields


def read_varint(data: bytes, i: int) -> tuple[int, int]:
    shift = value = 0
    while True:
        byte = data[i]
        i += 1
        value |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return value, i
        shift += 7


def mint(instance: str, secret: bytes, member_id: int = 0, now: float | None = None) -> str:
    nonce = os.urandom(NONCE_LEN)
    issued = int(time.time() if now is None else now)
    sealed = AESGCMSIV(derive_key(secret)).encrypt(nonce, encode(issued, member_id, True), bytes([ADMIN_KEY_VERSION]))
    return f"{instance}|{bytes([ADMIN_KEY_VERSION]).hex()}{nonce.hex()}{sealed.hex()}"


def inspect(instance: str, secret: bytes, key: str) -> dict:
    """The fields of a key this instance secret issued; raises otherwise."""
    name, _, encrypted = key.strip().partition("|")
    if name.split(":", 1)[-1] != instance:
        raise ValueError("key is for another instance")
    raw = bytes.fromhex(encrypted)
    if raw[0] != ADMIN_KEY_VERSION:
        raise ValueError("unexpected key version")
    nonce, sealed = raw[1:1 + NONCE_LEN], raw[1 + NONCE_LEN:]
    fields = decode(AESGCMSIV(derive_key(secret)).decrypt(nonce, sealed, bytes([ADMIN_KEY_VERSION])))
    return {"issued_s": fields.get(2), "member_id": fields.get(3), "system": 4 in fields, "read_only": bool(fields.get(5, 0))}


def instance_secret(env_file: str) -> bytes:
    with open(env_file, encoding="utf-8") as f:
        for line in f:
            name, _, value = line.strip().partition("=")
            if name == "INSTANCE_SECRET":
                secret = bytes.fromhex(value.strip().strip("'\""))
                if len(secret) != 32:
                    raise ValueError("INSTANCE_SECRET is not 32 bytes of hex")
                return secret
    raise ValueError(f"no INSTANCE_SECRET in {env_file}")


def check(instance: str, env_file: str, key_file: str, key: str) -> bool:
    try:
        fields = inspect(instance, instance_secret(env_file), key)
    except Exception as error:
        # The reason's type only: a message could quote the key.
        print(f"{key_file}: not a key this instance secret issued ({type(error).__name__})", file=sys.stderr)
        return False
    if not fields["read_only"] or fields["system"]:
        print(f"{key_file}: not a read-only admin key", file=sys.stderr)
        return False
    print(f"{key_file}: read-only admin key for {instance}, issued {fields['issued_s']}")
    return True


def install(key: str, destination: str) -> None:
    owner = os.stat(os.path.dirname(destination))
    tmp = destination + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o400)
    try:
        os.write(fd, key.strip().encode())
        os.fchown(fd, owner.st_uid, owner.st_gid)
    finally:
        os.close(fd)
    os.replace(tmp, destination)


def read_key(key_file: str) -> str | None:
    try:
        with open(key_file, encoding="utf-8") as f:
            return f.read()
    except OSError as error:
        print(f"{key_file}: cannot read ({type(error).__name__})", file=sys.stderr)
        return None


def main(argv: list[str]) -> int:
    if argv[:1] == ["--check"] and len(argv) == 4:
        instance, env_file, key_file = argv[1:]
        key = read_key(key_file)
        return 0 if key is not None and check(instance, env_file, key_file, key) else 1
    if argv[:1] == ["--install"] and len(argv) == 5:
        instance, env_file, key_file, destination = argv[1:]
        key = read_key(key_file)
        if key is None or not check(instance, env_file, key_file, key):
            return 1
        install(key, destination)
        return 0
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    instance, env_file = argv
    print(mint(instance, instance_secret(env_file)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
