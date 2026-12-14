"""Exercise packaging independently of release numbers or a particular device."""
import hashlib
import io
import plistlib
import unittest
from zipfile import ZipFile, ZipInfo

from apple_push_package import verify_push_package


def mobile(build):
    files = {}
    version = "8.12.3"

    def bundle(path, identifier, binary, **values):
        watch = path.startswith("Watch/")
        info = dict(CFBundleIdentifier=identifier, CFBundleVersion=build,
                    CFBundleShortVersionString=version, CFBundleExecutable="Test",
                    CFBundleSupportedPlatforms=["WatchOS" if watch else "iPhoneOS"],
                    UIDeviceFamily=[4] if watch else [1, 2],
                    DJConnectInternalAPNSEnvironment="development", **values)
        files[path + "Info.plist"] = plistlib.dumps(info)
        files[path + "Test"] = binary

    registration = b"push/channel-status ask_dj_message AppAttest"
    alerts = b"ask_dj_response dj_moment_published"
    host = alerts + b" ActivityKit"
    bundle("", "dev.djconnect.ios", host, NSSupportsLiveActivities=True,
           UIBackgroundModes=["remote-notification"],
           DJConnectOrdinaryActivityKitUpdateScope="neutral_existing_activity_v1",
           DJConnectOrdinaryActivityPlaybackUpdateScope="private_existing_activity_playback_v1")
    extension = {"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"}
    bundle("PlugIns/DJConnectWidget.appex/", "dev.djconnect.ios.track-insight-widget",
           b"WidgetPushHandler PushToken ActivityKit LiveActivity", NSExtension=extension)
    bundle("Watch/DJConnect.app/", "dev.djconnect.ios.watch",
           registration + alerts + b"watch_moment_app_attest_v1",
           WKCompanionAppBundleIdentifier="dev.djconnect.ios")
    bundle("Watch/DJConnect.app/PlugIns/DJConnectComplications.appex/",
           "dev.djconnect.ios.watch.complications",
           b"watch_smart_stack accessoryRectangular WidgetPushHandler PushToken",
           NSExtension=extension)
    files["Frameworks/DJConnectCore.framework/DJConnectCore"] = registration
    files["Frameworks/DJConnectUI.framework/DJConnectUI"] = alerts
    return files, version, hashlib.sha256(host).hexdigest()


def verify(files, version, build, digest):
    stream = io.BytesIO()
    with ZipFile(stream, "w") as archive:
        for path, data in files.items():
            member = ZipInfo("DJConnect.app/" + path)
            member.external_attr = 0o100755 << 16
            archive.writestr(member, data)
    verify_push_package(stream, "ios", version, build, digest)


class PackageTest(unittest.TestCase):
    def test_build_numbers(self):
        for build in ("120", "712345"):
            files, version, digest = mobile(build)
            verify(files, version, build, digest)

    def test_partial_package(self):
        files, version, digest = mobile("120")
        for path in files:
            with self.subTest(path=path), self.assertRaises((KeyError, ValueError)):
                verify({k:v for k,v in files.items() if k != path}, version, "120", digest)

    def test_missing_channel(self):
        files, version, digest = mobile("120")
        for token in (b"ask_dj_response", b"dj_moment_published", b"push/channel-status",
                      b"WidgetPushHandler", b"watch_smart_stack", b"LiveActivity", b"AppAttest"):
            with self.subTest(token=token), self.assertRaises(ValueError):
                verify({k:v.replace(token, b"") for k,v in files.items()}, version, "120", digest)

    def test_wrong_role(self):
        for key, value in (("CFBundleVersion", "119"), ("UIDeviceFamily", [1]),
                           ("UIBackgroundModes", []), ("NSSupportsLiveActivities", False),
                           ("DJConnectInternalAPNSEnvironment", "production")):
            files, version, digest = mobile("120")
            host = plistlib.loads(files["Info.plist"])
            host[key] = value
            files["Info.plist"] = plistlib.dumps(host)
            with self.subTest(key=key), self.assertRaises(ValueError):
                verify(files, version, "120", digest)


if __name__ == "__main__":
    unittest.main()
