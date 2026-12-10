"""Private IPA extraction/lineage fixtures; native signatures are mocked."""
import hashlib
import json
from pathlib import Path
import plistlib
import stat
import struct
import tempfile
import sys
import unittest
from unittest.mock import patch
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import apple_redacted_push_evidence as producer
import project_testflight_release_descriptor as tf
import signed_host_distribution as mobile
import test_apple_redacted_push_evidence as redacted_fixture
from signed_iphone_host_receipt import InvalidReceipt

HOST_ROOT = "Payload/DJConnect.app"
WIDGET_ROOT = HOST_ROOT + "/PlugIns/DJConnectWidget.appex"


class TestFlightReleaseDescriptorFixtures(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.ipa = self.root / "private.ipa"
        self.native = b"NATIVE TESTFLIGHT BYTES not for upload"
        self.widget_bytes = b"DISTINCT WIDGET BYTES"
        self.visits = []
        self.info = {
            "CFBundleIdentifier": mobile.BUNDLE_ID, "CFBundleExecutable": "DJConnect", "CFBundleVersion": "40590",
            "CFBundleSupportedPlatforms": ["iPhoneOS"], "CFBundlePackageType": "APPL",
            "NSSupportsLiveActivities": True, "UIDeviceFamily": [1, 2],
            "DJConnectInternalAPNSEnvironment": "production",
            "DJConnectOrdinaryActivityPlaybackUpdateScope": "private_existing_activity_playback_v1",
        }
        self.widget = dict(self.info, CFBundleIdentifier=mobile.IOS_WIDGET, CFBundleExecutable="DJConnectWidget",
                           NSExtension={"NSExtensionPointIdentifier":mobile.WIDGET_EXTENSION_POINT})
        self.host_grants = {
            "com.apple.developer.team-identifier": mobile.TEAM_ID,
            "application-identifier": mobile.TEAM_ID + "." + mobile.BUNDLE_ID,
            "aps-environment": "production", mobile.APP_ATTEST: "production",
            "com.apple.security.application-groups":["group.dev.djconnect"],
        }
        self.widget_grants = self.host_grants | {"application-identifier":mobile.TEAM_ID+"."+mobile.IOS_WIDGET}
        self.widget_grants.pop(mobile.APP_ATTEST)

    def build(self, *, widget=True, add=()):
        with ZipFile(self.ipa, "w", compression=ZIP_DEFLATED) as zipped:
            zipped.writestr(HOST_ROOT + "/Info.plist", plistlib.dumps(self.info))
            zipped.writestr(HOST_ROOT + "/DJConnect", self.native)
            zipped.writestr(HOST_ROOT + "/image.jpg", b"bounded resource")
            # A Watch payload is part of the archive digest; its host and
            # extension are never individually projected by this policy.
            zipped.writestr(HOST_ROOT + "/Watch/DJConnect.app/Info.plist", b"unread Watch marker")
            if widget:
                zipped.writestr(WIDGET_ROOT + "/Info.plist", plistlib.dumps(self.widget))
                zipped.writestr(WIDGET_ROOT + "/DJConnectWidget", self.widget_bytes)
            for path, data in add:
                zipped.writestr(path, data)

    def signed(self, path, *, signing_requirement):
        self.assertEqual(signing_requirement, mobile.SIGNING_REQUIREMENT)
        actual = plistlib.loads((path / "Info.plist").read_bytes())
        identifier = actual["CFBundleIdentifier"]
        self.visits.append(identifier)
        grants = {mobile.BUNDLE_ID:self.host_grants, mobile.IOS_WIDGET:self.widget_grants}[identifier]
        return actual, grants

    def inspect(self, signer=None, **options):
        with patch.object(tf, "read_signed_host", side_effect=signer or self.signed), \
                patch.object(mobile, "read_signed_host", side_effect=self.signed):
            rows = tf.inspect_testflight_mobile_ipa(self.ipa, source_sha="b"*40, workflow_sha="a"*40, run_id="11",
                                                   run_attempt="2", expires_at_ms=9000, now_ms=1000, **options)
        return tuple(json.loads(raw) for raw in rows)

    def test_exact_final_ipa_with_distinct_widgets_and_no_other_roles(self):
        self.build()
        original = self.ipa.read_bytes()
        rows = self.inspect()
        self.assertEqual(self.ipa.read_bytes(), original)
        self.assertEqual(self.visits, [mobile.BUNDLE_ID, mobile.IOS_WIDGET])
        self.assertEqual(len(rows), 4)
        self.assertEqual({row["platform"] for row in rows}, {"ios", "ipados"})
        for row in rows:
            self.assertEqual(row["signed_artifact_sha256"], hashlib.sha256(original).hexdigest())
            self.assertEqual(row["signed_executable_sha256"], hashlib.sha256(self.native).hexdigest())
            self.assertEqual(row["source_sha"], "b"*40)
            self.assertEqual(row["build"], "40590")
            self.assertEqual(row["apns_environment"], "production")
            if row["profile"] == "ios_widget_testflight":
                self.assertEqual(row["roles"], ["widgetkit"])
                self.assertEqual(row["extension_bundle_id"], mobile.IOS_WIDGET)
                self.assertEqual(row["extension_executable_sha256"], hashlib.sha256(self.widget_bytes).hexdigest())
            else:
                self.assertEqual(row["roles"], ["ask_dj", "moments"])

    def test_playback_scope_never_attaches_to_widget_or_defaults_on(self):
        self.build()
        rows = self.inspect(require_playback_role=True)
        self.assertEqual(len(rows), 4)
        for row in rows:
            if row["profile"] == "ios_widget_testflight":
                self.assertEqual(row["roles"], ["widgetkit"])
                self.assertNotIn("activitykit_playback_update_scope", row)
            else:
                self.assertEqual(row["roles"], ["ask_dj", "live_activity", "moments"])
                self.assertEqual(row["activitykit_playback_update_scope"], "private_existing_activity_playback_v1")
        self.info.pop("DJConnectOrdinaryActivityPlaybackUpdateScope")
        self.info["DJConnectOrdinaryActivityKitUpdateScope"] = "neutral_existing_activity_v1"
        self.build()
        with self.assertRaises(InvalidReceipt):
            self.inspect(require_playback_role=True)

    def test_widget_absent_is_not_authorized_and_wrong_roles_fail_closed(self):
        self.build(widget=False)
        self.assertEqual({row["profile"] for row in self.inspect()}, {"ios_testflight"})
        self.build()
        for bad in ({"aps-environment":"development"}, {"application-identifier":"wrong.bundle"},
                    {"com.apple.security.application-groups":["foreign"]}):
            orig = self.widget_grants
            self.widget_grants = orig | bad
            with self.subTest(bad=bad), self.assertRaises(InvalidReceipt):
                self.inspect()
            self.widget_grants = orig
        for bad in ({mobile.APP_ATTEST:"development"}, {"get-task-allow":True}, {"aps-environment":"development"},
                    {"com.apple.security.application-groups":[]}):
            orig = self.host_grants
            self.host_grants = orig | bad
            with self.subTest(bad=bad), self.assertRaises(InvalidReceipt):
                self.inspect()
            self.host_grants = orig
        self.widget.update(CFBundleVersion="40591")
        self.build()
        with self.assertRaises(InvalidReceipt):
            self.inspect()
        self.widget.update(CFBundleVersion="40590")
        self.info.update(CFBundleSupportedPlatforms=["WatchOS"])
        self.build()
        with self.assertRaises(InvalidReceipt):
            self.inspect()

    def test_unsafe_archive_members_and_unbounded_central_table_fail_before_signatures(self):
        symlink = ZipInfo(HOST_ROOT + "/BadLink")
        symlink.create_system = 3
        symlink.external_attr = (stat.S_IFLNK | 0o777) << 16
        for member in ("../escape", "/absolute", "Payload/Another.app/Info.plist",
                       HOST_ROOT + "/IMAGE.JPG", HOST_ROOT + "/Nested/../alien", symlink):
            with self.subTest(member=member):
                self.build(add=[(member,b"target")])
                self.visits.clear()
                with self.assertRaises(InvalidReceipt):
                    self.inspect()
                self.assertEqual(self.visits, [])
        self.build()
        corrupt = bytearray(self.ipa.read_bytes())
        eocd = corrupt.rfind(b"PK\x05\x06")
        struct.pack_into("<HH", corrupt, eocd+8, 65000, 65000)
        self.ipa.write_bytes(corrupt)
        with self.assertRaises(InvalidReceipt):
            self.inspect()

    def test_in_place_archive_replacement_and_staged_mutation_fail(self):
        for changed in ("append", "swap", "private extraction changed"):
            self.build()
            def sign(path, *, signing_requirement):
                result = self.signed(path, signing_requirement=signing_requirement)
                if changed == "append":
                    with self.ipa.open("ab") as stream:
                        stream.write(b"changed")
                elif changed == "swap":
                    swapped = self.root / "swap.ipa"
                    swapped.write_bytes(self.ipa.read_bytes())
                    swapped.replace(self.ipa)
                else:
                    (path / "image.jpg").write_bytes(b"changed")
                return result
            with self.subTest(changed=changed), self.assertRaises(InvalidReceipt):
                self.inspect(sign)

    def test_redacted_two_artifact_transport_has_no_ipa_or_native_bytes(self):
        self.build()
        bridge = redacted_fixture.RedactedEvidenceFixture()
        bridge.setUp()
        self.addCleanup(bridge.doCleanups)
        with patch.object(tf, "read_signed_host", side_effect=self.signed), \
                patch.object(mobile, "read_signed_host", side_effect=self.signed):
            self.assertEqual(producer.emit_testflight_mobile_reference(self.ipa, bridge.context, bridge.publish), ("91","92"))
        body = json.loads(bridge.calls[0][2])
        self.assertEqual(len(body["descriptors"]), 4)
        for _, _, raw in bridge.calls:
            self.assertNotIn(self.native, raw)
            self.assertNotIn(self.widget_bytes, raw)
            self.assertNotIn(str(self.ipa).encode(), raw)
