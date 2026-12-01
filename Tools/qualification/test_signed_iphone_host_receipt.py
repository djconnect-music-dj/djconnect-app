"""Synthetic signed-iPhone receipt fixtures. No device or signing operations."""

import hashlib
import json
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import signed_iphone_host_receipt as receipt

METADATA = {
    "repository": receipt.REPOSITORY,
    "candidate_sha": "1" * 40,
    "relay_source_sha": "2" * 40,
    "run_id": "18181",
    "run_attempt": "2",
    "manifest_id": "release-apple-internal-4.1.0-40561-iphone-only",
    "artifact_id": "4242",
    "artifact_sha256": "3" * 64,
    "private_path": "/private/synthetic/path",
    "private_serial": "synthetic-physical-serial",
}
INFO = {
    "CFBundleIdentifier": receipt.BUNDLE_ID,
    "CFBundleExecutable": "DJConnect",
    "CFBundleVersion": "40561",
    "CFBundleShortVersionString": "4.1.0",
    "DJConnectInternalAPNSEnvironment": "development",
}
ENTITLEMENTS = {
    "application-identifier": "SYNTH00001." + receipt.BUNDLE_ID,
    "aps-environment": "development",
    receipt.APP_ATTEST: "development",
}


class SignedIPhoneHostReceiptTests(unittest.TestCase):
    def test_exact_projection_and_stable_canonical_checksum(self):
        first = receipt.build_receipt(
            METADATA, INFO, ENTITLEMENTS, "4" * 64, "5" * 64, "6" * 64
        )
        second = receipt.build_receipt(
            dict(reversed(tuple(METADATA.items()))),
            INFO,
            ENTITLEMENTS,
            "4" * 64,
            "5" * 64,
            "6" * 64,
        )
        self.assertEqual(first, second)
        payload = first["payload"]
        self.assertEqual(
            payload,
            {
                "repository": receipt.REPOSITORY,
                "candidate_sha": "1" * 40,
                "relay_source_sha": "2" * 40,
                "run_id": "18181",
                "run_attempt": "2",
                "manifest_id": METADATA["manifest_id"],
                "artifact_id": "4242",
                "artifact_sha256": "3" * 64,
                "kind": "apple_private_iphone_signed_host_v1",
                "target_device": "iphone",
                "signed_bundle_id": receipt.BUNDLE_ID,
                "signed_bundle_version": "4.1.0",
                "signed_bundle_build": "40561",
                "signed_artifact_digest_format": receipt.TREE_FORMAT,
                "signed_artifact_sha256": "4" * 64,
                "signed_provisioning_profile_sha256": "5" * 64,
                "signed_executable_sha256": "6" * 64,
                "aps_environment_entitlement": "development",
                "apns_environment": "sandbox",
                "app_attest_environment_entitlement": "development",
            },
        )
        expected_checksum = hashlib.sha256(
            json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("ascii")
        ).hexdigest()
        self.assertEqual(first["signed_environment_receipt_sha256"], expected_checksum)
        self.assertNotIn("SYNTH00001", json.dumps(first))
        self.assertNotIn("app_attest_category", payload)

    def test_rejects_cross_build_source_and_missing_independent_entitlement(self):
        for metadata, info, entitlements in (
            (
                {
                    **METADATA,
                    "manifest_id": "release-apple-internal-4.1.0-40560-iphone-only",
                },
                INFO,
                ENTITLEMENTS,
            ),
            ({**METADATA, "repository": "synthetic/other"}, INFO, ENTITLEMENTS),
            ({**METADATA, "relay_source_sha": "invalid"}, INFO, ENTITLEMENTS),
            ({**METADATA, "run_attempt": "0"}, INFO, ENTITLEMENTS),
            (
                METADATA,
                {**INFO, "CFBundleIdentifier": "dev.djconnect.ios.watch"},
                ENTITLEMENTS,
            ),
            (
                METADATA,
                {**INFO, "DJConnectInternalAPNSEnvironment": "production"},
                ENTITLEMENTS,
            ),
            (METADATA, INFO, {**ENTITLEMENTS, "aps-environment": "production"}),
            (METADATA, INFO, {**ENTITLEMENTS, receipt.APP_ATTEST: None}),
            (METADATA, INFO, {**ENTITLEMENTS, receipt.APP_ATTEST: ["development"]}),
            (METADATA, INFO, {**ENTITLEMENTS, receipt.APP_ATTEST: "production"}),
        ):
            with (
                self.subTest(info=info, entitlements=entitlements),
                self.assertRaises(receipt.InvalidReceipt),
            ):
                receipt.build_receipt(
                    metadata, info, entitlements, "4" * 64, "5" * 64, "6" * 64
                )

    def test_mini_receipt_requires_mini_manifest_and_signed_activity_support(self):
        metadata = {**METADATA, "manifest_id": METADATA["manifest_id"].replace("iphone-only", "ipad-mini")}
        info = {**INFO, "UIDeviceFamily": [1, 2], "NSSupportsLiveActivities": True}
        pins = ("4" * 64, "5" * 64, "6" * 64)
        built = receipt.build_receipt(metadata, info, ENTITLEMENTS, *pins, target_device="ipad-mini")
        payload = built["payload"]
        iphone = receipt.build_receipt(METADATA, INFO, ENTITLEMENTS, *pins)["payload"]
        self.assertEqual(payload.keys(), iphone.keys())
        self.assertEqual(payload["target_device"], "ipad-mini")
        self.assertEqual(payload["kind"], "apple_private_ipad_mini_signed_host_v1")
        self.assertEqual(built["signed_environment_receipt_sha256"], hashlib.sha256(receipt.canonical(payload)).hexdigest())
        self.assertNotIn("synthetic-physical-serial", json.dumps(built))
        for candidate, signed_info, entitlements in (
            (METADATA, info, ENTITLEMENTS),
            (metadata, {**info, "UIDeviceFamily": [1, "2"]}, ENTITLEMENTS),
            (metadata, {**info, "NSSupportsLiveActivities": False}, ENTITLEMENTS),
            (metadata, info, {**ENTITLEMENTS, receipt.APP_ATTEST: None}),
        ):
            with self.subTest(candidate=candidate, signed_info=signed_info), self.assertRaises(receipt.InvalidReceipt):
                receipt.build_receipt(candidate, signed_info, entitlements, *pins, target_device="ipad-mini")

    def test_tree_is_location_independent_but_seals_bytes_links_and_mode(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            for name in ("first.app", "second.app"):
                app = root / name
                app.mkdir()
                (app / "Signature").write_bytes(b"synthetic-signature")
                (app / "Alias").symlink_to("Signature")
            first, second = root / "first.app", root / "second.app"
            baseline = receipt.signed_tree_sha256(first)
            self.assertEqual(receipt.signed_tree_sha256(second), baseline)
            (second / "Signature").write_bytes(b"different-signature")
            self.assertNotEqual(receipt.signed_tree_sha256(second), baseline)
            (second / "Signature").write_bytes(b"synthetic-signature")
            (second / "Signature").chmod(0o700)
            self.assertNotEqual(receipt.signed_tree_sha256(second), baseline)
            (second / "Alias").unlink()
            (second / "Alias").symlink_to("../first.app/Signature")
            with self.assertRaises(receipt.InvalidReceipt):
                receipt.signed_tree_sha256(second)

    def test_readback_requires_strict_verification_and_reads_signed_plist(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary)
            (app / "Info.plist").write_bytes(plistlib.dumps(INFO))
            completed = subprocess.CompletedProcess(
                [], 0, stdout=plistlib.dumps(ENTITLEMENTS)
            )
            with patch.object(
                receipt.subprocess, "run", side_effect=[completed, completed]
            ) as run:
                self.assertEqual(receipt.read_signed_host(app), (INFO, ENTITLEMENTS))
                verification = run.call_args_list[0]
                self.assertEqual(
                    verification.args[0],
                    ["/usr/bin/codesign", "--verify", "--deep", "--strict", app],
                )
                self.assertTrue(verification.kwargs["check"])
                self.assertIn("--entitlements", run.call_args_list[1].args[0])
            with patch.object(
                receipt.subprocess,
                "run",
                side_effect=subprocess.CalledProcessError(1, []),
            ) as run:
                with self.assertRaises(subprocess.CalledProcessError):
                    receipt.read_signed_host(app)
                run.assert_called_once()

    def test_launch_pins_are_the_separately_bounded_signed_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary)
            profile = app / "embedded.mobileprovision"
            profile.write_bytes(b"synthetic-profile")
            executable = app / "DJConnect"
            executable.write_bytes(b"synthetic-signed-executable")
            pins = receipt.signed_launch_pins(app, INFO)
            self.assertEqual(
                pins,
                (
                    hashlib.sha256(profile.read_bytes()).hexdigest(),
                    hashlib.sha256(executable.read_bytes()).hexdigest(),
                ),
            )
            with self.assertRaises(receipt.InvalidReceipt):
                receipt.signed_launch_pins(
                    app, {**INFO, "CFBundleExecutable": "../DJConnect"}
                )
            executable.unlink()
            executable.symlink_to(profile.name)
            with self.assertRaises(receipt.InvalidReceipt):
                receipt.signed_launch_pins(app, INFO)
            executable.unlink()
            executable.touch()
            with self.assertRaises(receipt.InvalidReceipt):
                receipt.signed_launch_pins(app, INFO)
