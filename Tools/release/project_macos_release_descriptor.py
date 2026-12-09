"""Read-only, unhooked Mac development catalog evidence for the native alert host."""

from datetime import datetime, timezone
from pathlib import Path
import plistlib
import subprocess

from project_push_release_descriptor import KIND, MAX_SAFE_INTEGER
from protected_watch_moment_relay import verified_cms
from protected_watch_moment_signing_plan import _read_regular
from signed_iphone_host_receipt import (
    TREE_FORMAT, bounded_file_sha256, canonical, require, signed_tree_sha256, valid,
)
from signed_macos_widget_distribution import (
    MAC_APP, SIGNING_REQUIREMENT, TEAM_ID, read_macos_signing_leaf,
    validate_mac_alert_v2_shape, verify_hardened_runtime,
)

# Native Apple Development signing, not generic Developer ID notarization.
MAC_DEV_REQUIREMENT = SIGNING_REQUIREMENT + ' and certificate leaf[field.1.2.840.113635.100.6.1.2] exists'


def _read_mac_role(app):
    contents = app / "Contents"
    require(contents.is_dir() and not contents.is_symlink())
    subprocess.run(
        ["/usr/bin/codesign", "--verify", "--deep", "--strict", "-R", f"={MAC_DEV_REQUIREMENT}", app],
        check=True, capture_output=True,
    )
    signature = subprocess.run(["/usr/bin/codesign", "-d", "--verbose=4", app], check=True,
                               capture_output=True, text=True)
    verify_hardened_runtime(signature.stderr)
    raw_entitlements = subprocess.check_output(
        ["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", app], stderr=subprocess.PIPE,
    )
    info = plistlib.loads(_read_regular(contents / "Info.plist", 128 * 1024))
    entitlements = plistlib.loads(raw_entitlements)
    profile = verified_cms(_read_regular(contents / "embedded.provisionprofile", 1_048_576))
    leaf = read_macos_signing_leaf(app)
    return info, entitlements, profile, leaf


def inspect_development_macos_tree(app: Path, *, source_sha, workflow_sha, run_id, run_attempt, expires_at_ms, now_ms):
    """Measure a stable exact, privately staged signed Mac tree and alert executable.

    Production in the descriptor represents the required live App Attest
    realm for this separately defined CDhash/sandbox profile. It does not
    claim a scalar signed environment entitlement or genuine App Attest proof.
    """
    require(all(valid(r"[a-f0-9]{40}", value) for value in (source_sha, workflow_sha))
            and all(valid(r"[1-9][0-9]{0,19}", value) for value in (run_id, run_attempt))
            and type(now_ms) is int and type(expires_at_ms) is int
            and 0 < now_ms < expires_at_ms <= MAX_SAFE_INTEGER)
    before = signed_tree_sha256(app)
    info, grants, profile, leaf = _read_mac_role(app)
    require(all(type(value) is dict for value in (info, grants, profile)) and type(leaf) is bytes and bool(leaf))
    build = info.get("CFBundleVersion")
    require(valid(r"[1-9][0-9]{0,15}", build))
    validate_mac_alert_v2_shape(info, grants, profile.get("Entitlements"), build)
    require(grants.get("com.apple.security.app-sandbox") is True
            and grants.get("com.apple.security.application-groups") == ["group.dev.djconnect"])
    expiry = profile.get("ExpirationDate")
    require(isinstance(expiry, datetime))
    if expiry.tzinfo is None:
        expiry = expiry.replace(tzinfo=timezone.utc)
    expiry_ms = int(expiry.timestamp() * 1000)
    # A development profile provisions devices, but *which* devices are in
    # that profile is not a release catalog decision and is never exported.
    provisions = profile.get("ProvisionedDevices")
    require(profile.get("TeamIdentifier") == [TEAM_ID] and profile.get("Platform") == ["OSX"]
            and not profile.get("ProvisionsAllDevices", False)
            and type(provisions) is list and bool(provisions)
            and all(type(value) is str and bool(value) for value in provisions)
            and type(profile.get("DeveloperCertificates")) is list and leaf in profile["DeveloperCertificates"]
            and now_ms < expiry_ms and expires_at_ms <= expiry_ms)
    executable_dir = app / "Contents" / "MacOS"
    name = info.get("CFBundleExecutable")
    require(executable_dir.is_dir() and not executable_dir.is_symlink() and valid(r"[A-Za-z0-9_-]+", name))
    executable = bounded_file_sha256(executable_dir / name, 134_217_728)
    after = signed_tree_sha256(app)
    require(before == after)
    return (canonical({
        "schema_version": 1, "kind": KIND, "profile": "macos_internal", "platform": "macos",
        "bundle_id": MAC_APP, "team_id": TEAM_ID, "build": build, "source_sha": source_sha,
        "signed_artifact_sha256": after, "signed_executable_sha256": executable,
        "artifact_format": TREE_FORMAT, "distribution": "development", "apns_environment": "sandbox",
        "app_attest_environment": "production", "app_attest_signing_shape": "mac_cdhash_no_environment",
        "roles": ["ask_dj", "moments"], "expires_at_ms": expires_at_ms,
    }),)
