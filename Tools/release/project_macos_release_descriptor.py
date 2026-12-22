"""Read-only, unhooked Mac development catalog evidence for the native alert host."""

from datetime import datetime, timezone
from pathlib import Path
import plistlib
import subprocess

from project_push_release_descriptor import KIND, MAX_SAFE_INTEGER, profile_and_leaf_expiry_ms
from protected_watch_moment_relay import verified_cms
from protected_watch_moment_signing_plan import _read_regular
from signed_iphone_host_receipt import (
    TREE_FORMAT, bounded_file_sha256, canonical, require, signed_tree_sha256, valid,
)
from signed_macos_widget_distribution import (
    APP_ATTEST, APP_ID, MAC_APP, MAC_APS, MAC_APP_ATTEST_OPT_IN, MAC_WIDGET, SIGNING_REQUIREMENT,
    TEAM, TEAM_ID, read_macos_signing_leaf,
    MAC_PROJECT_PROFILE, validate_mac_alert_v2_shape, verify_hardened_runtime,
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
    return info, entitlements, profile, leaf, signature.stderr


def _host_cdhash(signature):
    """App Attest identifies the signed host's full SHA256 CodeDirectory."""
    lines = signature.splitlines()
    hashes = [line for line in lines if line.startswith("CandidateCDHashFull sha256=")]
    require(len(hashes) == 1 and "Hash type=sha256 size=32" in lines)
    digest = hashes[0].split("=", 1)[1]
    require(valid(r"[a-f0-9]{64}", digest) and "CDHash=" + digest[:40] in lines)
    return digest


def _read_mac_widget_role(widget):
    contents = widget / "Contents"
    require(contents.is_dir() and not contents.is_symlink())
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "-R", f"={MAC_DEV_REQUIREMENT}", widget],
                   check=True, capture_output=True)
    raw = subprocess.check_output(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", widget],
                                  stderr=subprocess.PIPE)
    return (plistlib.loads(_read_regular(contents / "Info.plist", 128 * 1024)), plistlib.loads(raw),
            verified_cms(_read_regular(contents / "embedded.provisionprofile", 1_048_576)), read_macos_signing_leaf(widget))


def _widget_executable(app, *, host_leaf, build, now_ms, expires_at_ms, host_executable):
    plugins = app / "Contents" / "PlugIns"
    widget = plugins / "DJConnectWidget.appex"
    require(plugins.is_dir() and not plugins.is_symlink() and widget.is_dir() and not widget.is_symlink())
    info, rights, profile, leaf = _read_mac_widget_role(widget)
    require(all(type(value) is dict for value in (info, rights, profile))
            and type(leaf) is bytes and bool(leaf) and leaf == host_leaf)
    extension = info.get("NSExtension")
    require(info.get("CFBundleIdentifier") == MAC_WIDGET and info.get("CFBundleVersion") == build
            and info.get("CFBundlePackageType") == "XPC!" and info.get("CFBundleSupportedPlatforms") == ["MacOSX"]
            and type(extension) is dict and extension.get("NSExtensionPointIdentifier") == "com.apple.widgetkit-extension")
    granted = profile.get("Entitlements")
    require(type(granted) is dict)
    for evidence in (rights, granted):
        require(evidence.get(APP_ID) == f"{TEAM_ID}.{MAC_WIDGET}" and evidence.get(TEAM) == TEAM_ID
                and evidence.get(MAC_APS) == "development" and APP_ATTEST not in evidence
                and MAC_APP_ATTEST_OPT_IN not in evidence)
    # Apple can include the team's wildcard in the provisioning envelope.
    # The executable itself must still request only the DJConnect group.
    groups = "com.apple.security.application-groups"
    exact = ["group.dev.djconnect"]
    team_scope = [f"{TEAM_ID}.*"]
    require(rights.get(groups) == exact
            and granted.get(groups) in (exact, exact + team_scope, team_scope + exact))
    require(rights.get("com.apple.security.app-sandbox") is True and not any(rights.get(key, False) for key in (
        "get-task-allow", "com.apple.security.get-task-allow", "com.apple.security.cs.disable-library-validation",
        "com.apple.security.cs.allow-dyld-environment-variables", "com.apple.security.cs.allow-unsigned-executable-memory")))
    expiry, provisions = profile.get("ExpirationDate"), profile.get("ProvisionedDevices")
    require(isinstance(expiry, datetime) and profile.get("TeamIdentifier") == [TEAM_ID]
            and profile.get("Platform") == ["OSX"] and not profile.get("ProvisionsAllDevices", False)
            and type(provisions) is list and bool(provisions)
            and all(type(value) is str and bool(value) for value in provisions)
            and type(profile.get("DeveloperCertificates")) is list and leaf in profile["DeveloperCertificates"])
    if expiry.tzinfo is None:
        expiry = expiry.replace(tzinfo=timezone.utc)
    expiry_ms = int(expiry.timestamp() * 1000)
    require(now_ms < expiry_ms and expires_at_ms <= expiry_ms)
    executable_dir = widget / "Contents" / "MacOS"
    name = info.get("CFBundleExecutable")
    require(executable_dir.is_dir() and not executable_dir.is_symlink() and valid(r"[A-Za-z0-9_-]+", name))
    digest = bounded_file_sha256(executable_dir / name, 134_217_728)
    require(digest != host_executable)
    return digest


