"""Publish fixed-role signing evidence for the protected macOS WidgetKit build."""

import argparse
import datetime
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from macos_development_entitlements import APP_ATTEST, MAC_APP_ATTEST_OPT_IN
from signed_host_distribution import SIGNING_REQUIREMENT, TEAM_ID
from signed_iphone_host_receipt import REPOSITORY, canonical, require, valid

MAC_APP = "dev.djconnect.mac"
MAC_WIDGET = "dev.djconnect.mac.track-insight-widget"
MAC_ATTESTATION_PROFILE = "macos_sandbox_apns_production_app_attest_v1"
MAC_PROJECT_PROFILE = "macos_project_release_v1"
MAC_ATTESTATION_PROFILE_KEY = "DJConnectMacNativeAttestationProfile"
MAC_APS = "com.apple.developer.aps-environment"
APP_ID = "com.apple.application-identifier"
TEAM = "com.apple.developer.team-identifier"


def exact_mac_development_shape(entitlements):
    return (
        entitlements.get(APP_ID) == f"{TEAM_ID}.{MAC_APP}"
        and entitlements.get(TEAM) == TEAM_ID
        and entitlements.get(MAC_APS) == "development"
        and entitlements.get(MAC_APP_ATTEST_OPT_IN) == ["CDhash"]
    )


def validate_mac_development_profile(profile, signing_leaf, identity, devices, now):
    """Prove the absent entitlement really is absent in Apple-issued input."""
    granted = profile["Entitlements"]
    require(
        exact_mac_development_shape(granted) and APP_ATTEST not in granted
        and profile.get("TeamIdentifier") == [TEAM_ID] and profile.get("Platform") == ["OSX"]
        and not profile.get("ProvisionsAllDevices", False)
        and len(set(devices)) == 2 and all(devices)
        and set(devices) <= set(profile.get("ProvisionedDevices", []))
        and profile["ExpirationDate"] > now
        and valid(r"[A-Fa-f0-9]{40}", identity)
        and hashlib.sha1(signing_leaf).hexdigest().upper() == identity.upper()
        and signing_leaf in profile["DeveloperCertificates"]
    )


def verify_hardened_runtime(signature_details):
    matches = re.findall(r"^CodeDirectory .+ flags=0x([0-9a-f]+)\([^)]*\)", signature_details, re.MULTILINE)
    require(len(matches) == 1 and int(matches[0], 16) & 0x10000 != 0)


def read_macos_signing_leaf(app):
    with tempfile.TemporaryDirectory() as temporary:
        prefix = str(Path(temporary) / "certificate")
        subprocess.run(["/usr/bin/codesign", "-d", "--extract-certificates=" + prefix, app],
                       check=True, capture_output=True)
        return Path(prefix + "0").read_bytes()


def read_bound_mac_development_profile(app, identity, devices):
    signature = subprocess.run(["/usr/bin/codesign", "-d", "--verbose=4", app], check=True,
                               capture_output=True, text=True)
    verify_hardened_runtime(signature.stderr)
    path = app / "Contents" / "embedded.provisionprofile"
    require(path.is_file() and not path.is_symlink())
    profile = plistlib.loads(subprocess.check_output(
        ["/usr/bin/security", "cms", "-D", "-i", path], stderr=subprocess.PIPE))
    leaf = read_macos_signing_leaf(app)
    validate_mac_development_profile(profile, leaf, identity, devices, datetime.datetime.utcnow())
    return profile["Entitlements"]


