"""Check the exact internal ZIPs before publishing evidence. No signing authority."""
import hashlib
import plistlib
import re
import stat
from zipfile import ZipFile

IOS = "dev.djconnect.ios"
MAC = "dev.djconnect.mac"
WATCH = IOS + ".watch"
WIDGET = ".track-insight-widget"
EXTENSION = "com.apple.widgetkit-extension"


def require(condition, label):
    if not condition:
        raise ValueError(f"Incomplete Apple push package: {label}")


def verify_push_package(archive, platform, version, build, host_digest):
    """Check packaging and linked components, not runtime capability or trust."""
    require(platform in ("ios", "macos"), "platform")
    mac = platform == "macos"
    root = "DJConnect.app/" + ("Contents/" if mac else "")
    host = MAC if mac else IOS
    os_name = "MacOSX" if mac else "iPhoneOS"
    bundles = {
        root: (host, os_name),
        root + "PlugIns/DJConnectWidget.appex/" + ("Contents/" if mac else ""):
            (host + WIDGET, os_name),
    }
    if not mac:
        watch = root + "Watch/DJConnect.app/"
        bundles[watch] = (WATCH, "WatchOS")
        bundles[watch + "PlugIns/DJConnectComplications.appex/"] = (
            WATCH + ".complications", "WatchOS")

    with ZipFile(archive) as package:
        names = package.namelist()
        require(len(names) == len(set(names)), "duplicate ZIP member")
        expected = {directory + "Info.plist" for directory in bundles}
        actual = {name for name in names if re.search(
            r"\.(?:app|appex)/(?:Contents/)?Info\.plist$", name) and not name.startswith("__MACOSX/")}
        require(actual == expected, "host, widget, Watch and complication layout" if not mac
                else "Mac host and widget layout")

        def read(name, limit):
            member = package.getinfo(name)
            mode = member.external_attr >> 16
            require(stat.S_ISREG(mode) and 0 < member.file_size <= limit, name)
            return package.read(member)

        def executable(name, markers):
            data = read(name, 268435456)
            for marker in markers:
                require(marker.encode("ascii") in data, f"{name} missing {marker}")
            return hashlib.sha256(data).hexdigest()

        alerts = ("ask_dj_response", "dj_moment_published")
        registration = ("push/channel-status", "ask_dj_message", "AppAttest")
        widgets = ("WidgetPushHandler", "PushToken")
        for directory, (bundle_id, system) in bundles.items():
            info = plistlib.loads(read(directory + "Info.plist", 131072))
            require(info.get("CFBundleIdentifier") == bundle_id
                    and info.get("CFBundleShortVersionString") == version
                    and info.get("CFBundleVersion") == build
                    and info.get("CFBundleSupportedPlatforms") == [system], bundle_id)
            name = info.get("CFBundleExecutable")
            require(isinstance(name, str) and re.fullmatch(r"[a-zA-Z0-9_-]+", name), bundle_id)
            binary = directory + ("MacOS/" if mac else "") + name
            if system != "MacOSX":
                families = [4] if system == "WatchOS" else [1, 2]
                require(sorted(info.get("UIDeviceFamily", [])) == families, bundle_id)
            if bundle_id != MAC:
                require(info.get("DJConnectInternalAPNSEnvironment") == "development",
                        bundle_id + " internal APNs")
            if bundle_id == host:
                if mac:
                    require(info.get("DJConnectMacNativeAttestationProfile")
                            == "macos_project_release_v1", "Mac attestation profile")
                else:
                    require("remote-notification" in info.get("UIBackgroundModes", [])
                            and info.get("NSSupportsLiveActivities") is True
                            and info.get("DJConnectOrdinaryActivityKitUpdateScope")
                            == "neutral_existing_activity_v1"
                            and info.get("DJConnectOrdinaryActivityPlaybackUpdateScope")
                            == "private_existing_activity_playback_v1", "background activities")
                markers = ("dj_moment_published",) + (() if mac else ("ActivityKit",))
                require(executable(binary, markers) == host_digest, "host executable")
            elif bundle_id == WATCH:
                require(info.get("WKCompanionAppBundleIdentifier") == IOS, "Watch companion")
                executable(binary, alerts + registration + ("watch_moment_app_attest_v1",))
            else:
                require(info.get("NSExtension", {}).get("NSExtensionPointIdentifier")
                        == EXTENSION, bundle_id + " extension")
                extra = ()
                if system == "WatchOS":
                    extra = ("watch_smart_stack", "accessoryRectangular")
                elif system == "iPhoneOS":
                    extra = ("ActivityKit", "LiveActivity")
                executable(binary, widgets + extra)

        for module, markers in (("DJConnectCore", registration), ("DJConnectUI", alerts)):
            directory = root + "Frameworks/" + module + ".framework/"
            executable(directory + ("Versions/A/" if mac else "") + module, markers)
