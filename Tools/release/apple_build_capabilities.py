#!/usr/bin/env python3
"""Check DJConnect's declared, built, and actually signed Apple capabilities."""

import argparse
import json
from pathlib import Path
import plistlib
import subprocess
import sys

IOS = "dev.djconnect.ios"
MAC = "dev.djconnect.mac"
WATCH = IOS + ".watch"
WATCH_WIDGET = WATCH + ".complications"
IOS_WIDGET = IOS + ".track-insight-widget"
MAC_WIDGET = MAC + ".track-insight-widget"
TARGETS = {
    "DJConnectIOS": IOS,
    "DJConnectMac": MAC,
    "DJConnectWatch": WATCH,
    "DJConnectWatchComplications": WATCH_WIDGET,
    "DJConnectTrackInsightWidgetsIOS": IOS_WIDGET,
    "DJConnectTrackInsightWidgetsMac": MAC_WIDGET,
}
WIDGETS = {IOS_WIDGET, MAC_WIDGET, WATCH_WIDGET}
MAC_ROLES = {MAC, MAC_WIDGET}
APP_GROUP = "group.dev.djconnect"
PUSH_SETTING = "$(DJCONNECT_APNS_SIGNING_ENVIRONMENT)"
PUSH_METADATA = "DJConnectInternalAPNSEnvironment"
ATTEST = "com.apple.developer.devicecheck.appattest-environment"
MAC_ATTEST = "com.apple.developer.devicecheck.app-attest-opt-in"
TEAM = "com.apple.developer.team-identifier"
SPEECH_PURPOSES = (
    "NSMicrophoneUsageDescription",
    "NSSpeechRecognitionUsageDescription",
    "NSLocalNetworkUsageDescription",
)


def require(condition, role, capability):
    if not condition:
        raise ValueError(f"{role}: expected {capability}")


def validate_info(role, info, *, source=False, environment=None):
    if not source:
        require(info.get("CFBundleIdentifier") == role, role, "exact bundle identifier")
        platform = "MacOSX" if role in MAC_ROLES else "WatchOS" if role in {WATCH, WATCH_WIDGET} else "iPhoneOS"
        require(info.get("CFBundleSupportedPlatforms") == [platform], role, "expected device platform")
        if platform != "MacOSX":
            family = [4] if platform == "WatchOS" else [1, 2]
            require(sorted(info.get("UIDeviceFamily", [])) == family, role, "expected device families")
    if role in WIDGETS:
        require(info.get("NSExtension", {}).get("NSExtensionPointIdentifier")
                == "com.apple.widgetkit-extension", role, "WidgetKit extension point")
    else:
        keys = SPEECH_PURPOSES + (("NSCameraUsageDescription",) if role == IOS else ())
        for key in keys:
            value = info.get(key)
            require(isinstance(value, str) and value.strip() and "$(" not in value, role, key)
        require(info.get("NSAppTransportSecurity", {}).get("NSAllowsLocalNetworking") is True,
                role, "local-network transport")
    if role in (IOS, MAC):
        schemes = [scheme for item in info.get("CFBundleURLTypes", [])
                   for scheme in item.get("CFBundleURLSchemes", [])]
        require("djconnect" in schemes, role, "DJConnect URL scheme")
        services = info.get("NSBonjourServices", [])
        required = {"_home-assistant._tcp.", "_googlecast._tcp"}
        if role == IOS:
            required.add("_8EA92910._googlecast._tcp")
        require(required <= set(services), role, "Home Assistant and Cast Bonjour declarations")
    if role == IOS:
        require("remote-notification" in info.get("UIBackgroundModes", []),
                role, "remote notification background mode")
        require(info.get("NSSupportsLiveActivities") is True, role, "Live Activities")
        require(info.get("DJConnectOrdinaryActivityKitUpdateScope") == "neutral_existing_activity_v1"
                and info.get("DJConnectOrdinaryActivityPlaybackUpdateScope") == "private_existing_activity_playback_v1",
                role, "supported Live Activity update scopes")
    if role == MAC:
        require(info.get("DJConnectMacNativeAttestationProfile") == "macos_project_release_v1",
                role, "macOS attestation profile declaration")
    if role in (IOS, MAC):
        require(info.get("DJConnectTrustedPairingIssuerBaseURL") == "https://api.djconnect.dev",
                role, "trusted pairing issuer")
    if role == WATCH:
        require(info.get("WKApplication") is True and info.get("WKCompanionAppBundleIdentifier") == IOS,
                role, "Watch application and exact iPhone companion")
        require("DJConnectSessionLiveActivityAttributes" in info.get("WKSupportsLiveActivityLaunchAttributeTypes", []),
                role, "Watch Live Activity handoff")
    if source and role != MAC:
        require(info.get(PUSH_METADATA) == PUSH_SETTING, role, "build-resolved push environment")
    if not source and role != MAC:
        require(info.get(PUSH_METADATA) in {"development", "production"}, role, "built push environment")
        if environment is not None:
            require(info.get(PUSH_METADATA) == environment, role, f"sealed {environment} push environment")