def build_receipt(evidence, metadata, artifact_sha256):
    require(metadata.get("repository") == REPOSITORY)
    for key in ("candidate_sha", "relay_source_sha"):
        require(valid(r"[0-9a-f]{40}", metadata.get(key)))
    for key in ("run_id", "run_attempt"):
        require(valid(r"[1-9][0-9]{0,19}", metadata.get(key)))
    require(valid(r"[0-9a-f]{64}", artifact_sha256))
    require(
        evidence.get("schema_version") == 1
        and evidence.get("platform") == "MacOSX"
        and evidence.get("apns_environment") == "sandbox"
    )
    host, extension = evidence["host"], evidence["widget"]
    build = host.get("build")
    require(valid(r"[1-9][0-9]{0,15}", build))
    targets = {}
    for role, signed, identifier in (("host", host, MAC_APP), ("extension", extension, MAC_WIDGET)):
        require(
            signed.get("bundle_id") == identifier and signed.get("build") == build
            and valid(r"[0-9a-f]{64}", signed.get("executable_sha256"))
        )
        targets[role] = {"bundle_id": identifier, "executable_sha256": signed["executable_sha256"]}

    payload = {
        key: metadata[key]
        for key in ("repository", "run_id", "run_attempt", "relay_source_sha", "candidate_sha")
    }
    payload.update(
        schema_version=1,
        kind="native_macos_widget_signed_distribution_v1",
        distribution="development",
        signed_team_id=TEAM_ID,
        signed_bundle_build=build,
        aps_environment_entitlement="development",
        signed_artifact_digest_format="sha256-macos-signed-zip-v1",
        signed_artifact_sha256=artifact_sha256,
        widget_targets=[{"client_type": "macos", **targets}],
    )
    return {
        "payload": payload,
        "signed_environment_receipt_sha256": hashlib.sha256(
            canonical(payload)
        ).hexdigest(),
    }


def validate_mac_alert_v2_shape(info, entitlements, profile_entitlements, build, *, expected_profile=MAC_ATTESTATION_PROFILE):
    """Reusable signed-profile predicate; it does not select a release or device."""
    require(info.get(MAC_ATTESTATION_PROFILE_KEY) == expected_profile)
    require(
        exact_mac_development_shape(entitlements)
        and APP_ATTEST not in entitlements
        and not any(entitlements.get(key, False) for key in (
            "get-task-allow", "com.apple.security.get-task-allow",
            "com.apple.security.cs.disable-library-validation",
            "com.apple.security.cs.allow-dyld-environment-variables",
            "com.apple.security.cs.allow-unsigned-executable-memory"))
        and isinstance(profile_entitlements, dict)
        and exact_mac_development_shape(profile_entitlements)
        and APP_ATTEST not in profile_entitlements
        and info.get("CFBundleIdentifier") == MAC_APP
        and info.get("CFBundlePackageType") == "APPL"
        and info.get("CFBundleVersion") == build
    )


