"""Synthetic signed-iPhone receipt fixtures. No device or signing operations."""

import datetime
import hashlib
import json
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import signed_iphone_host_receipt as receipt
import signed_host_distribution as distribution
import signed_macos_widget_distribution as macos_widget

METADATA = {
    "repository": receipt.REPOSITORY,
    "candidate_sha": "1" * 40,
    "relay_source_sha": "2" * 40,
    "run_id": "18181",
    "run_attempt": "2",
    "manifest_id": "release-apple-internal-4.1.0-40561-iphone-only",
    "artifact_id": "4242",
    "artifact_sha256": "3" * 64,
    "private_path": "/private/synthetic/path",
    "private_serial": "synthetic-physical-serial",
}
INFO = {
    "CFBundleIdentifier": receipt.BUNDLE_ID,
    "CFBundleExecutable": "DJConnect",
    "CFBundleVersion": "40561",
    "CFBundleShortVersionString": "4.1.0",
    "DJConnectInternalAPNSEnvironment": "development",
}
ENTITLEMENTS = {
    "application-identifier": "SYNTH00001." + receipt.BUNDLE_ID,
    "aps-environment": "development",
    receipt.APP_ATTEST: "development",
}


class SignedHostDistributionTests(unittest.TestCase):
    def setUp(self):
        self.metadata = {**METADATA, "distribution": "testflight"}
        self.info = {
            **INFO,
            "CFBundleVersion": "90210",
            "DJConnectInternalAPNSEnvironment": "production",
            "UIDeviceFamily": [1, 2],
            "NSSupportsLiveActivities": True,
        }
        self.entitlements = {
            "application-identifier": f"{distribution.TEAM_ID}.{receipt.BUNDLE_ID}",
            "com.apple.developer.team-identifier": distribution.TEAM_ID,
            "aps-environment": "production",
            receipt.APP_ATTEST: "production",
            "get-task-allow": False,
        }

    def build(self, *, metadata=None, info=None, entitlements=None):
        return distribution.build_receipt(
            metadata or self.metadata, info or self.info,
            entitlements or self.entitlements, "4" * 64, "6" * 64,
        )

    def test_neutral_activity_scope_is_only_derived_from_exact_signed_host_metadata(self):
        key = "DJConnectOrdinaryActivityKitUpdateScope"
        scope = "neutral_existing_activity_v1"
        legacy = self.build()
        self.assertNotIn("activitykit_update_scope", legacy["payload"])
        scoped = self.build(info={**self.info, key: scope})
        self.assertEqual(scoped["payload"]["activitykit_update_scope"], scope)
        self.assertNotEqual(scoped["signed_environment_receipt_sha256"],
                            legacy["signed_environment_receipt_sha256"])
        injected = self.build(metadata={**self.metadata, "activitykit_update_scope": scope})
        self.assertNotIn("activitykit_update_scope", injected["payload"])
        for invalid in ("neutral_existing_activity", "rich", None, True, [], {"scope": scope}):
            with self.subTest(invalid=invalid), self.assertRaises((ValueError, RuntimeError)):
                self.build(info={**self.info, key: invalid})

    def test_private_activity_capability_has_its_own_exact_signed_key(self):
        old = "DJConnectOrdinaryActivityKitUpdateScope"
        new = "DJConnectOrdinaryActivityPlaybackUpdateScope"
        neutral = "neutral_existing_activity_v1"
        private = "private_existing_activity_playback_v1"
        legacy = self.build(info={**self.info, old: neutral})
        self.assertNotIn("activitykit_playback_update_scope", legacy["payload"])
        separately_scoped = self.build(info={**self.info, old: neutral, new: private})
        self.assertEqual(separately_scoped["payload"]["activitykit_update_scope"], neutral)
        self.assertEqual(separately_scoped["payload"]["activitykit_playback_update_scope"], private)
        self.assertNotEqual(separately_scoped["signed_environment_receipt_sha256"],
                            legacy["signed_environment_receipt_sha256"])
        injected = self.build(metadata={**self.metadata, "activitykit_playback_update_scope": private})
        self.assertNotIn("activitykit_playback_update_scope", injected["payload"])
        for invalid in (neutral, private.upper(), None, True, [], {"scope": private}):
            with self.subTest(invalid=invalid), self.assertRaises((ValueError, RuntimeError)):
                self.build(info={**self.info, new: invalid})

    def test_mac_alert_receipt_binds_host_rights_artifact_and_protected_run(self):
        evidence = {
            "schema_version": 1,
            "platform": "MacOSX",
            "apns_environment": "sandbox",
            "host": {"bundle_id": macos_widget.MAC_APP, "build": "40587", "executable_sha256": "a" * 64},
            "widget": {"bundle_id": macos_widget.MAC_WIDGET, "build": "40587", "executable_sha256": "b" * 64},
        }
        metadata = {
            **self.metadata, "manifest_id": METADATA["manifest_id"], "unsigned_artifact_id": "4242",
            "unsigned_artifact_sha256": "d" * 64,
        }
        signed = {
            "com.apple.application-identifier": f"{distribution.TEAM_ID}.{macos_widget.MAC_APP}",
            "com.apple.developer.team-identifier": distribution.TEAM_ID,
            "com.apple.developer.aps-environment": "development",
            macos_widget.APP_ATTEST: "development",
            macos_widget.MAC_APP_ATTEST_OPT_IN: ["CDhash"],
        }
        output = macos_widget.build_alert_receipt(evidence, metadata, "c" * 64, signed)
        self.assertEqual(set(output), {"source", "payload", "signed_environment_receipt_sha256"})
        self.assertEqual(output["source"], {
            "repository": metadata["repository"], "run_id": metadata["run_id"],
            "run_attempt": metadata["run_attempt"], "relay_source_sha": metadata["relay_source_sha"],
            "manifest_id": metadata["manifest_id"], "unsigned_artifact_id": "4242",
            "unsigned_artifact_sha256": "d" * 64,
        })
        self.assertEqual(output["payload"], {
            "kind": "ordinary_mac_alert_signed_distribution_v1", "schema_version": 1,
            "candidate_sha": metadata["candidate_sha"], "signed_artifact_sha256": "c" * 64,
            "signed_executable_sha256": "a" * 64, "signed_bundle_id": macos_widget.MAC_APP,
            "signed_team_id": distribution.TEAM_ID, "signed_bundle_build": "40587",
            "distribution": "development", "apns_environment": "sandbox",
            "aps_environment_entitlement": "development", "app_attest_environment_entitlement": "development",
            "mac_app_attest_opt_in": "CDhash",
        })
        self.assertEqual(output["signed_environment_receipt_sha256"],
                         hashlib.sha256(receipt.canonical(output["payload"])).hexdigest())
        self.assertIsNone(macos_widget.build_alert_receipt(
            evidence, metadata, "c" * 64, {key: value for key, value in signed.items() if key != macos_widget.APP_ATTEST}))
        for invalid in (
            {macos_widget.APP_ATTEST: "production"},
            {macos_widget.MAC_APP_ATTEST_OPT_IN: []},
            {"com.apple.developer.aps-environment": "production"},
            {"com.apple.application-identifier": "OTHER." + macos_widget.MAC_WIDGET},
        ):
            with self.subTest(invalid=invalid), self.assertRaises((ValueError, RuntimeError)):
                macos_widget.build_alert_receipt(evidence, metadata, "c" * 64, {**signed, **invalid})
        with self.assertRaises((ValueError, RuntimeError)):
            macos_widget.build_alert_receipt(evidence, {**metadata, "unsigned_artifact_id": "0"}, "c" * 64, signed)

    def test_native_mac_v2_attests_signing_shape_not_an_aaguid_or_device(self):
        mac = macos_widget
        host = {"bundle_id": mac.MAC_APP, "build": "40587", "executable_sha256": "a" * 64}
        evidence = {"schema_version": 1, "platform": "MacOSX", "apns_environment": "sandbox", "host": host,
                    "widget": {"bundle_id": mac.MAC_WIDGET, "build": "40587", "executable_sha256": "b" * 64}}
        metadata = {**self.metadata, "manifest_id": METADATA["manifest_id"], "unsigned_artifact_id": "4242",
                    "unsigned_artifact_sha256": "d" * 64}
        exact = {mac.APP_ID: f"{mac.TEAM_ID}.{mac.MAC_APP}", mac.TEAM: mac.TEAM_ID,
                 mac.MAC_APS: "development", mac.MAC_APP_ATTEST_OPT_IN: ["CDhash"]}
        info = {mac.MAC_ATTESTATION_PROFILE_KEY: mac.MAC_ATTESTATION_PROFILE, "CFBundleIdentifier": mac.MAC_APP,
                "CFBundlePackageType": "APPL", "CFBundleVersion": "40587"}
        project = info | {mac.MAC_ATTESTATION_PROFILE_KEY: mac.MAC_PROJECT_PROFILE}
        self.assertIsNone(mac.build_alert_receipt(evidence, metadata, "c" * 64, exact,
                                                  info=project, profile_entitlements=exact))
        output = mac.build_alert_receipt(evidence, metadata, "c" * 64, exact, info=info, profile_entitlements=exact)
        self.assertEqual(output["payload"], {
            "kind": "ordinary_mac_alert_signed_distribution_v2", "schema_version": 2,
            "candidate_sha": metadata["candidate_sha"], "signed_artifact_sha256": "c" * 64,
            "signed_executable_sha256": "a" * 64, "signed_bundle_id": mac.MAC_APP,
            "signed_team_id": mac.TEAM_ID, "signed_bundle_build": "40587", "distribution": "development",
            "apns_environment": "sandbox", "aps_environment_entitlement": "development",
            "app_attest_environment_entitlement": None, "mac_app_attest_opt_in": "CDhash",
            "attestation_profile": "macos_sandbox_apns_production_app_attest_v1",
        })
        self.assertEqual(output["signed_environment_receipt_sha256"],
                         hashlib.sha256(receipt.canonical(output["payload"])).hexdigest())
        for wrong in ({mac.APP_ATTEST: "production"}, {mac.APP_ATTEST: "development"}, {mac.APP_ATTEST: None},
                      {mac.MAC_APS: "production"}, {mac.APP_ID: f"{mac.TEAM_ID}.{mac.MAC_WIDGET}"},
                      {mac.TEAM: "FOREIGN1234"}, {mac.MAC_APP_ATTEST_OPT_IN: ["CDhash", "*"]}):
            for signed, profile in ((exact | wrong, exact), (exact, exact | wrong)):
                with self.subTest(wrong=wrong, signed=signed == exact), self.assertRaises((ValueError, RuntimeError)):
                    mac.build_alert_receipt(evidence, metadata, "c" * 64, signed, info=info, profile_entitlements=profile)
        for debug_entitlement in ("com.apple.security.get-task-allow",
                                  "com.apple.security.cs.disable-library-validation",
                                  "com.apple.security.cs.allow-dyld-environment-variables"):
            with self.subTest(debug_entitlement=debug_entitlement), self.assertRaises((ValueError, RuntimeError)):
                mac.build_alert_receipt(evidence, metadata, "c" * 64, exact | {debug_entitlement: True},
                                        info=info, profile_entitlements=exact)
        for override in ({mac.MAC_ATTESTATION_PROFILE_KEY: "experimental"}, {"CFBundleVersion": "40586"},
                         {"CFBundleIdentifier": mac.MAC_WIDGET}, {"CFBundlePackageType": "XPC!"}):
            with self.subTest(override=override), self.assertRaises((ValueError, RuntimeError)):
                mac.build_alert_receipt(evidence, metadata, "c" * 64, exact, info=info | override, profile_entitlements=exact)
        with self.assertRaises((ValueError, RuntimeError)):
            mac.build_alert_receipt(evidence, metadata, "c" * 64, exact, info=info)
        # A workflow cannot convert absent signed metadata into v2.
        self.assertIsNone(mac.build_alert_receipt(
            evidence, metadata | {mac.MAC_ATTESTATION_PROFILE_KEY: mac.MAC_ATTESTATION_PROFILE}, "c" * 64, exact,
            profile_entitlements=exact))

    def test_native_mac_v2_requires_exact_current_development_profile_and_leaf(self):
        mac = macos_widget
        now = datetime.datetime(2026, 12, 8)
        leaf = b"fixture-certificate"
        fingerprint = hashlib.sha1(leaf).hexdigest()
        devices = ["fixture-mac-mini", "fixture-macbook"]
        entitlement = {mac.APP_ID: f"{mac.TEAM_ID}.{mac.MAC_APP}", mac.TEAM: mac.TEAM_ID,
                       mac.MAC_APS: "development", mac.MAC_APP_ATTEST_OPT_IN: ["CDhash"]}
        profile = {"Entitlements": entitlement, "TeamIdentifier": [mac.TEAM_ID], "Platform": ["OSX"],
                   "ProvisionedDevices": devices, "ExpirationDate": now + datetime.timedelta(hours=1),
                   "DeveloperCertificates": [leaf]}
        mac.validate_mac_development_profile(profile, leaf, fingerprint, devices, now)
        for override in ({"Entitlements": entitlement | {mac.APP_ATTEST: "production"}},
                         {"ProvisionsAllDevices": True}, {"Platform": ["iOS"]}, {"ExpirationDate": now},
                         {"ProvisionedDevices": devices[:1]}, {"TeamIdentifier": ["OTHERTEAM"]},
                         {"DeveloperCertificates": [b"foreign"]}):
            with self.subTest(override=override), self.assertRaises((ValueError, RuntimeError)):
                mac.validate_mac_development_profile(profile | override, leaf, fingerprint, devices, now)
        with self.assertRaises((ValueError, RuntimeError)):
            mac.validate_mac_development_profile(profile, b"wrong", fingerprint, devices, now)
        with self.assertRaises((ValueError, RuntimeError)):
            mac.validate_mac_development_profile(profile, leaf, fingerprint, devices[:1] * 2, now)
        mac.verify_hardened_runtime("CodeDirectory v=20500 size=908 flags=0x10000(runtime) hashes=47+7")
        for signature in ("", "CodeDirectory v=20500 size=908 flags=0x0(none) hashes=47+7"):
            with self.assertRaises((ValueError, RuntimeError)):
                mac.verify_hardened_runtime(signature)

    def test_testflight_future_build_has_exact_redacted_evidence(self):
        document = self.build()
        payload = document["payload"]
        self.assertEqual(payload, {
            "schema_version": 1,
            "kind": "ordinary_host_wake_signed_distribution_v1",
            "repository": receipt.REPOSITORY,
            "candidate_sha": "1" * 40,
            "relay_source_sha": "2" * 40,
            "run_id": "18181",
            "run_attempt": "2",
            "distribution": "testflight",
            "signed_bundle_id": receipt.BUNDLE_ID,
            "signed_team_id": distribution.TEAM_ID,
            "signed_bundle_build": "90210",
            "signed_artifact_digest_format": distribution.IPA_FORMAT,
            "signed_artifact_sha256": "4" * 64,
            "signed_executable_sha256": "6" * 64,
            "aps_environment_entitlement": "production",
            "app_attest_environment_entitlement": "production",
            "device_families": [1, 2],
        })
        self.assertEqual(
            document["signed_environment_receipt_sha256"],
            hashlib.sha256(receipt.canonical(payload)).hexdigest(),
        )
        self.assertNotIn("synthetic-physical-serial", json.dumps(document))
        self.assertNotIn(METADATA["manifest_id"], json.dumps(document))

    def test_development_uses_separately_proven_sandbox_entitlements(self):
        document = self.build(
            metadata={**self.metadata, "distribution": "development"},
            info={**self.info, "DJConnectInternalAPNSEnvironment": "development",
                  "UIDeviceFamily": [2]},
            entitlements={**self.entitlements, "aps-environment": "development",
                          receipt.APP_ATTEST: "development", "get-task-allow": True},
        )
        self.assertEqual(document["payload"]["signed_artifact_digest_format"], receipt.TREE_FORMAT)
        self.assertEqual(document["payload"]["device_families"], [2])

    def test_macos_widget_signing_is_separate_from_mobile_and_production(self):
        evidence = {
            "schema_version": 1,
            "platform": "MacOSX",
            "apns_environment": "sandbox",
            "host": {"bundle_id": macos_widget.MAC_APP, "build": "90210", "executable_sha256": "a" * 64},
            "widget": {"bundle_id": macos_widget.MAC_WIDGET, "build": "90210", "executable_sha256": "b" * 64},
        }
        document = macos_widget.build_receipt(evidence, self.metadata, "c" * 64)
        payload = document["payload"]
        self.assertEqual(payload["kind"], "native_macos_widget_signed_distribution_v1")
        self.assertEqual(payload["aps_environment_entitlement"], "development")
        self.assertEqual(payload["widget_targets"][0]["client_type"], "macos")
        self.assertNotIn("host_receipt_sha256", payload)
        for rejected in (
            {**evidence, "apns_environment": "production"},
            {**evidence, "platform": "iPhoneOS"},
            {**evidence, "widget": {**evidence["widget"], "build": "90209"}},
        ):
            with self.subTest(evidence=rejected), self.assertRaises(receipt.InvalidReceipt):
                macos_widget.build_receipt(rejected, self.metadata, "c" * 64)

    def test_widget_target_requires_its_own_signed_identity_realm_and_extension(self):
        target = distribution.WATCH_WIDGET
        info = {
            "CFBundleIdentifier": target,
            "CFBundleVersion": "90210",
            "DJConnectInternalAPNSEnvironment": "production",
            "NSExtension": {"NSExtensionPointIdentifier": distribution.WIDGET_EXTENSION_POINT},
        }
        entitlements = {
            "application-identifier": f"{distribution.TEAM_ID}.{target}",
            "com.apple.developer.team-identifier": distribution.TEAM_ID,
            "aps-environment": "production",
            "com.apple.security.application-groups": ["group.dev.djconnect"],
        }
        def read(metadata, grants):
            return distribution.widget_target(metadata, grants, "90210", "production", target, "f" * 64)

        self.assertEqual(read(info, entitlements), {"bundle_id": target, "executable_sha256": "f" * 64})
        for rejected in (
            {**info, "CFBundleIdentifier": distribution.IOS_WIDGET},
            {**info, "CFBundleVersion": "90209"},
            {**info, "NSExtension": {}},
        ):
            with self.subTest(info=rejected), self.assertRaises(receipt.InvalidReceipt):
                read(rejected, entitlements)
        for rejected in (
            {**entitlements, "aps-environment": "development"},
            {**entitlements, "application-identifier": f"{distribution.TEAM_ID}.{distribution.WATCH_HOST}"},
            {**entitlements, "com.apple.security.application-groups": "group.dev.djconnect"},
        ):
            with self.subTest(entitlements=rejected), self.assertRaises(receipt.InvalidReceipt):
                read(info, rejected)

    def test_testflight_receipt_requires_watch_and_keeps_scope_separate(self):
        host = self.build()
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary)
            (app / "PlugIns").mkdir()
            watch = app / "Watch" / "DJConnect.app" / "PlugIns"
            def signed_target(_bundle, _host, identifier):
                return {"bundle_id": identifier, "executable_sha256": "d" * 64}

            with patch.object(distribution, "read_widget_target", side_effect=signed_target):
                with self.assertRaises(receipt.InvalidReceipt):
                    distribution.widget_distribution(app, host)
                watch.mkdir(parents=True)
                (watch / "DJConnectWatchComplications.appex").mkdir()
                document = distribution.widget_distribution(app, host)
        payload = document["payload"]
        self.assertEqual(payload["kind"], "native_widget_signed_distribution_v1")
        self.assertEqual(payload["host_receipt_sha256"], host["signed_environment_receipt_sha256"])
        self.assertEqual(payload["signed_artifact_sha256"], host["payload"]["signed_artifact_sha256"])
        self.assertEqual(
            [target["extension"]["bundle_id"] for target in payload["widget_targets"]],
            [distribution.IOS_WIDGET, distribution.WATCH_WIDGET],
        )
        self.assertEqual(
            document["signed_environment_receipt_sha256"],
            hashlib.sha256(receipt.canonical(payload)).hexdigest(),
        )

    def test_rejects_cross_environment_target_team_and_invalid_families(self):
        invalid_cases = (
            {"metadata": {**self.metadata, "relay_source_sha": "0"}},
            {"metadata": {**self.metadata, "distribution": "development"}},
            {"info": {**self.info, "CFBundleIdentifier": "dev.djconnect.mac"}},
            {"info": {**self.info, "UIDeviceFamily": [True, 2]}},
            {"info": {**self.info, "UIDeviceFamily": [1, 1]}},
            {"info": {**self.info, "NSSupportsLiveActivities": False}},
            {"entitlements": {**self.entitlements, receipt.APP_ATTEST: ["production"]}},
            {"entitlements": {**self.entitlements, receipt.APP_ATTEST: "development"}},
            {"entitlements": {**self.entitlements, "aps-environment": "development"}},
            {"entitlements": {**self.entitlements, "get-task-allow": True}},
            {"entitlements": {**self.entitlements, "com.apple.developer.team-identifier": "OTHERTEAM1"}},
            {"entitlements": {**self.entitlements, "application-identifier": f"OTHERTEAM1.{receipt.BUNDLE_ID}"}},
        )
        for values in invalid_cases:
            with self.subTest(values=values), self.assertRaises(receipt.InvalidReceipt):
                self.build(**values)


