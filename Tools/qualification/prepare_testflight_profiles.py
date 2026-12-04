#!/usr/bin/env python3
"""Verify the provisioned TestFlight targets and prepare their signing settings."""

import base64
import os
import plistlib
import subprocess
from datetime import datetime, timezone
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import UUID

TARGETS = {
    "IOS": "dev.djconnect.ios",
    "WIDGET": "dev.djconnect.ios.track-insight-widget",
    "WATCH": "dev.djconnect.ios.watch",
    "SMART_STACK": "dev.djconnect.ios.watch.complications",
}


def allows_production_app_attest(entitlements):
    environment = entitlements.get("com.apple.developer.devicecheck.appattest-environment")
    return environment == "production" or (
        isinstance(environment, list) and "production" in environment
    )


def main():
    team = os.environ["APPLE_TEAM_ID"]
    runner = Path(os.environ["RUNNER_TEMP"])
    profiles_dir = Path.home() / "Library/MobileDevice/Provisioning Profiles"
    profiles = {}

    with TemporaryDirectory(dir=runner) as temp:
        for target, bundle in TARGETS.items():
            raw = base64.b64decode(os.environ[f"{target}_APP_STORE_PROFILE_BASE64"], validate=True)
            signed = Path(temp) / f"{target}.mobileprovision"
            signed.write_bytes(raw)
            decoded = subprocess.check_output(["security", "cms", "-D", "-i", str(signed)])
            profile = plistlib.loads(decoded)
            entitlements = profile["Entitlements"]
            name = profile["Name"]
            identifier = str(UUID(profile["UUID"])).upper()
            if (
                entitlements.get("application-identifier") != f"{team}.{bundle}"
                or entitlements.get("com.apple.developer.team-identifier") != team
                or entitlements.get("aps-environment") != "production"
                or entitlements.get("get-task-allow") is not False
                or (
                    target == "IOS"
                    and not allows_production_app_attest(entitlements)
                )
                or profile.get("ProvisionedDevices")
                or profile.get("ProvisionsAllDevices")
                or profile["ExpirationDate"].replace(tzinfo=timezone.utc) <= datetime.now(timezone.utc)
                or not name
                or "\n" in name
                or "\r" in name
                or any(name == saved_name for saved_name, _, _ in profiles.values())
            ):
                raise ValueError(f"{target} requires its own current production App Store profile")
            profiles[bundle] = (name, identifier, raw)

    profiles_dir.mkdir(parents=True, exist_ok=True)
    for _, identifier, raw in profiles.values():
        (profiles_dir / f"{identifier}.mobileprovision").write_bytes(raw)
    with Path(os.environ["GITHUB_ENV"]).open("a") as env:
        for target, bundle in TARGETS.items():
            env.write(f"DJCONNECT_TESTFLIGHT_PROFILE_{target}={profiles[bundle][0]}\n")
    with (runner / "ExportOptions-iOS-TestFlight.plist").open("wb") as file:
        plistlib.dump(
            {
                "method": "app-store-connect",
                "teamID": team,
                "signingStyle": "manual",
                "provisioningProfiles": {bundle: name for bundle, (name, _, _) in profiles.items()},
                "stripSwiftSymbols": True,
                "uploadSymbols": True,
                "testFlightInternalTestingOnly": False,
            },
            file,
        )


if __name__ == "__main__":
    main()
