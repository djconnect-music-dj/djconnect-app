"""Synthetic/local qualification; no signing, APNs, portal, archive download or install."""
import hashlib
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import protected_watch_moment_relay as relay  # noqa: E402
from signed_iphone_host_receipt import InvalidReceipt  # noqa: E402
from Tools.qualification import test_protected_watch_moment_signing_plan as plan_fixture  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]


class ProtectedWatchMomentRelayTests(unittest.TestCase):
    def env(self):
        return {"GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "workflow_dispatch",
                "GITHUB_REPOSITORY": relay.REPOSITORY, "GITHUB_REPOSITORY_ID": "1264041589",
                "GITHUB_REF": "refs/heads/main", "GITHUB_WORKFLOW_REF": relay.WORKFLOW_REF,
                "RUNNER_NAME": "djconnect-apple-macos-macmini", "OPERATION": "signed_host_receipt_only",
                "MANIFEST_ID": relay.MANIFEST_ID, "CANDIDATE_SHA": "2"*40, "GITHUB_SHA": "2"*40,
                "ARTIFACT_ID": "51", "ARTIFACT_SHA256": "3"*64,
                "GITHUB_RUN_ID": "31", "GITHUB_RUN_ATTEMPT": "1"}

    def preflight(self):
        author, values = plan_fixture.ProtectedWatchMomentPlanTests().fixtures()
        profile_blob = b"synthetic immutable CMS bytes; not an Apple profile"
        digest = hashlib.sha256(profile_blob).hexdigest()
        author["deployment_constraints"][relay.ROLE_KEY]["selected_watch_profile_sha256"] = digest
        manifest = json.dumps(author).encode()
        facts = relay.metadata(self.env())
        info = dict(values["nested_watch_info"])
        profile = values["selected_profile"]
        result = relay.protected_inputs(
            manifest, hashlib.sha256(manifest).hexdigest(), info, profile_blob, profile=profile,
            facts=facts, watch_udid=values["expected_watch_udid"], leaf=values["signing_identity_sha1"], now=values["now"])
        return result, info, profile, facts, values["signing_identity_sha1"]

    def test_exact_receipt_only_runner_and_release_ref(self):
        self.assertEqual(relay.metadata(self.env())["manifest_id"], relay.MANIFEST_ID)
        for key, wrong in {
            "OPERATION":"deploy", "GITHUB_REF":"refs/heads/feature", "GITHUB_WORKFLOW_REF":"other-workflow",
            "RUNNER_NAME":"macbook", "GITHUB_REPOSITORY_ID":"2", "GITHUB_SHA":"4"*40,
            "ARTIFACT_ID":"999999999999999999999999", "ARTIFACT_SHA256":"bad",
            "MANIFEST_ID":"release-apple-internal-4.1.19-40587-push-devices",
        }.items():
            with self.subTest(key=key):
                with self.assertRaises(InvalidReceipt):
                    relay.metadata(dict(self.env(), **{key:wrong}))

    def test_successor_requirements_are_independent_of_the_original_pair(self):
        new = relay.SUCCESSOR_MANIFEST_ID
        env = dict(self.env(), MANIFEST_ID=new)
        self.assertEqual(relay.metadata(env)["manifest_id"], new)
        for kwargs in ({"CANDIDATE_SHA": "z"*40}, {"GITHUB_SHA": "0"*40},
                       {"OPERATION": "deploy"}, {"MANIFEST_ID": new.replace("40590", "40591")}):
            with self.assertRaises(InvalidReceipt):
                relay.metadata(dict(env, **kwargs))
        phone = dict(CFBundleIdentifier=relay.PHONE, CFBundleVersion="40590",
                     CFBundleShortVersionString="4.1.22", CFBundleSupportedPlatforms=["iPhoneOS"])
        self.assertTrue(relay.unchanged_phone(phone, new))
        self.assertFalse(relay.unchanged_phone(phone, relay.MANIFEST_ID))
        self.assertFalse(relay.unchanged_phone(dict(phone, CFBundleVersion="40588"), new))
        with tempfile.TemporaryDirectory() as work:
            home = Path(work)
            data = b"synthetic staged bytes"
            digest = hashlib.sha256(data).hexdigest()
            for name in (".djc-watch-receipt-only.abc12345", ".djc-watch-receipt-only.40590.abc12345"):
                path = home / name / "watch-development.mobileprovision"
                path.parent.mkdir(mode=0o700)
                path.write_bytes(data)
                path.chmod(0o600)
            self.assertEqual(relay.selected_staged_profile(digest, home)[0].parent.name,
                             ".djc-watch-receipt-only.abc12345")
            self.assertEqual(relay.selected_staged_profile(digest, home, new)[0].parent.name,
                             ".djc-watch-receipt-only.40590.abc12345")

    def test_successor_receipt_only_profile_plan_binds_new_watch_and_artifact(self):
        new = relay.SUCCESSOR_MANIFEST_ID
        manifest, fixture = plan_fixture.ProtectedWatchMomentPlanTests().fixtures()
        profile_blob = b"synthetic qualified successor; not a signing grant"
        manifest["manifest_id"] = new
        manifest["repositories"][0].update(version="4.1.22", build_number="40590")
        role = manifest["deployment_constraints"][relay.ROLE_KEY]
        role.update(signed_build="40590", selected_watch_profile_sha256=hashlib.sha256(profile_blob).hexdigest())
        facts = relay.metadata(dict(self.env(), MANIFEST_ID=new))
        original = dict(fixture["nested_watch_info"])
        info = dict(original, CFBundleShortVersionString="4.1.22", CFBundleVersion="40590")
        params = dict(profile=fixture["selected_profile"], facts=facts,
                      watch_udid=fixture["expected_watch_udid"], leaf=fixture["signing_identity_sha1"], now=fixture["now"])

        def prepare(candidate, revised=manifest, **overrides):
            raw = json.dumps(revised).encode()
            return relay.protected_inputs(raw, hashlib.sha256(raw).hexdigest(), candidate,
                                          profile_blob, **dict(params, **overrides))

        _, marked_watch, signed_grants = prepare(info)
        self.assertEqual(marked_watch["CFBundleVersion"], "40590")
        self.assertEqual(marked_watch[relay.CAPABILITY], "watch_moment_app_attest_v1")
        self.assertEqual(signed_grants[relay.APP_ATTEST], "development")
        with self.assertRaises(ValueError):
            prepare(original)
        with self.assertRaises(ValueError):
            prepare(info, facts=dict(facts, artifact_sha256="7"*64))
        with self.assertRaises(ValueError):
            prepare(info, revised=dict(manifest, approval={"state": "PROPOSED"}))
        with self.assertRaises(ValueError):
            prepare(info, facts=dict(facts, manifest_id=relay.MANIFEST_ID))

    def test_prepared_info_and_grants_are_only_exact_development_values(self):
        (digest, info, grants), original, profile, _, _ = self.preflight()
        self.assertEqual(set(info) - set(original), {relay.APS, relay.CAPABILITY, relay.ATTEST_REALM})
        self.assertEqual(info[relay.CAPABILITY], "watch_moment_app_attest_v1")
        self.assertEqual(info[relay.ATTEST_REALM], "development")
        self.assertEqual(info[relay.APS], "development")
        self.assertEqual(grants[relay.APP_ATTEST], "development")
        self.assertEqual(grants["aps-environment"], "development")
        self.assertEqual(grants[relay.APP_GROUPS], [relay.APP_GROUP])
        self.assertEqual(profile["Entitlements"][relay.APP_ATTEST], ["production", "development"])
        self.assertEqual({k:v for k,v in grants.items() if k != relay.APP_ATTEST},
                         {k:v for k,v in profile["Entitlements"].items() if k != relay.APP_ATTEST})
        self.assertEqual(len(digest), 64)

    def test_selects_only_unique_owner_private_staged_digest(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            data = b"fixture file"
            path = home / ".djc-watch-receipt-only.Byt35X00" / "watch-development.mobileprovision"
            path.parent.mkdir(mode=0o700)
            path.write_bytes(data)
            path.chmod(0o600)
            digest = hashlib.sha256(data).hexdigest()
            self.assertEqual(relay.selected_staged_profile(digest, home), (path, data))
            path.chmod(0o644)
            with self.assertRaises(InvalidReceipt):
                relay.selected_staged_profile(digest, home)
            path.chmod(0o600)
            second = home / ".djc-watch-receipt-only.Byt35X01" / path.name
            second.parent.mkdir(mode=0o700)
            second.write_bytes(data)
            second.chmod(0o600)
            with self.assertRaises(InvalidReceipt):
                relay.selected_staged_profile(digest, home)

    def test_unsigned_archive_pin_and_exact_companion(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            archive = folder / "artifact.zip"
            phone = folder / "DJConnect.app"
            phone.mkdir()
            ios = dict(CFBundleIdentifier=relay.PHONE, CFBundleShortVersionString="4.1.20",
                       CFBundleVersion="40588", CFBundleSupportedPlatforms=["iPhoneOS"], CFBundleExecutable="DJConnect")
            _, original, _, _, _ = self.preflight()
            original["CFBundleExecutable"] = "DJConnectWatch"
            watch = phone / relay.WATCH_REL
            watch.mkdir(parents=True)
            (phone / "Info.plist").write_bytes(plistlib.dumps(ios))
            (phone / "DJConnect").write_bytes(b"synthetic unsigned phone")
            (watch / "DJConnectWatch").write_bytes(b"synthetic unsigned watch")
            with ZipFile(archive, "w") as zipped:
                zipped.writestr("DJConnect.app/Info.plist", plistlib.dumps(ios))
                zipped.writestr("DJConnect.app/Watch/DJConnect.app/Info.plist", plistlib.dumps(original))
                zipped.writestr("DJConnect.app/DJConnect", b"synthetic unsigned phone")
                zipped.writestr("DJConnect.app/Watch/DJConnect.app/DJConnectWatch", b"synthetic unsigned watch")
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            self.assertEqual(relay.archive_inputs(archive, digest, phone, exact_unsigned_executables=True), original)
            (watch / "DJConnectWatch").write_bytes(b"unapproved substituted watch")
            with self.assertRaises(ValueError):
                relay.archive_inputs(archive, digest, phone, exact_unsigned_executables=True)
            with self.assertRaises(ValueError):
                relay.archive_inputs(archive, "3"*64, phone)
            ios[relay.ATTEST_REALM] = "development"
            (phone / "Info.plist").write_bytes(plistlib.dumps(ios))
            with self.assertRaises(InvalidReceipt):
                relay.archive_inputs(archive, digest, phone)

    def test_signed_readback_fences_exact_watch_and_no_companion_changes(self):
        (digest, info, grants), _, _, facts, leaf = self.preflight()
        phone, watch = Path("/fixture/DJConnect.app"), Path("/fixture/DJConnect.app/Watch/DJConnect.app")
        widgets = [(phone / "PlugIns/Phone.appex", relay.PHONE_WIDGET),
                   (watch / "PlugIns/Watch.appex", relay.WATCH_WIDGET)]
        ids = {phone:relay.PHONE, watch:relay.WATCH, **dict(widgets)}
        observed_requirements = []

        def observed(path, *, signing_requirement):
            identifier = ids[path]
            observed_requirements.append((identifier, signing_requirement))
            if path == watch:
                return dict(info), dict(grants)
            value = {"CFBundleIdentifier":identifier,"CFBundleVersion":"40588","CFBundleShortVersionString":"4.1.20"}
            if path != phone:
                value["NSExtension"] = {"NSExtensionPointIdentifier":"com.apple.widgetkit-extension"}
            return value, {"application-identifier":relay.TEAM+"."+identifier,
                           "com.apple.developer.team-identifier":relay.TEAM,"aps-environment":"development",
                           relay.APP_GROUPS:[relay.APP_GROUP]}

        with patch.object(relay, "read_signed_host", side_effect=observed), patch.object(relay, "read_candidate") as receipt:
            relay.post_verify(phone, watch, widgets, digest, info, grants, facts, leaf)
            self.assertEqual({identifier for identifier, _ in observed_requirements}, set(ids.values()))
            self.assertTrue(all('certificate leaf = H"' + leaf + '"' in r for _, r in observed_requirements))
            receipt.assert_called_once_with(phone, watch, facts, expected_profile_sha256=digest, signing_leaf_sha1=leaf)
            before = len(observed_requirements)
            with self.assertRaises(InvalidReceipt):
                relay.post_verify(phone, watch, widgets, digest, dict(info, **{relay.APS:"production"}), grants, facts,leaf)
            self.assertEqual(len(observed_requirements), before+1)
            self.assertEqual(receipt.call_count, 1)

    def test_workflow_new_lane_never_calls_install_and_legacy_source_is_distinct(self):
        workflow = (ROOT / ".github/workflows/apple-iphone-secure-distribution-relay.yml").read_text()
        branch = re.search(r'if \[\[ "\$MANIFEST_ID" = '+relay.MANIFEST_ID+
                           r' \|\| "\$MANIFEST_ID" = '+relay.SUCCESSOR_MANIFEST_ID+
                           r' \|\| "\$MANIFEST_ID" = '+relay.CONSOLIDATED_MANIFEST_ID+
                           r' \]\]; then\n            test "\$OPERATION" = signed_host_receipt_only.*?\n          fi',
                           workflow, re.S).group()
        self.assertIn("protected_watch_moment_relay.py prepare", branch)
        self.assertIn("protected_watch_moment_relay.py receipt", branch)
        self.assertIn("exit 0", branch)
        self.assertNotIn("devicectl", branch)
        self.assertNotIn("archive", workflow.split("name: Retain redacted receipt-only Watch Moment signed distribution")[1])
        signer = ROOT / "Tools/release/resign_internal_ios_bundle.sh"
        for manifest, op in (("release-apple-internal-4.1.19-40587-push-devices", "signed_host_receipt_only"),
                             (relay.MANIFEST_ID, "deploy"), (relay.SUCCESSOR_MANIFEST_ID, "deploy"),
                             (relay.CONSOLIDATED_MANIFEST_ID, "deploy")):
            reply = subprocess.run(["/bin/bash", str(signer), "/no-app", "fixture", "fixture", "fixture", "/no-plan"],
                                   env={"GITHUB_REF":"refs/heads/main","MANIFEST_ID":manifest,"OPERATION":op},
                                   capture_output=True)
            self.assertNotEqual(reply.returncode, 0)
            self.assertNotIn(b"codesign", reply.stderr)


if __name__ == "__main__":
    unittest.main()
