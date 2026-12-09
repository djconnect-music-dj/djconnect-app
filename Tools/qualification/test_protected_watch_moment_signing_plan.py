import copy
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
from protected_watch_moment_evidence import APP_ATTEST, APP_GROUP, APP_GROUPS, ATTEST_OPT_IN, ATTEST_REALM, CAPABILITY, PHONE, TEAM, WATCH  # noqa: E402
from protected_watch_moment_signing_plan import ROLE_KEY, _read_regular, make_plan  # noqa: E402
from signed_iphone_host_receipt import InvalidReceipt  # noqa: E402


class StableSignedInputReadTests(unittest.TestCase):
    def test_real_stale_atime_is_allowed(self):
        with tempfile.TemporaryDirectory() as work:
            subject = Path(work) / "manifest.json"
            subject.write_bytes(b"fixture")
            now = time.time_ns()
            os.utime(subject, ns=(now - 172800 * 10**9, now - 3600 * 10**9))
            self.assertEqual(_read_regular(subject, 64), b"fixture")

    def test_access_time_only_change_is_allowed_independent_of_mount_policy(self):
        with tempfile.TemporaryDirectory() as work:
            subject = Path(work) / "manifest.json"
            subject.write_bytes(b"fixture")
            initial = subject.stat()
            fields = (
                "st_dev", "st_ino", "st_mode", "st_uid", "st_gid", "st_nlink",
                "st_size", "st_mtime_ns", "st_ctime_ns", "st_flags",
            )
            after_access = SimpleNamespace(
                **{name: getattr(initial, name, None) for name in fields},
                st_atime_ns=initial.st_atime_ns + 10**9,
            )
            with patch("protected_watch_moment_signing_plan.os.fstat", side_effect=[initial, after_access]):
                self.assertEqual(_read_regular(subject, 64), b"fixture")

    def test_real_replacement_during_read_is_rejected(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            subject = root / "manifest.json"
            replacement = root / "replacement.json"
            subject.write_bytes(b"fixture")
            replacement.write_bytes(b"fixture")
            actual_fstat = os.fstat
            reads = 0

            def replace_before_final_fstat(fd):
                nonlocal reads
                reads += 1
                if reads == 2:
                    os.replace(replacement, subject)
                return actual_fstat(fd)

            with patch("protected_watch_moment_signing_plan.os.fstat", side_effect=replace_before_final_fstat):
                with self.assertRaises(InvalidReceipt):
                    _read_regular(subject, 64)
            self.assertEqual(reads, 2)

    def test_real_same_size_content_mutation_is_rejected_even_with_restored_mtime(self):
        with tempfile.TemporaryDirectory() as work:
            subject = Path(work) / "manifest.json"
            subject.write_bytes(b"fixture")
            initial = subject.stat()
            actual_fstat = os.fstat
            reads = 0

            def mutate_before_final_fstat(fd):
                nonlocal reads
                reads += 1
                if reads == 2:
                    subject.write_bytes(b"changed")
                    os.utime(subject, ns=(initial.st_atime_ns, initial.st_mtime_ns))
                return actual_fstat(fd)

            with patch("protected_watch_moment_signing_plan.os.fstat", side_effect=mutate_before_final_fstat):
                with self.assertRaises(InvalidReceipt):
                    _read_regular(subject, 64)
            self.assertEqual(reads, 2)
            self.assertEqual(subject.stat().st_mtime_ns, initial.st_mtime_ns)


class ProtectedWatchMomentPlanTests(unittest.TestCase):
    def fixtures(self):
        manifest_id = "release-apple-internal-4.1.20-40588-iphone-watch-moment-attest"
        source = "2" * 40
        check = "3" * 64
        profile = "4" * 64
        cert = b"fixture-certificate"
        device = "approved-test-watch"
        at = datetime(2026, 12, 8, tzinfo=timezone.utc)
        constraints = {
            "signing_receipt_only": ["iphone"], "dispatch_now": [],
            ROLE_KEY: {"role": "watch_moment_alert", "operation": "signed_host_receipt_only",
                       "target_device": "iphone", "paired_watch_validation": "required", "bundle_id": WATCH,
                       "team_id": TEAM, "signed_build": "40588", "apns_environment": "sandbox",
                       "app_attest_environment": "development", "selected_watch_profile_sha256": profile,
                       "selected_watch_signing_leaf_sha1": hashlib.sha1(cert).hexdigest()},
        }
        manifest = {"manifest_id": manifest_id, "status": "APPROVED_DEPLOYMENT_DISPATCH_PENDING",
                    "approval": {"state": "APPROVED"}, "release_profile": "INTERNAL_RELEASE",
                    "repositories": [{"repository": "djconnect-music-dj/djconnect-app", "source_sha": source,
                                      "version": "4.1.20", "build_number": "40588"}],
                    "deployment_constraints": constraints,
                    "artifact_bindings": [{"target": "apple_private_device", "target_device": "iphone",
                        "signing": "local_developer_provisioning_required", "paired_watch_validation": "required",
                        "github_repository_id": 1444773078, "artifact_id": "51", "github_release_asset_id": 51,
                        "artifact_sha256": check}]}
        info = {"CFBundleIdentifier": WATCH, "CFBundleShortVersionString": "4.1.20",
                "CFBundleVersion": "40588", "CFBundleSupportedPlatforms": ["WatchOS"], "WKCompanionAppBundleIdentifier": PHONE}
        decoded = {"TeamIdentifier": [TEAM], "DeveloperCertificates": [cert], "ProvisionedDevices": [device],
                   "ExpirationDate": at + timedelta(days=1), "Entitlements": {
                       "application-identifier": TEAM + "." + WATCH, "com.apple.developer.team-identifier": TEAM,
                       "get-task-allow": True, APP_ATTEST: ["production", "development"], "aps-environment": "development",
                       APP_GROUPS: [APP_GROUP]}}
        return manifest, dict(manifest_id=manifest_id, candidate_sha=source, artifact_id=51, artifact_sha256=check,
                nested_watch_info=info, selected_profile=decoded, selected_profile_sha256=profile,
                expected_watch_udid=device, signing_identity_sha1=hashlib.sha1(cert).hexdigest(), now=at)

    def plan(self, manifest, **kwargs):
        raw = json.dumps(manifest).encode()
        return make_plan(manifest_bytes=raw, approved_manifest_sha256=hashlib.sha256(raw).hexdigest(), **kwargs)

    def test_exact_plan_from_distinct_approval_has_no_side_effects(self):
        manifest, args = self.fixtures()
        before = copy.deepcopy(args)
        expected = {"marker_updates": {CAPABILITY: "watch_moment_app_attest_v1", ATTEST_REALM: "development"},
                    "expected_signed_entitlement_updates": {"aps-environment": "development", APP_ATTEST: "development"}}
        self.assertEqual(self.plan(manifest, **args), expected)
        self.assertEqual(args, before)

    def test_default_and_foreign_manifest_fail_closed(self):
        manifest, args = self.fixtures()
        raw = json.dumps(manifest).encode()
        with self.assertRaises(ValueError):
            make_plan(manifest_bytes=raw, approved_manifest_sha256="b" * 64, **args)
        raw2 = b'{"approval":{"state":"NO"},' + raw[1:]
        with self.assertRaises(ValueError):
            make_plan(manifest_bytes=raw2, approved_manifest_sha256=hashlib.sha256(raw2).hexdigest(), **args)
        for key in ["no_approved_role", "existing_manifest", "deploy", "wrong_source", "wrong_artifact", "wrong_role"]:
            with self.subTest(key=key):
                manifest, args = self.fixtures()
                c = manifest["deployment_constraints"]
                if key=="no_approved_role": c.pop(ROLE_KEY)
                elif key=="existing_manifest": manifest["manifest_id"]=args["manifest_id"]="release-apple-internal-4.1.19-40587-push-devices"
                elif key=="deploy": c["dispatch_now"]=["iphone"]
                elif key=="wrong_source": args["candidate_sha"]="5"*40
                elif key=="wrong_artifact": args["artifact_id"]=52
                elif key=="wrong_role": c[ROLE_KEY]["role"]="watch_widget"
                with self.assertRaises(ValueError): self.plan(manifest, **args)

    def test_never_infer_watch_realm_or_repurpose_other_provisioning(self):
        for label in ["missing_realm", "wrong_realm", "different_certificate", "alternate_allowed_leaf", "foreign_watch", "multiple_devices",
                      "expired", "phone_profile", "already_stamped", "foreign_group", "opt_in"]:
            with self.subTest(label=label):
                manifest, args = self.fixtures()
                grants = args["selected_profile"]["Entitlements"]
                if label=="missing_realm": grants.pop(APP_ATTEST)
                elif label=="wrong_realm": grants[APP_ATTEST]="production"
                elif label=="different_certificate": args["signing_identity_sha1"]="0"*40
                elif label=="alternate_allowed_leaf":
                    new_leaf = b"other authorized but not selected signing leaf"
                    args["selected_profile"]["DeveloperCertificates"].append(new_leaf)
                    args["signing_identity_sha1"]=hashlib.sha1(new_leaf).hexdigest()
                elif label=="foreign_watch": args["expected_watch_udid"]="other"
                elif label=="multiple_devices": args["selected_profile"]["ProvisionedDevices"].append("other")
                elif label=="foreign_group": grants[APP_GROUPS]=["group.example"]
                elif label=="opt_in": grants[ATTEST_OPT_IN]="CDhash"
                elif label=="expired": args["selected_profile"]["ExpirationDate"]=args["now"]
                elif label=="phone_profile": grants["application-identifier"]=TEAM+"."+PHONE
                elif label=="already_stamped": args["nested_watch_info"][CAPABILITY]="watch_moment_app_attest_v1"
                with self.assertRaises(ValueError): self.plan(manifest, **args)


if __name__ == "__main__":
    unittest.main()
