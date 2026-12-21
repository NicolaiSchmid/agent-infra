"""read-only-key.py against a key the pinned Convex image issued.

The fixture is a throwaway instance secret and the full admin key the
image's own `generate_key` printed for it (convex/compose.yaml's image,
2026-12-21); it unlocks nothing. Decoding that key proves the derivation
and cipher match the backend's; read-only-key.e2e.sh proves the backend
accepts a minted key and refuses its writes.
"""

import importlib.util
import os
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("read_only_key", os.path.join(os.path.dirname(__file__), "read-only-key.py"))
key = importlib.util.module_from_spec(spec)
spec.loader.exec_module(key)

SECRET = bytes.fromhex("e74af4bc02957a66e4a0f3dc7c7f639748b4b1aa91689ca11ffea8cb843870d6")
IMAGE_KEY = "ro-test|01f044dc1b4378ce86f9e8282c2ed804f949832ad1f4ed1ca7d2acdee43f413e30aaab356b"


class ReadOnlyKey(unittest.TestCase):
    def test_decodes_the_image_issued_full_key(self):
        self.assertEqual(key.inspect("ro-test", SECRET, IMAGE_KEY),
                         {"issued_s": 1797809809, "member_id": 0, "system": False, "read_only": False})

    def test_minted_key_is_read_only(self):
        minted = key.mint("ro-test", SECRET, now=1797809809)
        self.assertTrue(minted.startswith("ro-test|01"))
        self.assertEqual(key.inspect("ro-test", SECRET, minted),
                         {"issued_s": 1797809809, "member_id": 0, "system": False, "read_only": True})

    def test_nonce_is_fresh(self):
        self.assertNotEqual(key.mint("ro-test", SECRET, now=1), key.mint("ro-test", SECRET, now=1))

    def test_refuses_another_instance_or_secret(self):
        minted = key.mint("ro-test", SECRET)
        with self.assertRaises(ValueError):
            key.inspect("june-prod", SECRET, minted)
        with self.assertRaises(Exception):
            key.inspect("ro-test", bytes(32), minted)

    def test_check_refuses_a_full_key_and_accepts_a_minted_one(self):
        with tempfile.TemporaryDirectory() as d:
            env = os.path.join(d, "convex.env")
            with open(env, "w", encoding="utf-8") as f:
                f.write(f"INSTANCE_SECRET={SECRET.hex()}\nAWS_ACCESS_KEY_ID=x\n")
            full, ro = os.path.join(d, "full"), os.path.join(d, "ro")
            with open(full, "w", encoding="utf-8") as f:
                f.write(IMAGE_KEY + "\n")
            with open(ro, "w", encoding="utf-8") as f:
                f.write(key.mint("ro-test", SECRET) + "\n")
            self.assertEqual(key.main(["--check", "ro-test", env, full]), 1)
            self.assertEqual(key.main(["--check", "ro-test", env, ro]), 0)

    def test_install_copies_only_a_checked_read_only_key(self):
        with tempfile.TemporaryDirectory() as d:
            env = os.path.join(d, "convex.env")
            with open(env, "w", encoding="utf-8") as f:
                f.write(f"INSTANCE_SECRET={SECRET.hex()}\n")
            src, run = os.path.join(d, "src"), os.path.join(d, "run")
            os.mkdir(run)
            dest = os.path.join(run, "admin-key")
            minted = key.mint("ro-test", SECRET)
            with open(src, "w", encoding="utf-8") as f:
                f.write(minted + "\n")
            self.assertEqual(key.main(["--install", "ro-test", env, src, dest]), 0)
            with open(dest, encoding="utf-8") as f:
                self.assertEqual(f.read(), minted)
            self.assertEqual(os.stat(dest).st_mode & 0o777, 0o400)
            # A full key, garbage or an empty file: refused, the copy is
            # left as it was and nothing else is written.
            for content in (IMAGE_KEY, "garbage", ""):
                with open(src, "w", encoding="utf-8") as f:
                    f.write(content)
                self.assertEqual(key.main(["--install", "ro-test", env, src, dest]), 1)
                with open(dest, encoding="utf-8") as f:
                    self.assertEqual(f.read(), minted)
                self.assertEqual(sorted(os.listdir(run)), ["admin-key"])
            self.assertEqual(key.main(["--install", "ro-test", env, os.path.join(d, "missing"), dest]), 1)

    def test_varint_round_trip(self):
        for n in (0, 1, 127, 128, 300, 2 ** 40):
            self.assertEqual(key.read_varint(key.varint(n), 0), (n, len(key.varint(n))))


if __name__ == "__main__":
    unittest.main()
