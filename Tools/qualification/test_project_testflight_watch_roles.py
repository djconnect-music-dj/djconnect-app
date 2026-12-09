"""Private IPA/Watch projection; native Apple signature checks mocked."""
from contextlib import contextmanager, ExitStack
import hashlib
import json
from pathlib import Path
import plistlib
import sys
import unittest
from unittest.mock import patch
from zipfile import ZIP_DEFLATED, ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import apple_redacted_push_evidence as producer
import project_testflight_release_descriptor as tf
import signed_host_distribution as mobile
import signed_watch_release as watch
from signed_iphone_host_receipt import InvalidReceipt
import test_apple_redacted_push_evidence as redacted_fixture
import test_project_testflight_release_descriptor as mobile_fixture


class TestFlightSmartStackIntegration(unittest.TestCase):
    def setUp(self):
        fixture = mobile_fixture.TestFlightReleaseDescriptorFixtures()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        self.fixture = fixture
        self.watch_exe = b"native test Watch host"
        self.stack_exe = b"distinct native test Watch widget"
        self.observed_watch_roles = []

    def build(self, *, attest="production", moments=False, stack=True):
        f = self.fixture
        self.watch_grants = {
            "com.apple.developer.team-identifier":watch.TEAM,
            "application-identifier":watch.TEAM + "." + watch.WATCH,
            watch.APNS:"production", watch.GROUPS:[watch.APP_GROUP],
        }
        if attest is not None:
            self.watch_grants[watch.APP_ATTEST] = attest
        self.stack_grants = self.watch_grants | {
            "application-identifier":watch.TEAM + "." + watch.EXTENSION,
        }
        self.stack_grants.pop(watch.APP_ATTEST, None)
        widget = dict(f.widget)
        host = {"CFBundleIdentifier":watch.WATCH, "CFBundleExecutable":"DJConnectWatch",
                "CFBundleVersion":"40590", "CFBundleSupportedPlatforms":["WatchOS"], watch.APNS_INFO:"production",
                "WKCompanionAppBundleIdentifier":mobile.BUNDLE_ID}
        if moments:
            host.update({watch.MOMENTS_CAPABILITY:watch.MOMENTS_ROLE, watch.MOMENTS_ATTEST_INFO:"production"})
        ext = {"CFBundleIdentifier":watch.EXTENSION, "CFBundleExecutable":"DJConnectSmartStack",
               "CFBundleVersion":"40590", "CFBundleSupportedPlatforms":["WatchOS"], watch.APNS_INFO:"production",
               "NSExtension":{"NSExtensionPointIdentifier":watch.WIDGETKIT_POINT}}
        root = mobile_fixture.HOST_ROOT
        wdir = root + "/Watch/DJConnect.app"
        edir = wdir + "/PlugIns/DJConnectSmartStack.appex"
        iw = mobile_fixture.WIDGET_ROOT
        with ZipFile(f.ipa, "w", compression=ZIP_DEFLATED) as zipped:
            for path, plist in ((root + "/Info.plist", f.info), (iw + "/Info.plist", widget),
                                (wdir + "/Info.plist", host)):
                zipped.writestr(path, plistlib.dumps(plist))
            zipped.writestr(root + "/DJConnect", f.native)
            zipped.writestr(iw + "/DJConnectWidget", f.widget_bytes)
            zipped.writestr(wdir + "/DJConnectWatch", self.watch_exe)
            if stack:
                zipped.writestr(edir + "/Info.plist", plistlib.dumps(ext))
                zipped.writestr(edir + "/DJConnectSmartStack", self.stack_exe)
        return tf.QualifiedWatchArtifact("b"*40, hashlib.sha256(f.ipa.read_bytes()).hexdigest())

    def signed_watch(self, path: Path, identifier):
        info = plistlib.loads((path / "Info.plist").read_bytes())
        grants = {watch.WATCH:self.watch_grants, watch.EXTENSION:self.stack_grants,
                  mobile.BUNDLE_ID:self.fixture.host_grants}[identifier]
        return info, grants

    @contextmanager
    def native_boundary(self):
        real_watch_reader = tf.read_signed_watch_release
        def read(*args, **kwargs):
            roles = real_watch_reader(*args, **kwargs)
            self.observed_watch_roles.append(set(roles))
            return roles
        with ExitStack() as context:
            context.enter_context(patch.object(tf, "read_signed_host", side_effect=self.fixture.signed))
            context.enter_context(patch.object(mobile, "read_signed_host", side_effect=self.fixture.signed))
            context.enter_context(patch.object(watch, "_read_signed", side_effect=self.signed_watch))
            context.enter_context(patch.object(tf, "read_signed_watch_release", side_effect=read))
            yield

    def inspect(self, qualified=None):
        with self.native_boundary():
            rows = tf.inspect_testflight_mobile_ipa(
                self.fixture.ipa, source_sha="b"*40, workflow_sha="a"*40, run_id="11", run_attempt="2",
                expires_at_ms=9000, now_ms=1000, qualified_watch_artifact=qualified,
            )
        return [json.loads(row) for row in rows]

    def test_exact_independent_signed_smart_stack_keeps_distinct_roles(self):
        qualification = self.build(moments=True)
        rows = self.inspect(qualification)
        self.assertIn("watch_moment_alert_host", self.observed_watch_roles[-1])  # Native capability.
        records = [row for row in rows if row["platform"] == "watchos"]
        self.assertEqual(len(records), 1)
        record = records[0]
        self.assertEqual(record["profile"], "watch_widget_testflight")
        self.assertEqual(record["roles"], ["watch_smart_stack"])  # Never native Watch Moment.
        self.assertEqual(record["source_sha"], qualification.source_sha)
        self.assertEqual(record["signed_artifact_sha256"], qualification.signed_ipa_sha256)
        self.assertEqual(record["signed_executable_sha256"], hashlib.sha256(self.watch_exe).hexdigest())
        self.assertEqual(record["extension_executable_sha256"], hashlib.sha256(self.stack_exe).hexdigest())
        self.assertEqual({row["build"] for row in rows}, {"40590"})

    def test_missing_or_wrong_watch_host_attest_never_inherits_widget_or_iPhone(self):
        for realm in (None, "development"):
            with self.subTest(realm=realm):
                qualification = self.build(attest=realm, moments=True)
                rows = self.inspect(qualification)
                self.assertEqual(len(rows), 4)
                self.assertFalse(any(row["platform"] == "watchos" for row in rows))

    def test_valid_native_moment_qualification_without_stack_never_outputs_watch(self):
        qualification = self.build(stack=False, moments=True)
        rows = self.inspect(qualification)
        self.assertEqual(self.observed_watch_roles[-1], {"watch_moment_alert_host"})
        self.assertEqual(len(rows), 4)

    def test_unqualified_and_wrong_source_or_ipa_are_never_watch_proof(self):
        qualification = self.build()
        self.assertEqual(len(self.inspect()), 4)
        self.assertEqual(self.observed_watch_roles, [])
        for bad in (tf.QualifiedWatchArtifact("a"*40, qualification.signed_ipa_sha256),
                    tf.QualifiedWatchArtifact(qualification.source_sha, "0"*64)):
            with self.subTest(bad=bad), self.assertRaises(InvalidReceipt):
                self.inspect(bad)
        self.assertEqual(self.observed_watch_roles, [])

    def test_iPad_only_release_is_not_a_qualified_watch_companion(self):
        self.fixture.info["UIDeviceFamily"] = [2]
        qualification = self.build(moments=True)
        rows = self.inspect(qualification)
        self.assertEqual(len(rows), 2)
        self.assertEqual({row["platform"] for row in rows}, {"ipados"})
        self.assertEqual(self.observed_watch_roles, [])

    def test_wrong_extension_or_companion_executable_hash_binding_fails_closed(self):
        self.stack_exe = self.watch_exe
        with self.assertRaises(InvalidReceipt):
            self.inspect(self.build())
        self.stack_exe = self.fixture.native
        with self.assertRaises(InvalidReceipt):
            self.inspect(self.build())

    def test_same_final_ipa_through_redacted_uploader(self):
        qualification = self.build(moments=True)
        bridge = redacted_fixture.RedactedEvidenceFixture()
        bridge.setUp()
        self.addCleanup(bridge.doCleanups)
        with self.native_boundary():
            self.assertEqual(producer.emit_testflight_mobile_reference(
                self.fixture.ipa, bridge.context, bridge.publish, qualified_watch_artifact=qualification,
            ), ("91","92"))
        evidence = json.loads(bridge.calls[0][2])
        rows = [json.loads(row) for row in evidence["descriptors"]]
        self.assertEqual(len(rows), 5)
        self.assertEqual({row["signed_artifact_sha256"] for row in rows}, {qualification.signed_ipa_sha256})
        self.assertEqual([row["roles"] for row in rows if row["platform"] == "watchos"], [["watch_smart_stack"]])
        for _, _, payload in bridge.calls:
            self.assertNotIn(self.watch_exe, payload)
            self.assertNotIn(self.stack_exe, payload)
