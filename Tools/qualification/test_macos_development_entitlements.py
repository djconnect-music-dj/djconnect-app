import datetime
import hashlib
import plistlib
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
from macos_development_entitlements import APP_ATTEST, MAC_APP_ATTEST_OPT_IN, MAC_APP_ID, signing_entitlements


class MacDevelopmentEntitlementsTests(unittest.TestCase):
    def test_profile_must_cover_identity_both_hosts_app_and_development_apns(self):
        team = "ABCDE12345"
        now = datetime.datetime(2026, 11, 3)
        key = "com.apple.developer.aps-environment"
        certificate = b"fixture"
        identity = hashlib.sha1(certificate).hexdigest()
        devices = ["mini", "book"]
        for bundle in ("dev.djconnect.mac", "dev.djconnect.mac.track-insight-widget"):
            identifier = f"{team}.{bundle}"
            granted = {
                "com.apple.developer.team-identifier": team,
                "com.apple.application-identifier": identifier,
                key: "development",
            }
            profile = {
                "Entitlements": granted, "TeamIdentifier": [team],
                "ExpirationDate": now + datetime.timedelta(days=1), "Platform": ["OSX"],
                "ProvisionedDevices": devices, "DeveloperCertificates": [certificate],
            }
            required = {MAC_APP_ATTEST_OPT_IN: ["CDhash"]} if bundle == MAC_APP_ID else {}
            granted.update(required)
            signed = signing_entitlements(profile, {key: "development", **required}, bundle, identity, devices, now)
            self.assertEqual(signed[key], "development")
            self.assertEqual(signed["com.apple.application-identifier"], identifier)
            entitlements_path = {
                "dev.djconnect.mac": "DJConnectMac/DJConnectMac.entitlements",
                "dev.djconnect.mac.track-insight-widget": "DJConnectTrackInsightWidgets/DJConnectTrackInsightWidgetsMac.entitlements",
            }[bundle]
            template_path = Path(__file__).resolve().parents[2] / "Apps" / entitlements_path
            requested = plistlib.loads(template_path.read_bytes())
            self.assertEqual(requested[key], "$(DJCONNECT_APNS_SIGNING_ENVIRONMENT)")
            group = "com.apple.security.application-groups"
            granted[group] = requested.get(group, [])
            signed_template = signing_entitlements(profile, requested, bundle, identity, devices, now)
            self.assertEqual(signed_template[key], "development")
            for rejected in ("production", "$(UNRELATED_APNS_SETTING)"):
                with self.subTest(bundle=bundle, environment=rejected), self.assertRaises(ValueError):
                    signing_entitlements(profile, requested | {key: rejected}, bundle, identity, devices, now)
            for override in (
                {"Entitlements": granted | {key: "production"}},
                {"Entitlements": granted | {"com.apple.application-identifier": f"{team}.*"}},
                {"ProvisionedDevices": ["mini"]},
                {"ExpirationDate": now},
                {"DeveloperCertificates": [b"different"]},
            ):
                with self.subTest(bundle=bundle, override=override), self.assertRaises(ValueError):
                    signing_entitlements(profile | override, {key: "development", **required}, bundle, identity, devices, now)

    def test_only_exact_host_profile_can_grant_development_app_attest(self):
        team = "ABCDE12345"
        now = datetime.datetime(2026, 11, 3)
        aps = "com.apple.developer.aps-environment"
        certificate = b"fixture"
        identity = hashlib.sha1(certificate).hexdigest()
        devices = ["mini", "book"]

        def result(bundle, grant, requested=None, *, opt_in=("CDhash",)):
            entitlements = {
                "com.apple.developer.team-identifier": team,
                "com.apple.application-identifier": f"{team}.{bundle}",
                aps: "development",
            }
            if grant is not None:
                entitlements[APP_ATTEST] = grant
            if bundle == MAC_APP_ID and opt_in is not None:
                entitlements[MAC_APP_ATTEST_OPT_IN] = list(opt_in)
            profile = {
                "Entitlements": entitlements, "TeamIdentifier": [team],
                "ExpirationDate": now + datetime.timedelta(days=1), "Platform": ["OSX"],
                "ProvisionedDevices": devices, "DeveloperCertificates": [certificate],
            }
            signed_request = {aps: "development"}
            if bundle == MAC_APP_ID:
                signed_request[MAC_APP_ATTEST_OPT_IN] = ["CDhash"]
            return signing_entitlements(profile, signed_request | (requested or {}),
                                        bundle, identity, devices, now)

        for grant in ("development", ["development"], ["production", "development"]):
            with self.subTest(grant=grant):
                self.assertEqual(result(MAC_APP_ID, grant)[APP_ATTEST], "development")
        for grant in (None, "production", ["production"], ["development", "*"], ["development", {}]):
            with self.subTest(grant=grant):
                signed = result(MAC_APP_ID, grant)
                self.assertNotIn(APP_ATTEST, signed)
                self.assertEqual(signed[aps], "development")
        self.assertEqual(result(MAC_APP_ID, None)[MAC_APP_ATTEST_OPT_IN], ["CDhash"])
        for opt_in in (None, (), ("*",), ("CDhash", "*")):
            with self.subTest(opt_in=opt_in), self.assertRaises(ValueError):
                result(MAC_APP_ID, None, opt_in=opt_in)
        widget = f"{MAC_APP_ID}.track-insight-widget"
        self.assertNotIn(APP_ATTEST, result(widget, "development"))
        self.assertNotIn(MAC_APP_ATTEST_OPT_IN, result(widget, "development"))
        with self.assertRaises(ValueError):
            result(widget, None, {MAC_APP_ATTEST_OPT_IN: ["CDhash"]})
        with self.assertRaises(ValueError):
            result(MAC_APP_ID, None, {APP_ATTEST: "development"})
