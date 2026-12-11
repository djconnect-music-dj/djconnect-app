import hashlib
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import private_apple_40591_manifest as manifest


class PrivateManifestTests(unittest.TestCase):
    def setUp(self):
        self.payload = b'{"fixture":true}'
        self.digest = hashlib.sha256(self.payload).hexdigest()
        self.name = sorted(manifest.NAMES)[0]
        self.asset = dict(id=1, name=self.name, state="uploaded",
                          digest=f"sha256:{self.digest}", size=len(self.payload))
        self.repo = dict(id=manifest.REPO_ID, private=True)
        self.release = dict(id=manifest.RELEASE_ID, tag_name=manifest.RELEASE_TAG,
                            assets=[self.asset])

    def resolve(self, payload=None):
        def read(endpoint):
            return self.release if "/releases/" in endpoint else self.repo
        return manifest.resolve(self.name, self.digest, read,
                                lambda _: self.payload if payload is None else payload)

    def test_exact_private_asset(self):
        self.assertEqual(self.payload, self.resolve())

    def test_public_repo_is_rejected(self):
        self.repo["private"] = False
        with self.assertRaises(ValueError):
            self.resolve()

    def test_duplicate_asset_is_rejected(self):
        self.release["assets"].append(self.asset)
        with self.assertRaises(ValueError):
            self.resolve()

    def test_changed_bytes_are_rejected(self):
        with self.assertRaises(ValueError):
            self.resolve(b'{"fixture":false}')

    def test_wrong_release_is_rejected(self):
        self.release["tag_name"] = "other"
        with self.assertRaises(ValueError):
            self.resolve()
