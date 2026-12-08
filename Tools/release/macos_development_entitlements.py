"""Validate an explicit macOS development profile before deriving signing entitlements."""

import datetime
import hashlib
import plistlib
import re
import sys


MAC_APP_ID = "dev.djconnect.mac"
APP_ATTEST = "com.apple.developer.devicecheck.appattest-environment"
MAC_APP_ATTEST_OPT_IN = "com.apple.developer.devicecheck.app-attest-opt-in"


def signing_entitlements(profile, requested, bundle_id, identity, devices, now):
    granted = profile["Entitlements"]
    team = granted["com.apple.developer.team-identifier"]
    if not re.fullmatch(r"[A-Z0-9]{10}", team) or team not in profile.get("TeamIdentifier", []):
        raise ValueError("Provisioning team mismatch")
    identifier = granted["com.apple.application-identifier"]
    if identifier != f"{team}.{bundle_id}":
        raise ValueError("Provisioning profile does not name the exact app")
    if profile["ExpirationDate"] <= now or "OSX" not in profile.get("Platform", []):
        raise ValueError("Expected an unexpired macOS provisioning profile")
    if len(set(devices)) != 2 or not all(devices) or not set(devices) <= set(profile.get("ProvisionedDevices", [])):
        raise ValueError("Provisioning profile must cover both approved Macs")
    if identity.upper() not in {hashlib.sha1(cert).hexdigest().upper() for cert in profile["DeveloperCertificates"]}:
        raise ValueError("Signing identity is absent from provisioning profile")
    key = "com.apple.developer.aps-environment"
    # The internal relay reads the same source plists as Xcode, before build
    # settings are expanded. This relay signs only development bundles.
    requested_environment = requested.get(key)
    if requested_environment == "$(DJCONNECT_APNS_SIGNING_ENVIRONMENT)":
        requested_environment = "development"
    if requested_environment != "development" or granted.get(key) != "development":
        raise ValueError("Expected development APNs entitlement in app and profile")
    group = "com.apple.security.application-groups"
    if not set(requested.get(group, [])) <= set(granted.get(group, [])):
        raise ValueError("App groups are not granted by the provisioning profile")
    if APP_ATTEST in requested:
        raise ValueError("App Attest must be derived from the exact Mac host profile")
    signed = {**requested, key: requested_environment, "com.apple.application-identifier": identifier,
              "com.apple.developer.team-identifier": team}
    if bundle_id == MAC_APP_ID:
        if requested.get(MAC_APP_ATTEST_OPT_IN) != ["CDhash"] or granted.get(MAC_APP_ATTEST_OPT_IN) != ["CDhash"]:
            raise ValueError("The exact Mac host profile must grant App Attest Opt-In (CDhash)")
        signed[MAC_APP_ATTEST_OPT_IN] = granted[MAC_APP_ATTEST_OPT_IN]
    elif MAC_APP_ATTEST_OPT_IN in requested:
        raise ValueError("Only the Mac host can request App Attest Opt-In")
    app_attest = granted.get(APP_ATTEST)
    if bundle_id == MAC_APP_ID and (
        app_attest == "development" or
        isinstance(app_attest, list) and "development" in app_attest
        and all(value in ("development", "production") for value in app_attest)
    ):
        signed[APP_ATTEST] = "development"
    return signed


if __name__ == "__main__":
    profile_path, entitlements_path, output, bundle_id, identity, mini, book = sys.argv[1:]
    with open(profile_path, "rb") as profile, open(entitlements_path, "rb") as entitlements:
        result = signing_entitlements(plistlib.load(profile), plistlib.load(entitlements),
                                      bundle_id, identity, [mini, book], datetime.datetime.utcnow())
    with open(output, "wb") as destination:
        plistlib.dump(result, destination)
