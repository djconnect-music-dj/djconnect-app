"""Watch export policy tests use synthetic signing facts and no native keys."""

import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import signed_watch_release as watch

SOURCE = "1" * 40
BUILD = "41324"  # Not an allowance for a single paired historic candidate.


class SignedWatchReleaseTests(unittest.TestCase):
    def setUp(self):
        lab = tempfile.TemporaryDirectory()
        self.addCleanup(lab.cleanup)
        self.parent = Path(lab.name) / "DJConnect.app"
        self.host = self.parent / "Watch/DJConnect.app"
        self.extension = self.host / "PlugIns/Complications.appex"
        self.facts = {}
        self.profiles = {}
        self.steps = []
        self.distribution = "development"
        self.realm = "development"
        self.init_parent()
        self.add_host()
        self.add_extension()
        verifier = patch.object(watch, "read_signed_host", side_effect=self.read_signature)
        native = patch.object(watch.subprocess, "run", side_effect=self.read_cms)
        verifier.start()
        native.start()
        self.addCleanup(native.stop)
        self.addCleanup(verifier.stop)

    def fake_bundle(self, path, identifier, **fields):
        path.mkdir(parents=True, exist_ok=True)
        executable = "Fixture"
        info = {
            "CFBundleIdentifier": identifier, "CFBundleVersion": BUILD, "CFBundleExecutable": executable,
            watch.APNS_INFO: self.realm, **fields,
        }
        entitlements = {
            "com.apple.developer.team-identifier": watch.TEAM,
            "application-identifier": f"{watch.TEAM}.{identifier}", watch.APNS: self.realm,
            "get-task-allow": self.distribution == "development", watch.GROUPS: [watch.APP_GROUP],
        }
        (path / "Info.plist").write_bytes(plistlib.dumps(info))
        (path / executable).write_bytes(("synthetic " + identifier).encode())
        self.facts[path] = (info, entitlements)
        if path != self.parent and self.distribution == "development":
            self.attach_profile(path)
        return info, entitlements

    def init_parent(self):
        self.fake_bundle(self.parent, watch.BUNDLE_ID, CFBundleSupportedPlatforms=["iPhoneOS"])

    def add_host(self):
        return self.fake_bundle(self.host, watch.WATCH, CFBundleSupportedPlatforms=["WatchOS"],
                                WKCompanionAppBundleIdentifier=watch.BUNDLE_ID)

    def add_extension(self):
        return self.fake_bundle(
            self.extension, watch.EXTENSION, CFBundleSupportedPlatforms=["WatchOS"],
            NSExtension={"NSExtensionPointIdentifier": watch.WIDGETKIT_POINT},
        )

    def attach_profile(self, path):
        profile = path / "embedded.mobileprovision"
        profile.write_bytes(b"synthetic mock CMS")
        self.profiles[profile] = {
            "TeamIdentifier": [watch.TEAM],
            "Entitlements": self.facts[path][1].copy(),
        }

    def grant_host_attest(self):
        self.facts[self.host][1][watch.APP_ATTEST] = self.realm
        if self.distribution == "development":
            self.profiles[self.host / "embedded.mobileprovision"]["Entitlements"][watch.APP_ATTEST] = ["development", "production"]

    def grant_moments_markers(self):
        self.facts[self.host][0].update({
            watch.MOMENTS_CAPABILITY: watch.MOMENTS_ROLE, watch.MOMENTS_ATTEST_INFO: self.realm,
        })

    def read_signature(self, path, *, signing_requirement):
        info, grants = self.facts[path]
        self.assertIn("anchor apple generic", signing_requirement)
        self.assertIn(f'leaf[subject.OU] = "{watch.TEAM}"', signing_requirement)
        expected = {self.parent: watch.BUNDLE_ID, self.host: watch.WATCH, self.extension: watch.EXTENSION}
        self.assertIn(f'identifier "{expected[path]}"', signing_requirement)
        self.steps.append(path.name)
        return info, grants

    def read_cms(self, args, **opts):
        self.assertEqual(args[:4], ["/usr/bin/security", "cms", "-D", "-i"])
        return subprocess.CompletedProcess(args, 0, stdout=plistlib.dumps(self.profiles[args[-1]]))

    def read(self, **overrides):
        args = {
            "source_sha": SOURCE, "expected_source_sha": SOURCE, "signed_build": BUILD,
            "distribution": self.distribution, "signed_parent_tree_sha256": watch.signed_tree_sha256(self.parent),
        }
        args.update(overrides)
        return watch.read_signed_watch_release(self.parent, **args)

    def test_widget_requires_physical_host_static_entitlement_in_export_and_not_phone_or_extension(self):
        self.facts[self.parent][1][watch.APP_ATTEST] = self.realm
        self.facts[self.extension][1][watch.APP_ATTEST] = self.realm
        self.assertEqual(self.read(), {})
        self.grant_host_attest()
        self.facts[self.extension][1].pop(watch.APP_ATTEST)
        result = self.read()
        self.assertEqual(set(result), {"watch_widget_host", "watch_smart_stack_extension"})
        host, ext = result["watch_widget_host"], result["watch_smart_stack_extension"]
        self.assertEqual(host["app_attest_environment_entitlement"], "development")
        self.assertEqual(host["apns_environment"], "sandbox")
        self.assertIn("signed_provisioning_profile_sha256", host)
        self.assertEqual(ext["host_signed_executable_sha256"], host["signed_executable_sha256"])
        self.assertNotEqual(ext["signed_executable_sha256"], host["signed_executable_sha256"])
        self.assertNotIn("app_attest_environment_entitlement", ext)
        self.assertNotIn("embedded.mobileprovision", repr(result))
        self.assertEqual(ext["policy_widget_kind"], "DJConnectComplication")

    def test_native_moments_marker_is_independent_of_uninstalled_widget(self):
        self.grant_host_attest()
        self.facts[self.host][0][watch.MOMENTS_CAPABILITY] = watch.MOMENTS_ROLE
        self.assertNotIn("watch_moment_alert_host", self.read())
        self.facts[self.host][0][watch.MOMENTS_ATTEST_INFO] = "production"
        self.assertNotIn("watch_moment_alert_host", self.read())
        self.grant_moments_markers()
        self.extension.rename(self.host / "DisabledExtension")
        (self.host / "PlugIns").rmdir()
        result = self.read()
        self.assertEqual(set(result), {"watch_moment_alert_host"})
        self.assertEqual(result["watch_moment_alert_host"]["signed_capability"], watch.MOMENTS_ROLE)

    def test_rejects_mixed_realm_wrong_build_bundle_identity_and_wrong_extension_point(self):
        self.grant_host_attest()
        failures = [
            (self.facts[self.host][0], "CFBundleVersion", "99"),
            (self.facts[self.extension][0], "CFBundleIdentifier", "other.extension"),
            (self.facts[self.host][1], "com.apple.developer.team-identifier", "WRONGTEAM"),
            (self.facts[self.host][1], watch.APP_ATTEST, "production"),
            (self.facts[self.extension][1], "application-identifier", watch.TEAM + ".different.extension"),
            (self.facts[self.extension][1], watch.APNS, "production"),
            (self.facts[self.extension][0], "NSExtension", {"NSExtensionPointIdentifier": "other"}),
            (self.facts[self.host][0], "WKCompanionAppBundleIdentifier", "other"),
        ]
        for data, key, wrong in failures:
            with self.subTest(key=key):
                original = data[key]
                data[key] = wrong
                with self.assertRaises(watch.InvalidWatchRelease):
                    self.read()
                data[key] = original

    def test_claimed_entitlement_not_accepted_without_development_profile_permission(self):
        self.grant_host_attest()
        profile = self.profiles[self.host / "embedded.mobileprovision"]["Entitlements"]
        profile[watch.APP_ATTEST] = "production"
        with self.assertRaises(watch.InvalidWatchRelease):
            self.read()
        (self.host / "embedded.mobileprovision").unlink()
        with self.assertRaises(watch.InvalidWatchRelease):
            self.read()

    def test_testflight_realm_without_embedded_profile_is_distinct(self):
        self.distribution = "testflight"
        self.realm = "production"
        for path in (self.host, self.extension):
            (path / "embedded.mobileprovision").unlink()
        self.init_parent()
        self.add_host()
        self.add_extension()
        self.grant_host_attest()
        self.grant_moments_markers()
        result = self.read()
        self.assertEqual(set(result), {"watch_widget_host", "watch_smart_stack_extension", "watch_moment_alert_host"})
        self.assertEqual(result["watch_moment_alert_host"]["apns_environment"], "production")
        self.assertEqual(result["watch_widget_host"]["app_attest_environment_entitlement"], "production")
        self.assertNotIn("signed_provisioning_profile_sha256", result["watch_widget_host"])

    def test_rejects_wrong_source_wrong_tree_and_race_after_verification(self):
        self.grant_host_attest()
        with self.assertRaises(watch.InvalidWatchRelease):
            self.read(expected_source_sha="2" * 40)
        with self.assertRaises(watch.InvalidWatchRelease):
            self.read(signed_parent_tree_sha256="2" * 64)
        real_read = self.read_signature

        def moved(path, *, signing_requirement):
            result = real_read(path, signing_requirement=signing_requirement)
            if path == self.extension:
                (self.host / "Fixture").write_bytes(b"mutated while reading child")
            return result

        with patch.object(watch, "read_signed_host", side_effect=moved), self.assertRaises(watch.InvalidWatchRelease):
            self.read()

    def test_absent_watch_is_not_a_release_role(self):
        (self.parent / "Watch").rename(self.parent / "DisabledWatch")
        self.assertEqual(self.read(), {})


if __name__ == "__main__":
    unittest.main()
