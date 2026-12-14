"""Pure, default-off pre-signing plan for one approved internal Watch role.

The caller is the existing protected iPhone+Watch receipt-only relay after
independent verification of the exact approved Core manifest and private input
archive. Nothing in this module edits or signs a bundle, deploys or creates a
credential. No normal workflow currently calls it.
"""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import stat
import subprocess
from datetime import datetime, timezone

from private_apple_artifact import verify_binding
from protected_watch_moment_evidence import (
    APP_GROUP, APP_GROUPS, ATTEST_OPT_IN, ATTEST_REALM, CAPABILITY, PHONE, TEAM, WATCH, _identity,
)
from signed_iphone_host_receipt import APP_ATTEST, MANIFEST, REPOSITORY, require, valid

PRIVATE_REPOSITORY_ID = 1444773078
ROLE_KEY = "watch_moment_first_key_v1"
PROFILE_SHA = r"[0-9a-f]{64}"
PLAN_KEYS = {
    "role", "operation", "target_device", "paired_watch_validation",
    "bundle_id", "team_id", "signed_build", "apns_environment",
    "app_attest_environment", "selected_watch_profile_sha256", "selected_watch_signing_leaf_sha1",
}


def _unique_pairs(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result)
        result[key] = value
    return result


def make_plan(*, manifest_bytes, approved_manifest_sha256, manifest_id, candidate_sha,
              artifact_id, artifact_sha256, nested_watch_info, selected_profile,
              selected_profile_sha256, expected_watch_udid, signing_identity_sha1, now):
    """No mutation; compare an independently approved manifest/provisioning scope."""
    require(isinstance(manifest_bytes, bytes) and 1 <= len(manifest_bytes) <= 64 * 1024
            and valid(PROFILE_SHA, approved_manifest_sha256)
            and hashlib.sha256(manifest_bytes).hexdigest() == approved_manifest_sha256)
    manifest = json.loads(manifest_bytes, object_pairs_hook=_unique_pairs)
    require(isinstance(manifest, dict) and isinstance(manifest_id, str))
    # A past ordinary Apple release is never broadened. Keep the protected
    # workflow's explicit allowlist; this pure helper doesn't approve any ID.
    matches = MANIFEST.fullmatch(manifest_id)
    require(matches is not None and manifest_id.endswith("-iphone-watch-moment-attest"))
    version, build = matches.groups()
    require(int(build) > 40587)
    verify_binding(manifest, manifest_id=manifest_id, source_sha=candidate_sha, source_repository=REPOSITORY,
                   device="iphone", repository_id=PRIVATE_REPOSITORY_ID, asset_id=artifact_id,
                   checksum=artifact_sha256, operation="signed_host_receipt_only")
    return _watch_plan(manifest=manifest, version=version, build=build, nested_watch_info=nested_watch_info,
                       selected_profile=selected_profile, selected_profile_sha256=selected_profile_sha256,
                       expected_watch_udid=expected_watch_udid, signing_identity_sha1=signing_identity_sha1, now=now)


