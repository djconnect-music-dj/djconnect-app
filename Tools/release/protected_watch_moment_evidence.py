"""Read-only qualification for a future, independently protected internal Watch role.

No signing, protected API wiring, workflow trigger, or production/TestFlight
policy. The operator-approved catalog still authenticates this producer and its
exact runner/artifact input; these facts alone cannot bind a live key or opt in.
"""

import hashlib
from pathlib import Path
import plistlib
import re
import subprocess

from signed_iphone_host_receipt import (
    APP_ATTEST, MANIFEST, REPOSITORY, canonical, read_signed_host,
    require, signed_launch_pins, signed_tree_sha256, valid,
)

WATCH = "dev.djconnect.ios.watch"
PHONE = "dev.djconnect.ios"
TEAM = "ZEML4LPXH4"
CAPABILITY = "DJConnectProtectedWatchMomentsFirstKey"
ATTEST_REALM = "DJConnectProtectedWatchMomentsAppAttestEnvironment"
ATTEST_OPT_IN = "com.apple.developer.devicecheck.app-attest-opt-in"
APP_GROUPS = "com.apple.security.application-groups"
APP_GROUP = "group.dev.djconnect"
WATCH_WIDGET = WATCH + ".complications"
PHONE_WIDGET = PHONE + ".track-insight-widget"


def signing_requirement(bundle_id, leaf_sha1):
    require(bundle_id in {PHONE, PHONE_WIDGET, WATCH, WATCH_WIDGET}
            and valid(r"[0-9a-f]{40}", leaf_sha1))
    return (f'anchor apple generic and identifier "{bundle_id}" '
            f'and certificate leaf[subject.OU] = "{TEAM}" '
            'and certificate leaf[field.1.2.840.113635.100.6.1.2] exists '
            f'and certificate leaf = H"{leaf_sha1}"')
DIGEST = r"[0-9a-f]{64}"
FACTS_KEYS = (
    "repository", "candidate_sha", "relay_source_sha", "run_id", "run_attempt",
    "manifest_id", "artifact_id", "artifact_sha256",
)


def _identity(entitlements):
    return (
        entitlements.get("application-identifier") == f"{TEAM}.{WATCH}"
        and entitlements.get("com.apple.developer.team-identifier") == TEAM
    )


def qualification_candidate(metadata, info, entitlements, provision, signed_tree,
                            signed_profile, signed_executable):
    """Assemble from verified signed-bundle facts in protected runner custody."""
    require(isinstance(metadata, dict) and set(metadata) == set(FACTS_KEYS))
    require(metadata.get("repository") == REPOSITORY)
    manifest = metadata.get("manifest_id")
    require(isinstance(manifest, str) and MANIFEST.fullmatch(manifest) is not None)
    version, build = MANIFEST.fullmatch(manifest).groups()
    require(all(valid(r"[0-9a-f]{40}", metadata.get(k)) for k in ("candidate_sha", "relay_source_sha")))
    require(all(valid(r"[1-9][0-9]{0,15}", metadata.get(k)) for k in ("run_id", "run_attempt", "artifact_id")))
    require(all(valid(DIGEST, value) for value in (metadata.get("artifact_sha256"), signed_tree, signed_profile, signed_executable)))
    require(isinstance(info, dict) and isinstance(entitlements, dict) and isinstance(provision, dict))
    require(info.get("CFBundleIdentifier") == WATCH and info.get("CFBundleShortVersionString") == version
            and info.get("CFBundleVersion") == build and info.get("CFBundleSupportedPlatforms") == ["WatchOS"]
            and info.get("WKCompanionAppBundleIdentifier") == PHONE and "NSExtension" not in info)
    require(info.get(CAPABILITY) == "watch_moment_app_attest_v1")
    require(_identity(entitlements) and entitlements.get("get-task-allow") is True
            and entitlements.get(APP_GROUPS) == [APP_GROUP] and ATTEST_OPT_IN not in entitlements)
    required_profile = provision.get("Entitlements")
    require(provision.get("TeamIdentifier") == [TEAM] and isinstance(required_profile, dict)
            and _identity(required_profile) and required_profile.get("get-task-allow") is True
            and required_profile.get(APP_GROUPS) == [APP_GROUP] and ATTEST_OPT_IN not in required_profile)
    # APNs and attestation are two independently read signed entitlements.
    # An omitted Watch realm, expected development APNs, or profile allowance
    # alone can never justify stamping or synthesizing a Watch capability.
    require(info.get("DJConnectInternalAPNSEnvironment") == "development"
            and entitlements.get("aps-environment") == "development"
            and required_profile.get("aps-environment") == "development")
    allowed_attestation = required_profile.get(APP_ATTEST)
    require(info.get(ATTEST_REALM) == "development" and entitlements.get(APP_ATTEST) == "development"
            and (allowed_attestation == "development" or allowed_attestation == ["development"]
                 or allowed_attestation == ["development", "production"]
                 or allowed_attestation == ["production", "development"]))
    evidence = dict(metadata, kind="ordinary_watch_moment_signed_distribution_v1", schema_version=1,
                    platform="watchos", bundle_id=WATCH, team_id=TEAM, signed_build=build,
                    distribution="development", apns_environment="sandbox",
                    aps_environment_entitlement="development", app_attest_environment_entitlement="development",
                    signed_artifact_sha256=signed_tree, signed_provisioning_profile_sha256=signed_profile,
                    signed_executable_sha256=signed_executable)
    # The API's exact seven-field policy projection, not a trusted call
    # assertion or an authorization to use another signed Watch artifact.
    api_policy = {key: evidence[key] for key in ("platform", "bundle_id", "team_id", "signed_build",
                                                "distribution", "apns_environment")}
    api_policy["protected_release_receipt_sha256"] = hashlib.sha256(canonical(evidence)).hexdigest()
    return {"candidate_evidence": evidence, "policy_projection": api_policy}


def read_candidate(approved_phone_app: Path, approved_watch_app: Path, metadata: dict, *,
                   expected_profile_sha256: str, signing_leaf_sha1: str):
    """Read the scoped exact signed Watch bundle; never signs or stamps."""
    watch_directory = approved_phone_app / "Watch"
    require(approved_phone_app.is_dir() and not approved_phone_app.is_symlink())
    require(watch_directory.is_dir() and not watch_directory.is_symlink())
    require(approved_watch_app.parent == watch_directory and approved_watch_app.suffix == ".app"
            and approved_watch_app.is_dir() and not approved_watch_app.is_symlink())
    info, entitlements = read_signed_host(approved_watch_app,
                                         signing_requirement=signing_requirement(WATCH, signing_leaf_sha1))
    profile_sha, executable_sha = signed_launch_pins(approved_watch_app, info)
    require(profile_sha == expected_profile_sha256)
    profile = plistlib.loads(subprocess.run(
        ["/usr/bin/security", "cms", "-D", "-i", approved_watch_app / "embedded.mobileprovision"],
        check=True, capture_output=True,
    ).stdout)
    return qualification_candidate(metadata, info, entitlements, profile,
                                   signed_tree_sha256(approved_watch_app), profile_sha, executable_sha)