def signed_macos_release_expiry(app: Path, *, now_ms: int) -> int:
    """Read the exact signed Mac host and its WidgetKit extension's deadlines."""
    plugin = app / "Contents" / "PlugIns"
    widget = plugin / "DJConnectWidget.appex"
    require(plugin.is_dir() and not plugin.is_symlink() and widget.is_dir() and not widget.is_symlink())
    _, _, host_profile, host_leaf, _ = _read_mac_role(app)
    _, _, widget_profile, widget_leaf = _read_mac_widget_role(widget)
    require(type(host_leaf) is bytes and bool(host_leaf) and host_leaf == widget_leaf)
    deadline = min(profile_and_leaf_expiry_ms(host_profile, host_leaf),
                   profile_and_leaf_expiry_ms(widget_profile, widget_leaf))
    require(now_ms < deadline <= MAX_SAFE_INTEGER)
    return deadline


def inspect_development_macos_tree(app: Path, *, source_sha, workflow_sha, run_id, run_attempt, expires_at_ms,
                                   now_ms, require_widget_role=False):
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
    info, grants, profile, leaf, signature = _read_mac_role(app)
    require(all(type(value) is dict for value in (info, grants, profile)) and type(leaf) is bytes and bool(leaf))
    build = info.get("CFBundleVersion")
    require(valid(r"[1-9][0-9]{0,15}", build))
    validate_mac_alert_v2_shape(info, grants, profile.get("Entitlements"), build, expected_profile=MAC_PROJECT_PROFILE)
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
    require(type(require_widget_role) is bool)
    widget = None
    if require_widget_role:
        require(info.get("CFBundleSupportedPlatforms") == ["MacOSX"])
        widget = _widget_executable(app, host_leaf=leaf, build=build, now_ms=now_ms,
                                    expires_at_ms=expires_at_ms, host_executable=executable)
    after = signed_tree_sha256(app)
    require(before == after)
    row = {
        "schema_version": 1, "kind": KIND, "profile": "macos_internal", "platform": "macos",
        "bundle_id": MAC_APP, "team_id": TEAM_ID, "build": build, "source_sha": source_sha,
        "signed_artifact_sha256": after, "signed_executable_sha256": executable,
        "artifact_format": TREE_FORMAT, "distribution": "development", "apns_environment": "sandbox",
        "app_attest_environment": "production", "app_attest_signing_shape": "mac_cdhash_no_environment",
        "roles": ["ask_dj", "moments"], "expires_at_ms": expires_at_ms,
    }
    if widget is None:
        return (canonical(row),)
    return (canonical(row), canonical(row | {
        "profile": "macos_widget_internal", "roles": ["widgetkit"],
        "mac_cdhash_sha256": _host_cdhash(signature),
        "extension_bundle_id": MAC_WIDGET, "extension_executable_sha256": widget,
    }))