def _watch_plan(*, manifest, version, build, nested_watch_info, selected_profile, selected_profile_sha256,
                expected_watch_udid, signing_identity_sha1, now):
    """Shared profile checks after either protected path has verified its own release binding."""
    constraints = manifest.get("deployment_constraints")
    require(isinstance(constraints, dict) and constraints.get("dispatch_now") == [])
    plan = constraints.get(ROLE_KEY)
    require(isinstance(plan, dict) and set(plan) == PLAN_KEYS)
    require(plan == {"role": "watch_moment_alert", "operation": "signed_host_receipt_only", "target_device": "iphone",
                     "paired_watch_validation": "required", "bundle_id": WATCH, "team_id": TEAM, "signed_build": build,
                     "apns_environment": "sandbox", "app_attest_environment": "development",
                     "selected_watch_profile_sha256": selected_profile_sha256,
                     "selected_watch_signing_leaf_sha1": signing_identity_sha1}
            and valid(PROFILE_SHA, selected_profile_sha256))
    apple_sources = [x for x in manifest.get("repositories", []) if x.get("repository") == REPOSITORY]
    require(len(apple_sources) == 1 and apple_sources[0].get("version") == version
            and str(apple_sources[0].get("build_number")) == build)
    require(isinstance(nested_watch_info, dict) and nested_watch_info.get("CFBundleIdentifier") == WATCH
            and nested_watch_info.get("WKCompanionAppBundleIdentifier") == PHONE
            and nested_watch_info.get("CFBundleVersion") == build
            and nested_watch_info.get("CFBundleShortVersionString") == version
            and nested_watch_info.get("CFBundleSupportedPlatforms") == ["WatchOS"]
            and "NSExtension" not in nested_watch_info
            and CAPABILITY not in nested_watch_info and ATTEST_REALM not in nested_watch_info)
    require(isinstance(selected_profile, dict) and selected_profile.get("TeamIdentifier") == [TEAM]
            and isinstance(expected_watch_udid, str) and bool(expected_watch_udid)
            and isinstance(selected_profile.get("ProvisionedDevices"), list)
            and len(selected_profile["ProvisionedDevices"]) == 1
            and isinstance(selected_profile["ProvisionedDevices"][0], str)
            and selected_profile["ProvisionedDevices"][0].lower() == expected_watch_udid.lower()
            and valid(r"[0-9a-f]{40}", signing_identity_sha1)
            and any(hashlib.sha1(cert).hexdigest() == signing_identity_sha1
                    for cert in selected_profile.get("DeveloperCertificates", []) if isinstance(cert, bytes)))
    expiry = selected_profile.get("ExpirationDate")
    require(isinstance(expiry, datetime) and isinstance(now, datetime) and now.tzinfo is not None)
    if expiry.tzinfo is None:
        expiry = expiry.replace(tzinfo=timezone.utc)
    require(expiry > now)
    grants = selected_profile.get("Entitlements")
    require(isinstance(grants, dict) and _identity(grants) and grants.get("get-task-allow") is True
            and grants.get("aps-environment") == "development" and ATTEST_OPT_IN not in grants
            and grants.get(APP_GROUPS) == [APP_GROUP])
    realm = grants.get(APP_ATTEST)
    require(realm == "development" or isinstance(realm, list)
            and len(realm) in (1, 2) and len(set(realm)) == len(realm)
            and "development" in realm and set(realm) <= {"development", "production"})
    return {
        "marker_updates": {CAPABILITY: "watch_moment_app_attest_v1", ATTEST_REALM: "development"},
        "expected_signed_entitlement_updates": {"aps-environment": "development", APP_ATTEST: "development"},
    }


def _stable_file_stat(value):
    # A legitimate read can update atime. Preserve identity, all relevant
    # mutation times and file metadata, without comparing access time.
    return (
        value.st_dev, value.st_ino, value.st_mode, value.st_uid, value.st_gid,
        value.st_nlink, value.st_size, value.st_mtime_ns, value.st_ctime_ns,
        getattr(value, "st_flags", None),
    )


def _read_regular(path, maximum):
    probe = path.lstat()
    require(stat.S_ISREG(probe.st_mode) and 1 <= probe.st_size <= maximum)
    expected = _stable_file_stat(probe)
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as stream:
        require(_stable_file_stat(os.fstat(stream.fileno())) == expected)
        data = stream.read(maximum + 1)
        require(len(data) == probe.st_size and _stable_file_stat(os.fstat(stream.fileno())) == expected
                and _stable_file_stat(path.lstat()) == expected)
        return data


def read_plan(*, manifest_path: Path, approved_phone_app: Path, approved_watch_app: Path,
              profile_path: Path, **approved_coordinates):
    """Read matched profile bytes and plist without staging/signing anything."""
    watch_directory = approved_phone_app / "Watch"
    require(approved_phone_app.is_dir() and not approved_phone_app.is_symlink()
            and watch_directory.is_dir() and not watch_directory.is_symlink()
            and approved_watch_app.parent == watch_directory and approved_watch_app.suffix == ".app"
            and approved_watch_app.is_dir() and not approved_watch_app.is_symlink())
    blob = _read_regular(profile_path, 1_048_576)
    readback = subprocess.run(["/usr/bin/security", "cms", "-D"], check=True,
                              input=blob, capture_output=True, timeout=10)
    return make_plan(manifest_bytes=_read_regular(manifest_path, 64 * 1024),
                     nested_watch_info=plistlib.loads(_read_regular(approved_watch_app / "Info.plist", 128 * 1024)),
                     selected_profile=plistlib.loads(readback.stdout),
                     selected_profile_sha256=hashlib.sha256(blob).hexdigest(),
                     **approved_coordinates)