def push_key(role):
    return "com.apple.developer.aps-environment" if role in MAC_ROLES else "aps-environment"


def validate_rights(role, rights, *, source=False, environment=None, watch_attest=False, public_mac=False):
    require(APP_GROUP in rights.get("com.apple.security.application-groups", []), role, "shared App Group")
    push = rights.get(push_key(role))
    if source:
        require(push == PUSH_SETTING, role, "build-resolved push entitlement")
    elif not public_mac:
        require(environment in {"development", "production"} and push == environment,
                role, f"signed {environment} push entitlement")
    elif push is not None:
        require(push in {"development", "production"}, role, "valid signed push environment")
    if role == IOS or (role == WATCH and watch_attest):
        require(rights.get(ATTEST) == (PUSH_SETTING if source else environment),
                role, "App Attest for the push environment")
    if role not in MAC_ROLES:
        return
    for key in ("com.apple.security.app-sandbox", "com.apple.security.network.client"):
        require(rights.get(key) is True, role, key)
    if role == MAC_WIDGET:
        for key in ("com.apple.security.network.server", "com.apple.security.device.audio-input"):
            require(rights.get(key, False) is False, role, f"no {key} in the widget")
        return
    for key in ("com.apple.security.network.server", "com.apple.security.device.audio-input",
                "com.apple.security.files.user-selected.read-write"):
        require(rights.get(key) is True, role, key)
    require(rights.get(MAC_ATTEST) == ["CDhash"], role, "Mac host App Attest CDhash opt-in")


def read_plist(path):
    with path.open("rb") as file:
        return plistlib.load(file)


def source_plist(root, name, role):
    path = (root / name).resolve(strict=True)
    require(path.is_relative_to(root) and path.is_file(), role, "repository-local capability plist")
    return read_plist(path)


def validate_project(root, project):
    objects = project["objects"]
    targets = {obj["name"]: obj for obj in objects.values()
               if obj.get("isa") == "PBXNativeTarget" and obj["name"] in TARGETS}
    require(targets.keys() == TARGETS.keys(), "Xcode project", "all six shipping targets")
    for name, role in TARGETS.items():
        configs = objects[targets[name]["buildConfigurationList"]]["buildConfigurations"]
        require({objects[ref]["name"] for ref in configs} == {"Debug", "Release"}, role, "Debug and Release")
        for ref in configs:
            settings = objects[ref]["buildSettings"]
            require(settings.get("PRODUCT_BUNDLE_IDENTIFIER") == role, role, "exact Xcode bundle identifier")
            require(not any(key.startswith(("CODE_SIGN_ENTITLEMENTS[", "INFOPLIST_FILE[", "PRODUCT_BUNDLE_IDENTIFIER["))
                            for key in settings), role, "one capability declaration per configuration")
            validate_info(role, source_plist(root, settings["INFOPLIST_FILE"], role), source=True)
            validate_rights(role, source_plist(root, settings["CODE_SIGN_ENTITLEMENTS"], role), source=True)


