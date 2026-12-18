#!/usr/bin/env python3
"""Select the protected runner's active App Store profiles for TestFlight."""

import hashlib
import os
import plistlib
import re
import subprocess
from datetime import datetime, timezone
from pathlib import Path

TARGETS = {
    "IOS": "dev.djconnect.ios",
    "WIDGET": "dev.djconnect.ios.track-insight-widget",
    "WATCH": "dev.djconnect.ios.watch",
    "SMART_STACK": "dev.djconnect.ios.watch.complications",
}
SIGNING_IDENTITY = re.compile(r'^\s*\d+\) ([A-Fa-f0-9]{40}) "Apple Distribution: .* \(([A-Z0-9]{10})\)"$')
APP_ATTEST = "com.apple.developer.devicecheck.appattest-environment"


def distribution_identity(listing, team):
    matches = {
        certificate.upper()
        for line in listing.splitlines()
        if (match := SIGNING_IDENTITY.fullmatch(line))
        for certificate, issuer in [match.groups()]
        if issuer == team
    }
    if len(matches) != 1:
        raise ValueError("Expected one usable Apple Distribution identity for the release team")
    return matches.pop()


def allows_production_app_attest(entitlements):
    environment = entitlements.get(APP_ATTEST)
    return environment == "production" or (
        isinstance(environment, list) and "production" in environment
    )


def matches_profile(profile, bundle, team, identity, now):
    entitlements = profile.get("Entitlements", {})
    name = profile.get("Name")
    expiry = profile.get("ExpirationDate")
    certificates = profile.get("DeveloperCertificates", [])
    return (
        entitlements.get("application-identifier") == f"{team}.{bundle}"
        and entitlements.get("com.apple.developer.team-identifier") == team
        and team in profile.get("TeamIdentifier", [])
        and entitlements.get("aps-environment") == "production"
        and "group.dev.djconnect" in entitlements.get("com.apple.security.application-groups", [])
        and entitlements.get("get-task-allow") is False
        and (bundle != TARGETS["IOS"] or allows_production_app_attest(entitlements))
        and not profile.get("ProvisionedDevices")
        and not profile.get("ProvisionsAllDevices")
        and isinstance(expiry, datetime)
        and expiry > now
        and isinstance(name, str)
        and bool(name)
        and "\n" not in name
        and "\r" not in name
        and any(
            hashlib.sha1(cert).hexdigest().upper() == identity
            for cert in certificates
        )
    )


def select_profiles(profiles, team, identity, now):
    selected = {}
    for bundle in TARGETS.values():
        candidates = [
            profile for profile in profiles
            if matches_profile(profile, bundle, team, identity, now)
        ]
        if not candidates:
            raise ValueError(f"No active runner-local App Store profile for {bundle}")
        latest = max(profile["ExpirationDate"] for profile in candidates)
        names = {profile["Name"] for profile in candidates if profile["ExpirationDate"] == latest}
        if len(names) != 1:
            raise ValueError(f"Ambiguous runner-local App Store profiles for {bundle}")
        selected[bundle] = names.pop()
    if len(set(selected.values())) != len(selected):
        raise ValueError("App Store profiles must be distinct for each target")
    return selected


def installed_profiles(home):
    folders = (
        home / "Library/Developer/Xcode/UserData/Provisioning Profiles",
        home / "Library/MobileDevice/Provisioning Profiles",
    )
    for folder in folders:
        for path in folder.glob("*.mobileprovision"):
            result = subprocess.run(
                ["/usr/bin/security", "cms", "-D", "-i", path], capture_output=True
            )
            if result.returncode == 0:
                yield plistlib.loads(result.stdout)


def main():
    team = os.environ["APPLE_TEAM_ID"]
    runner = Path(os.environ["DJC_TESTFLIGHT_SIGNING_TEMP"])
    if not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise ValueError("Invalid Apple release team")
    identities = subprocess.check_output(
        ["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"], text=True
    )
    identity = distribution_identity(identities, team)
    now = datetime.now(timezone.utc).replace(tzinfo=None)
    profiles = select_profiles(list(installed_profiles(Path.home())), team, identity, now)

    with Path(os.environ["GITHUB_ENV"]).open("a") as env:
        env.write(f"DJCONNECT_TESTFLIGHT_SIGNING_IDENTITY={identity}\n")
        for target, bundle in TARGETS.items():
            env.write(f"DJCONNECT_TESTFLIGHT_PROFILE_{target}={profiles[bundle]}\n")
    with (runner / "ExportOptions-iOS-TestFlight.plist").open("xb") as file:
        plistlib.dump(
            {
                "method": "app-store-connect",
                "teamID": team,
                "signingStyle": "manual",
                "signingCertificate": identity,
                "provisioningProfiles": profiles,
                "stripSwiftSymbols": True,
                "uploadSymbols": True,
                "testFlightInternalTestingOnly": False,
            },
            file,
        )


if __name__ == "__main__":
    main()
