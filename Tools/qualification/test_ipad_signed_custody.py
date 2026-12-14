import hashlib
import json
from pathlib import Path
import plistlib
import sys
import tempfile
from types import SimpleNamespace as Record
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
from ipad_signed_custody import IPadReview, check_review, reserve, retain, signed_tree_sha256
from project_push_controller_review import ControllerUnavailable


def encode(data):
    return (json.dumps(data, sort_keys=True, indent=2) + "\n").encode()


class IPadCustody(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.package = Record(package_sha256="b"*64, source_sha="a"*40, platform="ios",
                              bundle_id="dev.djconnect.ios", version="4.1.27", build="40595",
                              private_registry_id=12, private_asset_id="34", qualification_run_id="5",
                              packaging_run_id="6", packaging_run_attempt="3")
        name = "release-apple-internal-4.1.27-40595-ipad-mini"
        self.data = dict(kind="platform_release_operational_manifest", schema_version=1,
            platform_version="4.1", release_profile="INTERNAL_RELEASE", release_version="4.1.27",
            status="PROTECTED_CORE_REVIEW_REQUIRED", approval=dict(state="REQUIRES_PROTECTED_DESCRIPTOR"),
            manifest_id=name, deployment_constraints=dict(dispatch_now=[], signing_receipt_only=["ipad-mini"]),
            repositories=[dict(repository="djconnect-music-dj/djconnect-app", source_sha="a"*40,
                               version="4.1.27", build_number="40595")],
            artifact_bindings=[dict(target="apple_private_device", target_device="ipad-mini",
                github_repository_id=12, artifact_id="34", github_release_asset_id=34,
                artifact_sha256="b"*64, signing="local_developer_provisioning_required")],
            private_release_evidence=dict(main_ci_run=5, packaging_run=6, packaging_attempt=3))
        self.job = Record(job_id="100", run=Record(run="101", attempt="1", head_sha="d"*40))
        self.app = self.root / "DJConnect.app"
        for folder, identifier in ((self.app, "dev.djconnect.ios"),
                (self.app / "PlugIns/DJConnectWidget.appex", "dev.djconnect.ios.track-insight-widget")):
            folder.mkdir(parents=True)
            (folder / "Info.plist").write_bytes(plistlib.dumps(dict(CFBundleIdentifier=identifier,
                CFBundleVersion="40595", CFBundleShortVersionString="4.1.27", UIDeviceFamily=[1, 2])))

    def review(self):
        raw = encode(self.data)
        def resolve(head, target, device):
            self.assertEqual((head, target, device), ("c"*40, "ipad-mini", "fixture"))
            return encode(dict(schema_version=1, kind="private_apple_signing_descriptor",
                operation="signed_host_receipt_only", apple_product_sha="a"*40,
                build=40595, release_version="4.1.27", manifests={self.data["manifest_id"]:
                    dict(target="ipad-mini", name="PLATFORM_4_1_APPLE_40595_IPAD_MINI_SIGNING_MANIFEST.json",
                         sha256=hashlib.sha256(raw).hexdigest())}))
        return IPadReview(self.root, "c"*40, resolve, raw)

    def test_paired_descriptor_requires_both_devices_and_separate_realms(self):
        from project_paired_signing import Pair, TEAM, WATCH
        name = "release-apple-internal-4.1.27-40595-iphone-watch-moment-attest"
        self.data["manifest_id"] = name
        self.data["artifact_bindings"][0].update(target_device="iphone", paired_watch_validation="required")
        plan = dict(role="watch_moment_alert", operation="signed_host_receipt_only", target_device="iphone",
                    paired_watch_validation="required", bundle_id=WATCH, team_id=TEAM, signed_build="40595",
                    apns_environment="sandbox", app_attest_environment="development",
                    selected_watch_profile_sha256="b"*64, selected_watch_signing_leaf_sha1="e"*40)
        self.data["deployment_constraints"].update(signing_receipt_only=["iphone"], watch_moment_first_key_v1=plan)
        pair = Pair("a"*16, self.root/"watch.mobileprovision", ())
        def check(device="b"*16, selected=pair):
            raw = encode(self.data)
            def resolve(head, target, devices):
                self.assertEqual((head, target, devices), ("c"*40, "iphone", ("b"*16, "a"*16)))
                return encode(dict(schema_version=1, kind="private_apple_signing_descriptor",
                    operation="signed_host_receipt_only", apple_product_sha="a"*40, build=40595,
                    release_version="4.1.27", manifests={name:dict(target="iphone",
                        name="PLATFORM_4_1_APPLE_40595_IPHONE_WATCH_MOMENT_ATTEST_SIGNING_MANIFEST.json",
                        sha256=hashlib.sha256(raw).hexdigest())}))
            review = IPadReview(self.root, "c"*40, resolve, raw, "iphone", selected)
            check_review(review, self.package, device, lambda: True, 10**14)
        check()
        with self.assertRaises(ControllerUnavailable):
            check(selected=None)
        with self.assertRaises(ControllerUnavailable):
            check(device="a"*16)
        for key, wrong in (("app_attest_environment", "production"), ("signed_build", "40596"),
                           ("paired_watch_validation", "disabled"), ("apns_environment", "production")):
            old = plan[key]
            plan[key] = wrong
            with self.assertRaises(ControllerUnavailable):
                check()
            plan[key] = old

    def validate(self, guard=lambda: True, expiry=10**14):
        check_review(self.review(), self.package, "fixture", guard, expiry)

    def test_select_independent_of_build_and_other_entries(self):
        from ipad_signed_custody import select_manifest
        for build in ("82", "501234"):
            self.package.build = build
            prefix = f"release-apple-internal-{self.package.version}-{build}-"
            entries = {}
            for target, suffix in (("ipad", "ipad"), ("ipad-mini", "ipad-mini"),
                                   ("macmini", "mac-mini"), ("macbook", "macbook"),
                                   ("iphone", "iphone-watch-moment-attest")):
                entries[prefix + suffix] = dict(target=target,
                    name=f"PLATFORM_4_1_APPLE_{build}_{suffix.upper().replace('-', '_')}_SIGNING_MANIFEST.json",
                    sha256=hashlib.sha256(target.encode()).hexdigest())
            descriptor = dict(schema_version=1, kind="private_apple_signing_descriptor",
                              operation="signed_host_receipt_only", apple_product_sha=self.package.source_sha,
                              build=int(build), release_version=self.package.version, manifests=entries)
            for key, entry in entries.items():
                target = entry["target"]
                self.assertEqual(select_manifest(encode(descriptor), self.package, target, target.encode()), key)
                with self.assertRaises(ControllerUnavailable):
                    select_manifest(encode(descriptor), self.package, target, b"wrong")
            entries[prefix + "mac-mini"]["target"] = "macbook"
            with self.assertRaises(ControllerUnavailable):
                select_manifest(encode(descriptor), self.package, "macbook", b"macbook")

    def test_mac_requires_exact_enrollment_and_widget(self):
        self.package.platform = "macos"
        self.package.bundle_id = "dev.djconnect.mac"
        name = "release-apple-internal-4.1.27-40595-mac-mini"
        self.data.update(manifest_id=name, deployment_constraints=dict(
            dispatch_now=[], signing_receipt_only=["macmini"]))
        self.data["artifact_bindings"][0].update(target_device="macmini", paired_watch_validation="disabled")
        manifest = encode(self.data)

        def resolve(head, target, device):
            self.assertEqual((head, target, device), ("c"*40, "macmini", "mini"))
            return encode(dict(schema_version=1, kind="private_apple_signing_descriptor",
                operation="signed_host_receipt_only", apple_product_sha=self.package.source_sha,
                build=40595, release_version=self.package.version, manifests={name:
                    dict(target="macmini", name="PLATFORM_4_1_APPLE_40595_MAC_MINI_SIGNING_MANIFEST.json",
                         sha256=hashlib.sha256(manifest).hexdigest())}))

        review = IPadReview(self.root, "c"*40, resolve, manifest, "macmini")
        def validate():
            check_review(review, self.package, "mini", lambda: True, 10**14)
        validate()
        root = self.app / "Contents"
        for folder, identifier in ((root, self.package.bundle_id), (root / "PlugIns/DJConnectWidget.appex/Contents",
                                  "dev.djconnect.mac.track-insight-widget")):
            folder.mkdir(parents=True, exist_ok=True)
            (folder / "Info.plist").write_bytes(plistlib.dumps(dict(CFBundleIdentifier=identifier,
                CFBundleVersion=self.package.build, CFBundleShortVersionString=self.package.version,
                CFBundleSupportedPlatforms=["MacOSX"])))
        slot = reserve(self.root, self.package)
        retain(slot, self.app, signed_tree_sha256(self.app), self.package, self.job, review, validate)
        self.assertEqual(json.loads((slot / "retained.json").read_bytes())["target"], "macmini")

    def test_exact_review(self):
        self.validate()

    def test_wrong_package(self):
        for key in ("source_sha", "build", "packaging_run_attempt", "private_asset_id", "package_sha256"):
            with self.subTest(key=key):
                original = getattr(self.package, key)
                setattr(self.package, key, "99")
                with self.assertRaises(ControllerUnavailable):
                    self.validate()
                setattr(self.package, key, original)

    def test_broader_request_denied(self):
        self.data["deployment_constraints"]["dispatch_now"] = ["ipad-mini"]
        with self.assertRaises(ControllerUnavailable):
            self.validate()

    def test_expired_or_revoked(self):
        with self.assertRaises(ControllerUnavailable):
            self.validate(expiry=1)
        with self.assertRaises(ControllerUnavailable):
            self.validate(iter([True, False]).__next__)

    def test_signed_tree_round_trip_and_replay(self):
        slot = reserve(self.root, self.package)
        digest = signed_tree_sha256(self.app)
        retain(slot, self.app, digest, self.package, self.job, self.review(), self.validate)
        receipt = json.loads((slot / "retained.json").read_bytes())
        self.assertEqual(receipt["signed_tree_sha256"], digest)
        self.assertEqual(receipt["signed_sha256"], hashlib.sha256((slot / "signed.zip").read_bytes()).hexdigest())
        with self.assertRaises(FileExistsError):
            reserve(self.root, self.package)

    def test_watch_and_mutation_denied(self):
        slot = reserve(self.root, self.package)
        prior = signed_tree_sha256(self.app)
        (self.app / "changed").touch()
        with self.assertRaises(ControllerUnavailable):
            retain(slot, self.app, prior, self.package, self.job, self.review(), self.validate)
        (self.app / "Watch").mkdir()
        with self.assertRaises(ControllerUnavailable):
            retain(slot, self.app, signed_tree_sha256(self.app), self.package, self.job, self.review(), self.validate)
        self.assertEqual(list(slot.iterdir()), [])

    def test_lost_authority_before_commit(self):
        slot = reserve(self.root, self.package)
        def guard():
            self.assertFalse((slot / "pending.json").exists())
        with self.assertRaises(AssertionError):
            retain(slot, self.app, signed_tree_sha256(self.app), self.package, self.job, self.review(), guard)
        self.assertTrue((slot / "pending.json").exists())
        self.assertFalse((slot / "retained.json").exists())

    def test_retention_only_after_both_verified_publications(self):
        from contextlib import nullcontext
        from unittest.mock import patch
        import protected_apple_release_adapters as adapter
        package_file = self.root / "unsigned.zip"
        package_file.write_bytes(b"fixture")
        publisher = Record(complete=False, failed=False)

        def controller(**kwargs):
            with kwargs["signing_adapter"](opened_package=None, package=self.package):
                self.assertFalse((self.root / self.package.package_sha256 / "retained.json").exists())
                if publisher.failed:
                    raise RuntimeError("incomplete publication")
            return ("1", "2")

        def perform():
            with patch.object(adapter, "verify_promoted_package", return_value=self.package), \
                 patch.object(adapter, "run_internal_controller_reference", side_effect=controller), \
                 patch.object(adapter, "sign_checked_bundle", return_value=nullcontext(self.app)):
                return adapter.run_authenticated_development_release(
                    pin=Record(mobile_playback_activity_role=True, mobile_widget_role=True), job=self.job,
                    collector_policy=None, signer_policy=Record(ios_device_udid="fixture"),
                    seal=b'{"expires_at_ms":100000000000000}', signature=None, qualification=None,
                    packaging=None, asset=Record(size=7), source=self.package.source_sha,
                    private_unsigned_path=package_file, publish_redacted=publisher,
                    now_ms=1, expires_at_ms=10**14, exclusive_job_guard=lambda: True,
                    ipad_review=self.review())

        with self.assertRaises(ControllerUnavailable):
            perform()
        self.assertEqual(list((self.root / self.package.package_sha256).iterdir()), [])
        publisher.complete = True
        with self.assertRaises(FileExistsError):
            perform()
        self.package.package_sha256 = "f"*64
        self.data["artifact_bindings"][0]["artifact_sha256"] = self.package.package_sha256
        self.assertEqual(perform(), ("1", "2"))
        self.assertTrue((self.root / self.package.package_sha256 / "retained.json").is_file())