def build_alert_receipt(evidence, metadata, artifact_sha256, entitlements, *, info=None, profile_entitlements=None):
    """Prove the signed distribution shape, never a live Apple AAGUID or key."""
    marker = (info or {}).get(MAC_ATTESTATION_PROFILE_KEY)
    if marker == MAC_PROJECT_PROFILE:
        validate_mac_alert_v2_shape(info, entitlements, profile_entitlements, evidence["host"]["build"],
                                    expected_profile=MAC_PROJECT_PROFILE)
        return None  # The protected project controller owns this catalog record.
    if marker is not None:
        require(marker == MAC_ATTESTATION_PROFILE)
        validate_mac_alert_v2_shape(info, entitlements, profile_entitlements, evidence["host"]["build"])
    else:
        if APP_ATTEST not in entitlements:
            return None  # The old WidgetKit-only artifact stays supported.
        require(exact_mac_development_shape(entitlements) and entitlements[APP_ATTEST] == "development")
    widget = build_receipt(evidence, metadata, artifact_sha256)["payload"]
    payload = {
        "kind": "ordinary_mac_alert_signed_distribution_v2" if marker else "ordinary_mac_alert_signed_distribution_v1",
        "schema_version": 2 if marker else 1,
        "candidate_sha": widget["candidate_sha"],
        "signed_artifact_sha256": widget["signed_artifact_sha256"],
        "signed_executable_sha256": evidence["host"]["executable_sha256"],
        "signed_bundle_id": MAC_APP,
        "signed_team_id": TEAM_ID,
        "signed_bundle_build": widget["signed_bundle_build"],
        "distribution": "development",
        "apns_environment": "sandbox",
        "aps_environment_entitlement": "development",
        "app_attest_environment_entitlement": None if marker else "development",
        "mac_app_attest_opt_in": "CDhash",
    }
    if marker:
        payload["attestation_profile"] = marker
    source = {
        key: metadata[key]
        for key in ("repository", "run_id", "run_attempt", "relay_source_sha", "manifest_id",
                    "unsigned_artifact_id", "unsigned_artifact_sha256")
    }
    require(valid(r"release-apple-internal-[0-9a-z.\-]{1,122}", source["manifest_id"]))
    require(valid(r"[1-9][0-9]{0,19}", source["unsigned_artifact_id"]))
    require(valid(r"[0-9a-f]{64}", source["unsigned_artifact_sha256"]))
    return {
        "source": source,
        "payload": payload,
        "signed_environment_receipt_sha256": hashlib.sha256(canonical(payload)).hexdigest(),
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    parser.add_argument("receipt", type=Path)
    parser.add_argument("--archive-sha256", required=True)
    parser.add_argument("--alert-receipt", type=Path)
    args = parser.parse_args()
    env = os.environ
    try:
        metadata = {
            "repository": env["GITHUB_REPOSITORY"],
            "relay_source_sha": env["GITHUB_SHA"],
            "run_id": env["GITHUB_RUN_ID"],
            "run_attempt": env["GITHUB_RUN_ATTEMPT"],
            "candidate_sha": env["CANDIDATE_SHA"],
        }
        require(args.receipt.name == f'native-widget-signed-distribution-{metadata["run_id"]}-{metadata["run_attempt"]}.json')
        subprocess.run(
            ["/usr/bin/codesign", "--verify", "--deep", "--strict", "-R", f"={SIGNING_REQUIREMENT}", args.app],
            check=True,
            capture_output=True,
        )
        validator = Path(__file__).resolve().parents[1] / "qualification/validate_native_mac_widget.py"
        verified = subprocess.check_output(
            [sys.executable, validator, "--require-widget-push", "--push-evidence", args.app],
            stderr=subprocess.PIPE,
        )
        evidence = json.loads(verified)
        document = build_receipt(evidence, metadata, args.archive_sha256)
        if args.alert_receipt is not None:
            require(args.alert_receipt.name ==
                    f'ordinary-mac-alert-signed-distribution-{metadata["run_id"]}-{metadata["run_attempt"]}.json')
            verified_host_entitlements = subprocess.check_output(
                ["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", args.app],
                stderr=subprocess.PIPE,
            )
            grants = plistlib.loads(verified_host_entitlements)
            require(isinstance(grants, dict))
            alert_metadata = metadata | {
                "manifest_id": env["MANIFEST_ID"],
                "unsigned_artifact_id": env["ARTIFACT_ID"],
                "unsigned_artifact_sha256": env["ARTIFACT_SHA256"],
            }
            with (args.app / "Contents" / "Info.plist").open("rb") as file:
                info = plistlib.load(file)
            require(isinstance(info, dict))
            profile_entitlements = None
            if MAC_ATTESTATION_PROFILE_KEY in info:
                require(info.get(MAC_ATTESTATION_PROFILE_KEY) in (MAC_ATTESTATION_PROFILE, MAC_PROJECT_PROFILE))
                profile_entitlements = read_bound_mac_development_profile(args.app, env["SIGNING_IDENTITY"],
                    [env["MAC_MINI_PROVISIONING_UDID"], env["MACBOOK_PROVISIONING_UDID"]])
            alert = build_alert_receipt(evidence, alert_metadata, args.archive_sha256, grants,
                                        info=info, profile_entitlements=profile_entitlements)
            if alert is not None:
                with args.alert_receipt.open("xb") as output:
                    output.write(canonical(alert) + b"\n")
            else:
                print("No legacy ordinary Mac alert receipt emitted.", file=sys.stderr)
        with args.receipt.open("xb") as output:
            output.write(canonical(document) + b"\n")
    except (KeyError, ValueError, OSError, RuntimeError, plistlib.InvalidFileException, subprocess.SubprocessError):
        raise SystemExit("Protected macOS WidgetKit signing evidence unavailable") from None


if __name__ == "__main__":
    main()
