import copy
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
from protected_watch_moment_evidence import (  # noqa: E402
    APP_ATTEST, APP_GROUP, APP_GROUPS, ATTEST_OPT_IN, ATTEST_REALM, CAPABILITY, PHONE, TEAM, WATCH,
    qualification_candidate, read_candidate,
)
from signed_iphone_host_receipt import InvalidReceipt  # noqa: E402


class ProtectedWatchMomentEvidenceTest(unittest.TestCase):
    def evidence(self):
        meta = {"repository": "djconnect-music-dj/djconnect-app", "candidate_sha": "1" * 40,
                "relay_source_sha": "2" * 40, "run_id": "31", "run_attempt": "1",
                "manifest_id": "release-apple-internal-4.1.20-40588-watch-qualification",
                "artifact_id": "887", "artifact_sha256": "3" * 64}
        info = {"CFBundleIdentifier": WATCH, "CFBundleShortVersionString": "4.1.20", "CFBundleVersion": "40588",
                "CFBundleSupportedPlatforms": ["WatchOS"], "WKCompanionAppBundleIdentifier": PHONE,
                "DJConnectInternalAPNSEnvironment": "development", ATTEST_REALM: "development",
                CAPABILITY: "watch_moment_app_attest_v1"}
        signed = {"application-identifier": TEAM + "." + WATCH, "com.apple.developer.team-identifier": TEAM,
                  "get-task-allow": True, APP_ATTEST: "development", "aps-environment": "development", APP_GROUPS: [APP_GROUP]}
        profile = {"Entitlements": dict(signed, **{APP_ATTEST: ["production", "development"]}),
                   "TeamIdentifier": [TEAM]}
        return [meta, info, signed, profile, "4" * 64, "5" * 64, "6" * 64]

    def test_exact_redacted_projection(self):
        evidence = self.evidence()
        result = qualification_candidate(*evidence)
        self.assertEqual(set(result["policy_projection"]), {"platform", "bundle_id", "team_id", "signed_build",
            "distribution", "apns_environment", "protected_release_receipt_sha256"})
        policy = result["policy_projection"]
        self.assertEqual((policy["bundle_id"], policy["apns_environment"]), (WATCH, "sandbox"))
        evidence[6] = "7" * 64
        self.assertNotEqual(qualification_candidate(*evidence)["policy_projection"]["protected_release_receipt_sha256"],
                            policy["protected_release_receipt_sha256"])

    def test_deny_other_targets_missing_realm_and_legacy_evidence(self):
        for index, field, invalid in [
            (0, "repository", "other/runner"), (0, "manifest_id", "release-apple-internal-4.1.20-40589-watch-qualification"),
            (1, "CFBundleIdentifier", PHONE), (1, "CFBundleIdentifier", WATCH + ".complications"),
            (1, "WKCompanionAppBundleIdentifier", "other.app"), (1, "CFBundleSupportedPlatforms", ["iPhoneOS"]),
            (1, CAPABILITY, None), (1, ATTEST_REALM, None), (1, "DJConnectInternalAPNSEnvironment", "production"),
            (2, "get-task-allow", False), (2, "application-identifier", TEAM + "." + PHONE),
            (2, APP_ATTEST, None), (2, APP_ATTEST, ["development"]),
            (2, APP_ATTEST, "production"), (2, "aps-environment", "production"),
            (2, APP_GROUPS, ["group.example"]), (2, ATTEST_OPT_IN, "CDhash"),
            (3, "TeamIdentifier", ["OTHERTEAM1"]),
        ]:
            with self.subTest(field=field, invalid=invalid):
                evidence = self.evidence()
                evidence[index][field] = invalid
                with self.assertRaises(InvalidReceipt):
                    qualification_candidate(*evidence)
        evidence = self.evidence()
        evidence[3] = copy.deepcopy(evidence[3])
        evidence[3]["Entitlements"][APP_ATTEST] = ["production"]
        with self.assertRaises(InvalidReceipt):
            qualification_candidate(*evidence)

    @unittest.skipUnless(sys.platform == "darwin", "needs actual codesign")
    def test_unsigned_bundle_cannot_issue(self):
        with tempfile.TemporaryDirectory() as tmp:
            phone = Path(tmp) / "Phone.app"
            watch = phone / "Watch" / "Watch.app"
            watch.mkdir(parents=True)
            with self.assertRaises(subprocess.CalledProcessError):
                read_candidate(phone, watch, self.evidence()[0], expected_profile_sha256="5"*64, signing_leaf_sha1="6"*40)


if __name__ == "__main__":
    unittest.main()
