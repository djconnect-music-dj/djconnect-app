import contextlib
import io
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import validate_native_mac_widget as validator


class NativeWidgetPushEvidenceTests(unittest.TestCase):
    def test_mobile_evidence_is_absent_when_signed_environment_is_missing_or_differs(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "DJConnect.app"
            widget = app / "PlugIns/DJConnectWidget.appex"
            widget.mkdir(parents=True)
            identifier = "dev.djconnect.ios"
            info = {
                "CFBundleIdentifier": identifier,
                "CFBundleVersion": "40506",
                "CFBundleURLTypes": [{"CFBundleURLSchemes": ["djconnect"]}],
            }
            (app / "Info.plist").write_bytes(plistlib.dumps(info))
            (widget / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": identifier + ".track-insight-widget",
                "CFBundleVersion": "40506",
                "CFBundleSupportedPlatforms": ["iPhoneOS"],
                "NSExtension": {"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"},
            }))
            rights = {
                "com.apple.developer.team-identifier": "ABCDE12345",
                "com.apple.security.application-groups": ["group.dev.djconnect"],
            }
            parent = rights | {"aps-environment": "development"}
            for child in (rights, rights | {"aps-environment": "production"}):
                with (
                    self.subTest(child=child),
                    patch.object(validator, "entitlements", side_effect=[child, parent]),
                    patch.object(validator.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)),
                    contextlib.redirect_stdout(io.StringIO()) as evidence,
                    contextlib.redirect_stderr(io.StringIO()) as checks,
                ):
                    self.assertFalse(validator.validate(app, mobile=True, emit_evidence=True))
                    self.assertEqual(evidence.getvalue(), "")
                    self.assertIn("FAIL: widget has APNs entitlement matching parent", checks.getvalue())

    def test_watch_and_stack_require_same_signed_environment_and_build(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "DJConnect.app"
            watch = app / "Watch/DJConnectWatch.app"
            widget = watch / "PlugIns/DJConnectComplications.appex"
            widget.mkdir(parents=True)
            selected = {
                "CFBundleVersion": "40569",
                "DJConnectInternalAPNSEnvironment": "production",
            }
            for bundle, identifier in ((watch, "dev.djconnect.ios.watch"),
                                       (widget, "dev.djconnect.ios.watch.complications")):
                (bundle / "Info.plist").write_bytes(plistlib.dumps(selected | {"CFBundleIdentifier": identifier}))
            rights = {"com.apple.developer.team-identifier": "ABCDE12345", "aps-environment": "production"}
            with patch.object(validator.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)):
                with patch.object(validator, "entitlements", return_value=rights):
                    validator.validate_watch_pair(app, selected, "production", "ABCDE12345")
                with patch.object(validator, "entitlements", side_effect=[rights, rights | {"aps-environment": "development"}]):
                    with self.assertRaisesRegex(ValueError, "Watch APNs"):
                        validator.validate_watch_pair(app, selected, "production", "ABCDE12345")

    def test_artifact_has_one_environment_across_all_four_mobile_bundle_roles(self):
        for environment, wire_value in (("development", "sandbox"), ("production", "production")):
            with self.subTest(environment=environment), tempfile.TemporaryDirectory() as directory:
                app = Path(directory) / "DJConnect.app"
                widget = app / "PlugIns/DJConnectWidget.appex"
                watch = app / "Watch/DJConnectWatch.app"
                stack = watch / "PlugIns/DJConnectComplications.appex"
                widget.mkdir(parents=True)
                stack.mkdir(parents=True)
                bundle_info = {
                    "CFBundleVersion": "40585",
                    "CFBundleExecutable": "DJConnect",
                    "DJConnectInternalAPNSEnvironment": environment,
                }
                records = [
                    (app, {"CFBundleIdentifier": "dev.djconnect.ios",
                           "CFBundleURLTypes": [{"CFBundleURLSchemes": ["djconnect"]}]}),
                    (widget, {"CFBundleIdentifier": "dev.djconnect.ios.track-insight-widget",
                              "CFBundleSupportedPlatforms": ["iPhoneOS"],
                              "NSExtension": {"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"}}),
                    (watch, {"CFBundleIdentifier": "dev.djconnect.ios.watch"}),
                    (stack, {"CFBundleIdentifier": "dev.djconnect.ios.watch.complications"}),
                ]
                for bundle, metadata in records:
                    (bundle / "Info.plist").write_bytes(plistlib.dumps(bundle_info | metadata))
                    (bundle / "DJConnect").write_bytes(b"fixture executable only")
                rights = {
                    "com.apple.developer.team-identifier": "ABCDE12345",
                    "com.apple.security.application-groups": ["group.dev.djconnect"],
                    "aps-environment": environment,
                }
                with patch.object(validator.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)):
                    with (
                        patch.object(validator, "entitlements", return_value=rights),
                        contextlib.redirect_stdout(io.StringIO()) as evidence,
                        contextlib.redirect_stderr(io.StringIO()),
                    ):
                        self.assertTrue(validator.validate(app, mobile=True, emit_evidence=True, require_watch=True))
                        self.assertIn(f'"apns_environment": "{wire_value}"', evidence.getvalue())
                    for bundle, metadata in records:
                        with self.subTest(bundle=metadata["CFBundleIdentifier"]):
                            opposite = "development" if environment == "production" else "production"
                            with (
                                patch.object(validator, "entitlements", side_effect=lambda path:
                                             rights | {"aps-environment": opposite} if path == bundle else rights),
                                contextlib.redirect_stdout(io.StringIO()) as evidence,
                                contextlib.redirect_stderr(io.StringIO()),
                            ):
                                if bundle in (watch, stack):
                                    with self.assertRaisesRegex(ValueError, "Watch APNs"):
                                        validator.validate(app, mobile=True, emit_evidence=True, require_watch=True)
                                else:
                                    self.assertFalse(validator.validate(app, mobile=True, emit_evidence=True, require_watch=True))
                                self.assertEqual(evidence.getvalue(), "")