class SignedIPhoneHostReceiptTests(unittest.TestCase):
    def test_exact_40587_manifest_can_collect_the_approved_ipad_mini_host_receipt(self):
        metadata = {**METADATA, "manifest_id": "release-apple-internal-4.1.19-40587-push-devices"}
        info = {**INFO, "CFBundleShortVersionString": "4.1.19", "CFBundleVersion": "40587",
                "UIDeviceFamily": [1, 2], "NSSupportsLiveActivities": True}
        pins = ("4" * 64, "5" * 64, "6" * 64)
        self.assertEqual(receipt.build_receipt(metadata, info, ENTITLEMENTS, *pins,
                                               target_device="ipad-mini")["payload"]["target_device"], "ipad-mini")
        for changed in ({**info, "UIDeviceFamily": [1]}, {**info, "CFBundleVersion": "40586"}):
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                receipt.build_receipt(metadata, changed, ENTITLEMENTS, *pins, target_device="ipad-mini")
        with self.assertRaises(ValueError):
            receipt.build_receipt({**metadata, "manifest_id": metadata["manifest_id"] + "-unknown"},
                                  info, ENTITLEMENTS, *pins, target_device="ipad-mini")

    def test_exact_projection_and_stable_canonical_checksum(self):
        first = receipt.build_receipt(
            METADATA, INFO, ENTITLEMENTS, "4" * 64, "5" * 64, "6" * 64
        )
        second = receipt.build_receipt(
            dict(reversed(tuple(METADATA.items()))),
            INFO,
            ENTITLEMENTS,
            "4" * 64,
            "5" * 64,
            "6" * 64,
        )
        self.assertEqual(first, second)
        payload = first["payload"]
        self.assertEqual(
            payload,
            {
                "repository": receipt.REPOSITORY,
                "candidate_sha": "1" * 40,
                "relay_source_sha": "2" * 40,
                "run_id": "18181",
                "run_attempt": "2",
                "manifest_id": METADATA["manifest_id"],
                "artifact_id": "4242",
                "artifact_sha256": "3" * 64,
                "kind": "apple_private_iphone_signed_host_v1",
                "target_device": "iphone",
                "signed_bundle_id": receipt.BUNDLE_ID,
                "signed_bundle_version": "4.1.0",
                "signed_bundle_build": "40561",
                "signed_artifact_digest_format": receipt.TREE_FORMAT,
                "signed_artifact_sha256": "4" * 64,
                "signed_provisioning_profile_sha256": "5" * 64,
                "signed_executable_sha256": "6" * 64,
                "aps_environment_entitlement": "development",
                "apns_environment": "sandbox",
                "app_attest_environment_entitlement": "development",
            },
        )
        expected_checksum = hashlib.sha256(
            json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("ascii")
        ).hexdigest()
        self.assertEqual(first["signed_environment_receipt_sha256"], expected_checksum)
        self.assertNotIn("SYNTH00001", json.dumps(first))
        self.assertNotIn("app_attest_category", payload)

    def test_rejects_cross_build_source_and_missing_independent_entitlement(self):
        for metadata, info, entitlements in (
            (
                {
                    **METADATA,
                    "manifest_id": "release-apple-internal-4.1.0-40560-iphone-only",
                },
                INFO,
                ENTITLEMENTS,
            ),
            ({**METADATA, "repository": "synthetic/other"}, INFO, ENTITLEMENTS),
            ({**METADATA, "relay_source_sha": "invalid"}, INFO, ENTITLEMENTS),
            ({**METADATA, "run_attempt": "0"}, INFO, ENTITLEMENTS),
            (
                METADATA,
                {**INFO, "CFBundleIdentifier": "dev.djconnect.ios.watch"},
                ENTITLEMENTS,
            ),
            (
                METADATA,
                {**INFO, "DJConnectInternalAPNSEnvironment": "production"},
                ENTITLEMENTS,
            ),
            (METADATA, INFO, {**ENTITLEMENTS, "aps-environment": "production"}),
            (METADATA, INFO, {**ENTITLEMENTS, receipt.APP_ATTEST: None}),
            (METADATA, INFO, {**ENTITLEMENTS, receipt.APP_ATTEST: ["development"]}),
            (METADATA, INFO, {**ENTITLEMENTS, receipt.APP_ATTEST: "production"}),
        ):
            with (
                self.subTest(info=info, entitlements=entitlements),
                self.assertRaises(receipt.InvalidReceipt),
            ):
                receipt.build_receipt(
                    metadata, info, entitlements, "4" * 64, "5" * 64, "6" * 64
                )

    def test_mini_receipt_requires_mini_manifest_and_signed_activity_support(self):
        metadata = {**METADATA, "manifest_id": METADATA["manifest_id"].replace("iphone-only", "ipad-mini")}
        info = {**INFO, "UIDeviceFamily": [1, 2], "NSSupportsLiveActivities": True}
        pins = ("4" * 64, "5" * 64, "6" * 64)
        built = receipt.build_receipt(metadata, info, ENTITLEMENTS, *pins, target_device="ipad-mini")
        payload = built["payload"]
        iphone = receipt.build_receipt(METADATA, INFO, ENTITLEMENTS, *pins)["payload"]
        self.assertEqual(payload.keys(), iphone.keys())
        self.assertEqual(payload["target_device"], "ipad-mini")
        self.assertEqual(payload["kind"], "apple_private_ipad_mini_signed_host_v1")
        self.assertEqual(built["signed_environment_receipt_sha256"], hashlib.sha256(receipt.canonical(payload)).hexdigest())
        self.assertNotIn("synthetic-physical-serial", json.dumps(built))
        for candidate, signed_info, entitlements in (
            (METADATA, info, ENTITLEMENTS),
            (metadata, {**info, "UIDeviceFamily": [1, "2"]}, ENTITLEMENTS),
            (metadata, {**info, "NSSupportsLiveActivities": False}, ENTITLEMENTS),
            (metadata, info, {**ENTITLEMENTS, receipt.APP_ATTEST: None}),
        ):
            with self.subTest(candidate=candidate, signed_info=signed_info), self.assertRaises(receipt.InvalidReceipt):
                receipt.build_receipt(candidate, signed_info, entitlements, *pins, target_device="ipad-mini")

    def test_tree_is_location_independent_but_seals_bytes_links_and_mode(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            for name in ("first.app", "second.app"):
                app = root / name
                app.mkdir()
                (app / "Signature").write_bytes(b"synthetic-signature")
                (app / "Alias").symlink_to("Signature")
            first, second = root / "first.app", root / "second.app"
            baseline = receipt.signed_tree_sha256(first)
            self.assertEqual(receipt.signed_tree_sha256(second), baseline)
            (second / "Signature").write_bytes(b"different-signature")
            self.assertNotEqual(receipt.signed_tree_sha256(second), baseline)
            (second / "Signature").write_bytes(b"synthetic-signature")
            (second / "Signature").chmod(0o700)
            self.assertNotEqual(receipt.signed_tree_sha256(second), baseline)
            (second / "Alias").unlink()
            (second / "Alias").symlink_to("../first.app/Signature")
            with self.assertRaises(receipt.InvalidReceipt):
                receipt.signed_tree_sha256(second)

    def test_readback_requires_strict_verification_and_reads_signed_plist(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary)
            (app / "Info.plist").write_bytes(plistlib.dumps(INFO))
            completed = subprocess.CompletedProcess(
                [], 0, stdout=plistlib.dumps(ENTITLEMENTS)
            )
            with patch.object(
                receipt.subprocess, "run", side_effect=[completed, completed]
            ) as run:
                self.assertEqual(receipt.read_signed_host(app), (INFO, ENTITLEMENTS))
                verification = run.call_args_list[0]
                self.assertEqual(
                    verification.args[0],
                    ["/usr/bin/codesign", "--verify", "--deep", "--strict", app],
                )
                self.assertTrue(verification.kwargs["check"])
                self.assertIn("--entitlements", run.call_args_list[1].args[0])
            with patch.object(
                receipt.subprocess,
                "run",
                side_effect=subprocess.CalledProcessError(1, []),
            ) as run:
                with self.assertRaises(subprocess.CalledProcessError):
                    receipt.read_signed_host(app)
                run.assert_called_once()

    def test_distribution_verification_passes_a_literal_apple_signing_requirement(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary)
            (app / "Info.plist").write_bytes(plistlib.dumps(INFO))
            completed = subprocess.CompletedProcess(
                [], 0, stdout=plistlib.dumps(ENTITLEMENTS)
            )
            requirement = f'anchor apple generic and certificate leaf[subject.OU] = "{distribution.TEAM_ID}"'
            with patch.object(
                receipt.subprocess, "run", side_effect=[completed, completed]
            ) as run:
                receipt.read_signed_host(app, signing_requirement=requirement)
                self.assertEqual(
                    run.call_args_list[0].args[0],
                    ["/usr/bin/codesign", "--verify", "--deep", "--strict",
                     "-R", f"={requirement}", app],
                )

    def test_launch_pins_are_the_separately_bounded_signed_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary)
            profile = app / "embedded.mobileprovision"
            profile.write_bytes(b"synthetic-profile")
            executable = app / "DJConnect"
            executable.write_bytes(b"synthetic-signed-executable")
            pins = receipt.signed_launch_pins(app, INFO)
            self.assertEqual(
                pins,
                (
                    hashlib.sha256(profile.read_bytes()).hexdigest(),
                    hashlib.sha256(executable.read_bytes()).hexdigest(),
                ),
            )
            with self.assertRaises(receipt.InvalidReceipt):
                receipt.signed_launch_pins(
                    app, {**INFO, "CFBundleExecutable": "../DJConnect"}
                )
            executable.unlink()
            executable.symlink_to(profile.name)
            with self.assertRaises(receipt.InvalidReceipt):
                receipt.signed_launch_pins(app, INFO)
            executable.unlink()
            executable.touch()
            with self.assertRaises(receipt.InvalidReceipt):
                receipt.signed_launch_pins(app, INFO)
