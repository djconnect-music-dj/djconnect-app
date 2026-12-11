import hashlib
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import private_apple_40591_custody as custody


class PrivateCustodyTests(unittest.TestCase):
    def fixtures(self, root, target):
        suffix, workflow = custody.TARGETS[target]
        env = dict(TARGET_DEVICE=target, MANIFEST_ID=f"release-apple-internal-4.1.23-40591-{suffix}",
                   GITHUB_ACTIONS="true", GITHUB_EVENT_NAME="workflow_dispatch",
                   GITHUB_REPOSITORY=custody.REPO, GITHUB_REPOSITORY_ID="1264041589",
                   GITHUB_REF="refs/heads/main", GITHUB_WORKFLOW_REF=f"{custody.REPO}/.github/workflows/{workflow}@refs/heads/main",
                   RUNNER_NAME="djconnect-apple-macos-macmini", DJC_APPLE_RELAY_OPERATION="signed_host_receipt_only",
                   CANDIDATE_SHA=custody.SOURCE, RELEASE_VERSION="4.1.23", GITHUB_SHA="a"*40,
                   GITHUB_RUN_ID="11", GITHUB_RUN_ATTEMPT="1", ARTIFACT_ID="2", ARTIFACT_SHA256="f"*64)
        _, facts = custody.runtime(env)
        archive = root / "incoming.zip"
        archive.write_bytes(b"fixture archive")
        digest = hashlib.sha256(archive.read_bytes()).hexdigest() if target != "ipad-mini" else "0"*64
        common = dict(signed_bundle_build="40591", aps_environment_entitlement="development",
                      signed_artifact_sha256=digest)
        source = facts | {"manifest_id":env["MANIFEST_ID"]}
        if target == "ipad-mini":
            h = common | source | dict(kind="apple_private_ipad_mini_signed_host_v1", target_device=target,
                                       signed_bundle_version="4.1.23", app_attest_environment_entitlement="development",
                                       artifact_id=env["ARTIFACT_ID"], artifact_sha256=env["ARTIFACT_SHA256"])
            w = common | facts | dict(kind="native_widget_signed_distribution_v1", widget_targets=[{"client_type":"ios"}])
        else:
            source |= dict(unsigned_artifact_id=env["ARTIFACT_ID"], unsigned_artifact_sha256=env["ARTIFACT_SHA256"])
            h = common | dict(kind="ordinary_mac_alert_signed_distribution_v2",
                              candidate_sha=custody.SOURCE, app_attest_environment_entitlement=None,
                              attestation_profile=custody.MAC_ATTESTATION_PROFILE, distribution="development",
                              apns_environment="sandbox", mac_app_attest_opt_in="CDhash")
            w = common | facts | dict(kind="native_macos_widget_signed_distribution_v1",
                                     widget_targets=[{"client_type":"macos"}])
        host, widget = root / "host.json", root / "widget.json"
        self.write_receipt(host, h, source if target != "ipad-mini" else {})
        self.write_receipt(widget, w)
        return archive, host, widget, env, root

    def write_receipt(self, path, payload, source=None):
        path.write_text(json.dumps(dict(payload=payload, source=source or {},
                            signed_environment_receipt_sha256=hashlib.sha256(custody.canonical(payload)).hexdigest())))

    def test_retains_immutable_reverified_archives_for_all_targets(self):
        for target in custody.TARGETS:
            with self.subTest(target=target), tempfile.TemporaryDirectory() as scratch, patch.object(custody, "verify_extracted") as verify:
                root = Path(scratch)
                args = self.fixtures(root, target)
                custody.retain(*args)
                slot = root / custody.STORE / f"11-1-{target}"
                output = slot / "signed-package.zip"
                self.assertEqual(args[0].read_bytes(), output.read_bytes())
                self.assertEqual(0o700, stat.S_IMODE(slot.stat().st_mode))
                self.assertEqual(0o600, stat.S_IMODE(output.stat().st_mode))
                record = json.loads((slot / "custody.json").read_bytes())
                self.assertEqual((target, hashlib.sha256(output.read_bytes()).hexdigest()),
                                 (record["target"], record["archive_sha256"]))
                verify.assert_called_once()
                with self.assertRaises(FileExistsError):
                    custody.retain(*args)
                self.assertEqual(args[0].read_bytes(), output.read_bytes())

    def test_deploy_or_wrong_runner_is_rejected(self):
        with tempfile.TemporaryDirectory() as scratch:
            args = self.fixtures(Path(scratch), "macbook")
            for key, wrong in (("DJC_APPLE_RELAY_OPERATION", "deploy"), ("RUNNER_NAME", "other"),
                               ("TARGET_DEVICE", "macmini"), ("CANDIDATE_SHA", "b"*40)):
                with self.subTest(key=key), self.assertRaises(ValueError):
                    custody.runtime(args[3] | {key: wrong})

    def test_wrong_mac_archive_or_missing_widget_rejected(self):
        with tempfile.TemporaryDirectory() as scratch:
            args = self.fixtures(Path(scratch), "macmini")
            args[0].write_bytes(b"substituted")
            with self.assertRaises(ValueError):
                custody.retain(*args)
            args[2].unlink()
            with self.assertRaises(FileNotFoundError):
                custody.retain(*args)

    def test_invalid_mac_attest_fails_even_with_authentic_receipt_digest(self):
        with tempfile.TemporaryDirectory() as scratch:
            args = self.fixtures(Path(scratch), "macbook")
            doc = json.loads(args[1].read_bytes())
            self.write_receipt(args[1], doc["payload"] | {"attestation_profile":"not_ordinary"}, doc["source"])
            with self.assertRaises(ValueError):
                custody.retain(*args)

    def test_verification_failure_never_commits_partial_slot(self):
        with tempfile.TemporaryDirectory() as scratch, patch.object(custody, "verify_extracted", side_effect=ValueError):
            root = Path(scratch)
            with self.assertRaises(ValueError):
                custody.retain(*self.fixtures(root, "ipad-mini"))
            self.assertEqual([], list((root / custody.STORE).iterdir()))