def signed_entitlements(bundle):
    result = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", ":-", str(bundle)],
                            capture_output=True, check=True)
    data = result.stdout + result.stderr
    start, end = data.find(b"<?xml"), data.find(b"</plist>")
    require(0 <= start < end, bundle.name, "readable signed entitlements")
    return plistlib.loads(data[start:end + len(b"</plist>")])


def validate_product(app, platform, *, signed, environment, watch, watch_attest, public_mac):
    mobile = platform == "ios"
    require(not watch or mobile, "Apple product", "Watch embedded only in the iPhone host")
    require(not watch_attest or watch and signed, "Apple product", "a signed Watch for App Attest")
    require(not public_mac or signed and not mobile and environment is None,
            "Apple product", "public macOS signing mode")
    require(not signed or public_mac or environment is not None,
            "Apple product", "explicit push environment for internal signing and TestFlight")
    host = IOS if mobile else MAC
    root = app if mobile else app / "Contents"
    widget = root / "PlugIns/DJConnectWidget.appex"
    require(list((root / "PlugIns").glob("*.appex")) == [widget], host, "exactly the expected embedded widget")
    bundles = {host: app, host + ".track-insight-widget": widget}
    watch_apps = list((app / "Watch").glob("*.app"))
    if watch:
        require(len(watch_apps) == 1, host, "exactly one embedded Watch app")
        watch_app = watch_apps[0]
        stack = watch_app / "PlugIns/DJConnectComplications.appex"
        require(list((watch_app / "PlugIns").glob("*.appex")) == [stack], WATCH, "exactly the expected Smart Stack extension")
        bundles.update({WATCH: watch_app, WATCH_WIDGET: stack})
    else:
        require(not watch_apps, host, "no unapproved embedded Watch app")

    rights_by_role = {}
    for role, bundle in bundles.items():
        info = read_plist((bundle / "Contents" if not mobile else bundle) / "Info.plist")
        validate_info(role, info, environment=environment)
        if signed:
            subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(bundle)],
                           capture_output=True, check=True)
            rights = signed_entitlements(bundle)
            validate_rights(role, rights, environment=environment, watch_attest=watch_attest, public_mac=public_mac)
            rights_by_role[role] = rights
    if signed:
        team = rights_by_role[host].get(TEAM)
        require(bool(team) and all(rights.get(TEAM) == team for rights in rights_by_role.values()),
                host, "one signing team across the app and extensions")
    if public_mac:
        require(rights_by_role[MAC].get(push_key(MAC)) == rights_by_role[MAC_WIDGET].get(push_key(MAC_WIDGET)),
                host, "consistent public Mac push grants on host and widget")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="mode", required=True)
    source = modes.add_parser("source")
    source.add_argument("--root", type=Path, default=Path.cwd())
    product = modes.add_parser("product")
    product.add_argument("app", type=Path)
    product.add_argument("--platform", required=True, choices=("ios", "macos"))
    product.add_argument("--signed", action="store_true")
    product.add_argument("--environment", choices=("development", "production"))
    product.add_argument("--watch", action="store_true")
    product.add_argument("--watch-attest", action="store_true")
    product.add_argument("--public-mac", action="store_true")
    args = parser.parse_args()
    try:
        if args.mode == "source":
            root = args.root.resolve(strict=True)
            result = subprocess.run(
                ["/usr/bin/plutil", "-convert", "json", "-o", "-", str(root / "DJConnectApp.xcodeproj/project.pbxproj")],
                capture_output=True, check=True)
            validate_project(root, json.loads(result.stdout))
        else:
            validate_product(args.app, args.platform, signed=args.signed, environment=args.environment,
                             watch=args.watch, watch_attest=args.watch_attest, public_mac=args.public_mac)
    except (OSError, ValueError, KeyError, TypeError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        print(f"Apple capability validation failed: {error}", file=sys.stderr)
        return 1
    print(f"Apple capability validation passed ({args.mode})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
