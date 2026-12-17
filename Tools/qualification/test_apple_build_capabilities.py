"""Regression cases for capability checks at the Apple release boundaries."""

import copy
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Tools/release"))
import apple_build_capabilities as check


def declared_files(target):
    component = target
    entitlement = target
    if target.startswith("DJConnectTrackInsightWidgets"):
        component = "DJConnectTrackInsightWidgets"
        entitlement = target if target.endswith("Mac") else component
    prefix = f"Apps/{component}"
    return f"{prefix}/Info.plist", f"{prefix}/{entitlement}.entitlements"


def fixture_project():
    objects = {}
    for name, role in check.TARGETS.items():
        listing = f"{name}-configurations"
        objects[name] = {"isa": "PBXNativeTarget", "name": name, "buildConfigurationList": listing}
        refs = [f"{name}-{configuration}" for configuration in ("Debug", "Release")]
        objects[listing] = {"buildConfigurations": refs}
        info, entitlements = declared_files(name)
        for ref, configuration in zip(refs, ("Debug", "Release")):
            objects[ref] = {"name": configuration, "buildSettings": {
                "PRODUCT_BUNDLE_IDENTIFIER": role, "INFOPLIST_FILE": info, "CODE_SIGN_ENTITLEMENTS": entitlements,
            }}
    return {"objects": objects}


def mobile_product(root):
    paths = {
        check.IOS: root,
        check.IOS_WIDGET: root / "PlugIns/DJConnectWidget.appex",
        check.WATCH: root / "Watch/DJConnect.app",
        check.WATCH_WIDGET: root / "Watch/DJConnect.app/PlugIns/DJConnectComplications.appex",
    }
    rights = {}
    for name, role in check.TARGETS.items():
        if role not in paths:
            continue
        path = paths[role]
        path.mkdir(parents=True, exist_ok=True)
        info_path, entitlement_path = declared_files(name)
        watch = role in (check.WATCH, check.WATCH_WIDGET)
        info = check.read_plist(ROOT / info_path)
        info.update(CFBundleIdentifier=role, CFBundleSupportedPlatforms=["WatchOS" if watch else "iPhoneOS"],
                    UIDeviceFamily=[4] if watch else [1, 2])
        info[check.PUSH_METADATA] = "production"
        (path / "Info.plist").write_bytes(plistlib.dumps(info))
        entitlements = check.read_plist(ROOT / entitlement_path)
        entitlements = {key: "production" if value == check.PUSH_SETTING else value for key, value in entitlements.items()}
        entitlements[check.TEAM] = "TESTTEAM01"
        rights[path] = entitlements
    return paths, rights


class AppleBuildCapabilityTests(unittest.TestCase):
    def test_all_six_current_debug_and_release_declarations(self):
        check.validate_project(ROOT, fixture_project())

    def test_xcode_cannot_wire_the_mac_widget_to_mobile_entitlements(self):
        project = fixture_project()
        settings = project["objects"]["DJConnectTrackInsightWidgetsMac-Release"]["buildSettings"]
        settings["CODE_SIGN_ENTITLEMENTS"] = declared_files("DJConnectTrackInsightWidgetsIOS")[1]
        with self.assertRaisesRegex(ValueError, "push entitlement"):
            check.validate_project(ROOT, project)

    def test_malformed_declared_usage_descriptions_are_rejected(self):
        info_path, _ = declared_files("DJConnectIOS")
        info = check.read_plist(ROOT / info_path)
        for key in ("NSCameraUsageDescription", "NSMicrophoneUsageDescription",
                    "NSSpeechRecognitionUsageDescription", "NSLocalNetworkUsageDescription"):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                check.validate_info(check.IOS, info | {key: "  "}, source=True)
        with self.assertRaisesRegex(ValueError, "background mode"):
            check.validate_info(check.IOS, info | {"UIBackgroundModes": []}, source=True)

    def test_signed_mobile_roles_have_one_coherent_capability_contract(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "DJConnect.app"
            paths, roles = mobile_product(app)
            runner = subprocess.CompletedProcess([], 0)
            for role, key, value, message in (
                (check.IOS, check.ATTEST, "development", "App Attest"),
                (check.IOS_WIDGET, "aps-environment", "development", "production push"),
                (check.WATCH_WIDGET, "com.apple.security.application-groups", ["wrong.group"], "App Group"),
                (check.WATCH, check.TEAM, "OTHERTEAM1", "one signing team"),
            ):
                changed = copy.deepcopy(roles)
                changed[paths[role]][key] = value
                with (self.subTest(role=role), self.assertRaisesRegex(ValueError, message),
                      patch.object(check, "signed_entitlements", side_effect=changed.__getitem__),
                      patch.object(check.subprocess, "run", return_value=runner)):
                    check.validate_product(app, "ios", signed=True, environment="production",
                                           watch=True, watch_attest=False, public_mac=False)
            with (patch.object(check, "signed_entitlements", side_effect=roles.__getitem__),
                  patch.object(check.subprocess, "run", return_value=runner)):
                check.validate_product(app, "ios", signed=True, environment="production",
                                       watch=True, watch_attest=False, public_mac=False)
                with self.assertRaisesRegex(ValueError, "Watch.*App Attest|watch:.*App Attest"):
                    check.validate_product(app, "ios", signed=True, environment="production",
                                           watch=True, watch_attest=True, public_mac=False)

    def test_unsigned_apple_product_checks_embedded_roles_and_does_not_read_signatures(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "DJConnect.app"
            _, _ = mobile_product(app)
            with patch.object(check, "signed_entitlements") as read_rights:
                check.validate_product(app, "ios", signed=False, environment="production",
                                       watch=True, watch_attest=False, public_mac=False)
                with self.assertRaisesRegex(ValueError, "unapproved embedded Watch"):
                    check.validate_product(app, "ios", signed=False, environment="production",
                                           watch=False, watch_attest=False, public_mac=False)
            read_rights.assert_not_called()

    def test_macos_widget_has_own_outgoing_right_and_no_inbound_listener(self):
        _, path = declared_files("DJConnectTrackInsightWidgetsMac")
        rights = check.read_plist(ROOT / path)
        for key, value in (("com.apple.security.network.client", False),
                           ("com.apple.security.network.server", True),
                           ("com.apple.security.app-sandbox", False)):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                check.validate_rights(check.MAC_WIDGET, rights | {key: value}, source=True)
        check.validate_rights(check.MAC_WIDGET, rights, source=True)

    def test_public_mac_without_push_is_distinct_from_internal_mac(self):
        _, path = declared_files("DJConnectTrackInsightWidgetsMac")
        rights = check.read_plist(ROOT / path)
        del rights[check.push_key(check.MAC_WIDGET)]
        check.validate_rights(check.MAC_WIDGET, rights, public_mac=True)
        with self.assertRaisesRegex(ValueError, "signed development push"):
            check.validate_rights(check.MAC_WIDGET, rights, environment="development")
