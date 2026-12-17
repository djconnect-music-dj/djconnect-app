"""Regression coverage for TestFlight's local signing selection."""

import hashlib
import unittest
from datetime import datetime, timedelta

from prepare_testflight_profiles import (
    APP_ATTEST,
    TARGETS,
    distribution_identity,
    select_profiles,
)

TEAM = "TESTTEAM01"
CERTIFICATE = b"synthetic distribution certificate"
IDENTITY = hashlib.sha1(CERTIFICATE).hexdigest().upper()
NOW = datetime(2026, 12, 4)


def profile(bundle, name):
    return {
        "Name": name,
        "TeamIdentifier": [TEAM],
        "ExpirationDate": NOW + timedelta(days=30),
        "DeveloperCertificates": [CERTIFICATE],
        "Entitlements": {
            "application-identifier": f"{TEAM}.{bundle}",
            "com.apple.developer.team-identifier": TEAM,
            "aps-environment": "production",
            "com.apple.security.application-groups": ["group.dev.djconnect"],
            "get-task-allow": False,
            APP_ATTEST: ["development", "production"] if bundle == TARGETS["IOS"] else None,
        },
    }


class TestFlightRunnerProfilesTests(unittest.TestCase):
    def setUp(self):
        self.profiles = [profile(bundle, name) for name, bundle in TARGETS.items()]

    def test_selects_latest_current_profile_for_each_target(self):
        older = {
            **self.profiles[0],
            "Name": "previous iOS profile",
            "ExpirationDate": NOW + timedelta(days=2),
        }
        self.assertEqual(
            select_profiles([older, *self.profiles], TEAM, IDENTITY, NOW),
            {bundle: name for name, bundle in TARGETS.items()},
        )

    def test_rejects_profile_selected_for_wrong_or_expired_certificate(self):
        for replacement in (
            {"DeveloperCertificates": [b"different certificate"]},
            {"ExpirationDate": NOW},
            {"ProvisionedDevices": ["dev-device"]},
            {"ProvisionsAllDevices": True},
        ):
            with self.subTest(replacement=replacement), self.assertRaises(ValueError):
                select_profiles(
                    [{**self.profiles[0], **replacement}, *self.profiles[1:]], TEAM, IDENTITY, NOW
                )

    def test_requires_production_attest_on_actual_mobile_host(self):
        invalid_host_profile = self.profiles[0]
        invalid_host_profile["Entitlements"][APP_ATTEST] = ["development"]
        with self.assertRaises(ValueError):
            select_profiles(self.profiles, TEAM, IDENTITY, NOW)

    def test_every_extension_profile_requires_the_shared_app_group(self):
        for candidate in self.profiles:
            entitlements = candidate["Entitlements"]
            key = "com.apple.security.application-groups"
            with self.subTest(bundle=entitlements["application-identifier"]):
                groups = entitlements.pop(key)
                try:
                    with self.assertRaisesRegex(ValueError, "No active runner-local App Store profile"):
                        select_profiles(self.profiles, TEAM, IDENTITY, NOW)
                finally:
                    entitlements[key] = groups

    def test_does_not_substitute_other_team_or_development_identity(self):
        line = f'  1) {IDENTITY} "Apple Distribution: Organization ({TEAM})"'
        self.assertEqual(distribution_identity(line, TEAM), IDENTITY)
        self.assertRaises(ValueError, distribution_identity, line, "OTHERTEAM1")
        self.assertRaises(ValueError, distribution_identity, line.replace("Distribution", "Development"), TEAM)
        self.assertRaises(
            ValueError, distribution_identity, line + "\n" + line.replace(IDENTITY, "0" * 40), TEAM
        )


if __name__ == "__main__":
    unittest.main()
