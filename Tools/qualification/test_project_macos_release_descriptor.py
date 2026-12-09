"""Synthetic signed Mac facts and real local tree hashing; no signing/publish."""
from datetime import datetime, timezone
import hashlib
from pathlib import Path
import plistlib
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import project_macos_release_descriptor as mac
import signed_macos_widget_distribution as shape
from signed_iphone_host_receipt import InvalidReceipt, signed_tree_sha256
import apple_redacted_push_evidence as producer
import test_apple_redacted_push_evidence as redacted_fixture

import json


class MacReleaseDescriptorFixtures(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def inputs(self, label="first", build="40590"):
        app = self.root / label / "DJConnect.app"
        binary = app / "Contents" / "MacOS" / "DJConnect"
        binary.parent.mkdir(parents=True)
        executable = f"synthetic executable {label}".encode()
        binary.write_bytes(executable)
        info = {"CFBundleIdentifier": shape.MAC_APP, "CFBundlePackageType": "APPL",
                "CFBundleExecutable": "DJConnect", "CFBundleVersion": build,
                shape.MAC_ATTESTATION_PROFILE_KEY: shape.MAC_ATTESTATION_PROFILE}
        grants = {shape.APP_ID: shape.TEAM_ID+"."+shape.MAC_APP, shape.TEAM: shape.TEAM_ID,
                  shape.MAC_APS: "development", shape.MAC_APP_ATTEST_OPT_IN: ["CDhash"],
                  "com.apple.security.app-sandbox": True,
                  "com.apple.security.application-groups": ["group.dev.djconnect"]}
        leaf = f"synthetic cert {label}".encode()
        profile = {"Entitlements": dict(grants), "TeamIdentifier": [shape.TEAM_ID], "Platform": ["OSX"],
                   "DeveloperCertificates": [leaf], "ProvisionedDevices": [f"synthetic-host-{label}"],
                   "ExpirationDate": datetime.fromtimestamp(10, timezone.utc)}
        (app / "Contents" / "Info.plist").write_bytes(plistlib.dumps(info))
        (app / "Contents" / "embedded.provisionprofile").write_bytes(b"synthetic, never exported CMS")
        return app, info, grants, profile, leaf, executable

    def inspect(self, app, **kw):
        args = dict(source_sha="1"*40, workflow_sha="2"*40, run_id="51", run_attempt="2",
                    expires_at_ms=9000, now_ms=1000)
        return json.loads(mac.inspect_development_macos_tree(app, **(args | kw))[0])

    def test_reads_real_tree_and_distinct_new_build_host_without_device_pin(self):
        out = []
        for label, build in (("first", "40590"), ("second", "41099")):
            app, info, grants, profile, leaf, exe = self.inputs(label, build)
            with patch.object(mac, "_read_mac_role", return_value=(info, grants, profile, leaf)):
                row = self.inspect(app)
            self.assertEqual(row["build"], build)
            self.assertEqual(row["profile"], "macos_internal")
            self.assertEqual(row["roles"], ["ask_dj", "moments"])
            self.assertEqual(row["apns_environment"], "sandbox")
            self.assertEqual(row["app_attest_environment"], "production")
            self.assertEqual(row["app_attest_signing_shape"], "mac_cdhash_no_environment")
            self.assertEqual(row["signed_artifact_sha256"], signed_tree_sha256(app))
            self.assertEqual(row["signed_executable_sha256"], hashlib.sha256(exe).hexdigest())
            self.assertNotIn(label, json.dumps(row))
            out.append(row)
        self.assertNotEqual(out[0]["signed_artifact_sha256"], out[1]["signed_artifact_sha256"])

    def test_signed_and_cms_realms_cdhash_marker_leaf_and_expiry_fail_closed(self):
        app, info, grants, profile, leaf, _ = self.inputs()
        bad = [
            (info | {shape.MAC_ATTESTATION_PROFILE_KEY: ""}, grants, profile, leaf),
            ({key: value for key, value in info.items() if key != shape.MAC_ATTESTATION_PROFILE_KEY}, grants, profile, leaf),
            (info, {key: value for key, value in grants.items() if key != shape.MAC_APP_ATTEST_OPT_IN}, profile, leaf),
            (info, grants | {shape.MAC_APS:"production"}, profile, leaf),
            (info, grants | {shape.APP_ATTEST:"production"}, profile, leaf),
            (info, grants | {shape.APP_ATTEST:"development"}, profile, leaf),
            (info, grants | {shape.MAC_APP_ATTEST_OPT_IN:["Other"]}, profile, leaf),
            (info, grants, profile | {"Entitlements": grants | {shape.APP_ATTEST:"production"}}, leaf),
            (info, grants, profile | {"Entitlements": grants | {shape.MAC_APP_ATTEST_OPT_IN:[]}}, leaf),
            (info, grants, profile | {"DeveloperCertificates":[b"other"]}, leaf),
            (info, grants, profile | {"ExpirationDate":datetime.fromtimestamp(5, timezone.utc)}, leaf),
        ]
        for n, fixture in enumerate(bad):
            with self.subTest(case=n), patch.object(mac, "_read_mac_role", return_value=fixture), self.assertRaises(InvalidReceipt):
                self.inspect(app)

    def test_mutated_non_executable_member_invalidates_complete_signed_tree(self):
        app, info, grants, profile, leaf, _ = self.inputs()
        extra = app / "Contents" / "Resources"
        extra.mkdir()
        (extra / "Data.json").write_bytes(b"original")
        def read(_):
            (extra / "Data.json").write_bytes(b"changed")
            return info, grants, profile, leaf
        with patch.object(mac, "_read_mac_role", side_effect=read), self.assertRaises(InvalidReceipt):
            self.inspect(app)

    def test_reader_requires_native_apple_development_and_hardened_runtime(self):
        app, info, grants, profile, leaf, _ = self.inputs()
        signature = SimpleNamespace(stderr="CodeDirectory v=20500 flags=0x10000(runtime) hashes=1+2")
        with patch.object(mac.subprocess, "run", return_value=signature) as native,                 patch.object(mac.subprocess, "check_output", return_value=plistlib.dumps(grants)),                 patch.object(mac, "verified_cms", return_value=profile) as cms,                 patch.object(mac, "read_macos_signing_leaf", return_value=leaf):
            self.assertEqual(self.inspect(app)["build"], "40590")
        first = native.call_args_list[0].args[0]
        self.assertIn("--strict", first)
        self.assertIn("certificate leaf[field.1.2.840.113635.100.6.1.2] exists", first[5])
        cms.assert_called_once_with(b"synthetic, never exported CMS")

    def test_call_from_unchanged_two_artifact_redacted_emitter(self):
        app, info, grants, profile, leaf, exe = self.inputs()
        bridge = redacted_fixture.RedactedEvidenceFixture()
        bridge.setUp()
        self.addCleanup(bridge.doCleanups)
        with patch.object(mac, "_read_mac_role", return_value=(info, grants, profile, leaf)):
            self.assertEqual(producer.emit_development_macos_reference(app, bridge.context, bridge.publish), ("91","92"))
        evidence = json.loads(bridge.calls[0][2])
        self.assertEqual(len(evidence["descriptors"]), 1)
        self.assertEqual(json.loads(evidence["descriptors"][0])["profile"], "macos_internal")
        for _, _, raw in bridge.calls:
            self.assertNotIn(exe, raw)
            self.assertNotIn(b"provision", raw)
            self.assertNotIn(str(app).encode(), raw)
