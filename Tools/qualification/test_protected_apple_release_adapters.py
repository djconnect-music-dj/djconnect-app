"""Offline adapter checks: only synthetic collector signatures and ZIP data."""
from dataclasses import replace
import hashlib
import os
import plistlib
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile, ZipInfo

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import protected_apple_release_adapters as adapters
from project_push_controller_review import (
    CI_PATH, PACKAGE_PATH, ControllerPin, ControllerUnavailable, HostedRunWitness, REPOSITORY_ID,
)


class ProtectedAppleReleaseAdapters(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = tempfile.TemporaryDirectory()
        cls.root = Path(cls.directory.name)
        cls.key = cls.root / "synthetic.pem"
        cls.public = cls.root / "synthetic-public.pem"
        subprocess.run(["/usr/bin/openssl", "genrsa", "-out", str(cls.key), "2048"], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        subprocess.run(["/usr/bin/openssl", "rsa", "-in", str(cls.key), "-pubout", "-out", str(cls.public)],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    @classmethod
    def tearDownClass(cls):
        cls.directory.cleanup()

    def setUp(self):
        uid = os.geteuid()
        if uid <= 0:
            self.skipTest("Controller policy requires an unprivileged signer process")
        public = self.public.read_bytes()
        source = "a" * 40
        self.expected = dict(
            pin=ControllerPin("b" * 40, "c" * 40, "d" * 40, "e" * 40, "f" * 40, 77),
            source=source, now_ms=3000,
            policy=adapters.CollectorPolicy("isolated-v1", public, hashlib.sha256(public).hexdigest(), uid + 1, uid + 2, uid),
            qualification=HostedRunWitness(REPOSITORY_ID, CI_PATH, source, "e" * 40, "main", "push", "111", "2",
                                           "completed", "success"),
            packaging=HostedRunWitness(REPOSITORY_ID, PACKAGE_PATH, "9" * 40, "f" * 40, "main", "workflow_dispatch",
                                       "222", "3", "completed", "success"),
            asset=adapters.ApprovedPrivateAsset(77, "333", True, "DJConnect-macOS-4.1.20-40588-unsigned.zip",
                                              "1" * 64, 2048),
        )
        self.fields = {
            "schema_version": 1, "kind": "apple_independent_package_promotion_v1",
            "policy_id": "isolated-v1", "application_repository_id": REPOSITORY_ID, "source_sha": source,
            "qualification_run": "111", "qualification_attempt": "2", "qualification_workflow_blob": "e" * 40,
            "package_run": "222", "package_attempt": "3", "package_workflow_head": "9" * 40,
            "package_workflow_blob": "f" * 40, "registry_repository_id": 77, "asset_id": "333",
            "asset_name": self.expected["asset"].name, "asset_sha256": self.expected["asset"].sha256, "asset_size": 2048,
            "issued_at_ms": 2000, "expires_at_ms": 4000, "unsigned_executable_sha256": "2" * 64,
            "platform": "macos", "version": "4.1.20", "build": "40588", "bundle_id": "dev.djconnect.mac",
        }

    def signed_bytes(self, fields):
        raw = adapters.canonical(fields)
        proof = subprocess.run(["/usr/bin/openssl", "dgst", "-sha256", "-sign", str(self.key)], input=raw,
                               capture_output=True, check=True).stdout
        return raw, proof

    def verify(self, **overrides):
        raw, proof = self.signed_bytes(self.fields)
        return adapters.verify_promoted_package(**(self.expected | {"seal": raw, "signature": proof} | overrides))

    def test_signed_canonical_package_cross_matches_host_run_and_asset(self):
        witness = self.verify()
        self.assertTrue(witness.independent_package_origin_verified)
        self.assertEqual((witness.source_sha, witness.packaging_run_attempt, witness.private_asset_id),
                         (self.expected["source"], "3", "333"))

    def test_valid_collector_signature_does_not_override_exact_host_coordinates(self):
        for key, value in [("qualification_run", "999"), ("qualification_attempt", "1"),
                           ("package_attempt", "4"), ("package_run", "111"), ("asset_id", "334"),
                           ("asset_size", 2049), ("asset_sha256", "3" * 64), ("source_sha", "3" * 40),
                           ("registry_repository_id", 78), ("package_workflow_blob", "1" * 40),
                           ("schema_version", True), ("expires_at_ms", 3000), ("platform", "watchos"),
                           ("bundle_id", "dev.djconnect.ios")]:
            with self.subTest(key=key):
                raw, proof = self.signed_bytes(self.fields | {key: value})
                with self.assertRaises(ControllerUnavailable):
                    self.verify(seal=raw, signature=proof)

    def test_invalid_issuer_signature_or_missing_isolation(self):
        for override in (
            {"signature": b"\x00" * 256},
            {"policy": replace(self.expected["policy"], public_key_sha256="4" * 64)},
            {"policy": replace(self.expected["policy"], builder_uid=os.geteuid())},
            {"asset": replace(self.expected["asset"], private=False)},
            {"packaging": replace(self.expected["packaging"], status="in_progress", conclusion="")},
        ):
            with self.subTest(overridden_fields=tuple(override)):
                with self.assertRaises(ControllerUnavailable):
                    self.verify(**override)

    def test_bad_seal_never_calls_signer_or_publisher(self):
        keys = {"policy": "collector_policy"}
        args = {keys.get(key, key): value for key, value in self.expected.items()}
        from unittest.mock import Mock
        publisher = Mock()
        with patch.object(adapters, "sign_checked_bundle") as signer:
            with self.assertRaises(ControllerUnavailable):
                adapters.run_authenticated_development_release(
                    **args, seal=adapters.canonical(self.fields), signature=b"\x00"*256,
                    job=None, signer_policy=None, private_unsigned_path=Path("/not-read"),
                    publish_redacted=publisher, expires_at_ms=3500,
                )
        signer.assert_not_called()
        publisher.assert_not_called()


class OfflineExtraction(unittest.TestCase):
    def extract(self, entries, *, anonymous=True, verify=lambda _: None, ipad=False, macos=False):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            package = root / "sealed.zip"
            with ZipFile(package, "w") as archive:
                for path, contents, kind in entries:
                    member = ZipInfo(path)
                    member.create_system = 3
                    member.external_attr = (kind | (0 if stat.S_IMODE(kind) else 0o755 if kind != stat.S_IFLNK else 0o777)) << 16
                    archive.writestr(member, contents)
            sandbox = root / "output"
            sandbox.mkdir(mode=0o700)
            with package.open("rb") as sealed:
                if anonymous:
                    package.unlink()
                app = adapters.extract_sealed_unsigned_app(sealed, sandbox, standalone_ipad=ipad, macos=macos)
                verify(app)

    def test_adjacent_provenance_is_not_a_second_extension(self):
        import struct
        root = "DJConnect.app/PlugIns/"
        path = root + "._Widget.appex"
        widget = root + "Widget.appex/"
        entries = [(widget, b"", stat.S_IFDIR),
                   (widget + "Info.plist", plistlib.dumps({
                       "CFBundleIdentifier": "dev.djconnect.ios.track-insight-widget"}), stat.S_IFREG)]
        blob = (struct.pack(">II16sH6I", 0x51607, 0x20000, b"Mac OS X        ", 2, 9, 50, 113, 2, 163, 0)
                + bytes(34) + struct.pack(">4s7IHHIIHB", b"ATTR", 0, 163, 152, 11, 0, 0, 0, 0, 1, 152, 11, 0, 21)
                + b"com.apple.provenance\0" + bytes(11))

        def verify(app):
            adapters._qualify_ios_bundle_paths(app)
            self.assertFalse((app / "PlugIns/._Widget.appex").exists())

        self.extract(entries + [(path, blob, stat.S_IFREG | 0o600)], verify=verify, ipad=True)
        with self.assertRaises(ControllerUnavailable):
            self.extract(entries + [(path, blob, stat.S_IFREG | 0o600)], verify=verify)
        for name, data, kind in [(path, blob, stat.S_IFREG), (path, blob[:-1], stat.S_IFREG | 0o600),
                                 (path, bytes(163), stat.S_IFREG | 0o600),
                                 (root + "._Absent.appex", blob, stat.S_IFREG | 0o600),
                                 (path, b"Widget.appex", stat.S_IFLNK)]:
            with self.subTest(name=name, kind=kind), self.assertRaises(ControllerUnavailable):
                self.extract(entries + [(name, data, kind)], ipad=True)

    def test_mac_framework_provenance_keeps_only_validated_aliases(self):
        root = "DJConnect.app/Contents/Frameworks/Fixture.framework/"
        blob = adapters._PROVENANCE_HEADER + bytes(11)
        entries = [(root + "Versions/A/Fixture", b"fixture", stat.S_IFREG),
                   (root + "Versions/Current", b"A", stat.S_IFLNK),
                   (root + "Fixture", b"Versions/Current/Fixture", stat.S_IFLNK)]
        sidecar = (root + "._Fixture", blob, stat.S_IFREG | 0o600)

        def verify(app):
            framework = app / "Contents/Frameworks/Fixture.framework"
            self.assertEqual(sorted(p.name for p in framework.iterdir()), ["Fixture", "Versions"])
            self.assertTrue((framework / "Fixture").is_symlink())
            self.assertEqual((framework / "Fixture").read_bytes(), b"fixture")

        self.extract(entries + [sidecar], macos=True, verify=verify)
        with self.assertRaises(ControllerUnavailable):
            self.extract(entries + [sidecar], ipad=True)
        for name, target, data in [("Other", b"Versions/A/Fixture", blob),
                                   ("Fixture", b"../../../../outside", blob),
                                   ("Fixture", b"._Fixture", blob),
                                   ("Fixture", b"Versions/A/Fixture", bytes(163))]:
            with self.subTest(name=name, target=target), self.assertRaises(ControllerUnavailable):
                self.extract(entries[:-1] + [(root + name, target, stat.S_IFLNK),
                             (root + "._" + name, data, stat.S_IFREG | 0o600)], macos=True)

    def test_extracts_only_app_structure_and_contained_framework_aliases(self):
        root = "DJConnect.app/Contents/Frameworks/Fixture.framework"
        def check(app):
            actual = app / "Contents/Frameworks/Fixture.framework/Fixture"
            self.assertTrue(actual.is_symlink())
            self.assertEqual(actual.read_bytes(), b"not runnable")
            self.assertEqual(list(app.parent.iterdir()), [app])
        self.extract([(root + "/Versions/A/Fixture", b"not runnable", stat.S_IFREG),
                      (root + "/Versions/Current", b"A", stat.S_IFLNK),
                      (root + "/Fixture", b"Versions/Current/Fixture", stat.S_IFLNK),
                      ("__MACOSX/" + root + "/._Fixture", b"not extracted", stat.S_IFREG)], verify=check)

    def test_rejects_escape_collisions_alias_child_or_named_input(self):
        root = "DJConnect.app/"
        simple = [(root + "Contents/Info.plist", b"fixture", stat.S_IFREG)]
        for name, entries in [
            ("traversal", [(root + "../external", b"x", stat.S_IFREG)]),
            ("duplicate implicit parent", [(root + "contents/item", b"x", stat.S_IFREG)]),
            ("absolute symlink", [(root + "Link", b"/etc", stat.S_IFLNK)]),
            ("escape", [(root + "Link", b"../outside", stat.S_IFLNK)]),
            ("ambiguous traversal", [(root + "Contents/Link", b"MaybeAlias/../Info.plist", stat.S_IFLNK)]),
            ("cycle", [(root + "A", b"B", stat.S_IFLNK), (root + "B", b"A", stat.S_IFLNK)]),
            ("write through link", [(root + "Alias", b"Contents", stat.S_IFLNK),
                                    (root + "Alias/Another", b"x", stat.S_IFREG)]),
            ("device", [(root + "device", b"x", stat.S_IFCHR)]),
            ("other root", [("Other.app/Contents/Info.plist", b"x", stat.S_IFREG)]),
        ]:
            with self.subTest(name=name):
                with self.assertRaises(ControllerUnavailable):
                    self.extract(simple + entries)
        with self.assertRaises(ControllerUnavailable):
            self.extract(simple, anonymous=False)


    def test_only_exact_ios_widget_can_reach_legacy_nested_bundle_signing(self):
        root = "DJConnect.app/"
        key = "CFBundleIdentifier"
        widget = root + "PlugIns/Widget.appex/Info.plist"
        good = [(widget, plistlib.dumps({key: "dev.djconnect.ios.track-insight-widget"}), stat.S_IFREG)]
        self.extract(good, verify=adapters._qualify_ios_bundle_paths)
        for entries in [
            [(widget, plistlib.dumps({key: "../../../outside"}), stat.S_IFREG)],
            good + [(root + "Other.app/Info.plist", b"unexpected nested bundle", stat.S_IFREG)],
            good + [(root + "PlugIns/Other.appex/Info.plist", good[0][1], stat.S_IFREG)],
        ]:
            with self.assertRaises(ControllerUnavailable):
                self.extract(entries, verify=adapters._qualify_ios_bundle_paths)


if __name__ == "__main__":
    unittest.main()
