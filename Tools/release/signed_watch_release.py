"""Read-only, optional Watch role evidence from an already approved signed app.

The caller owns immutable artifact/workflow provenance and supplies the expected
source and staged parent tree. These descriptors are static signed export facts:
they cannot register a Watch, verify a live App Attest key, grant consent, or send
a push. No path, profile contents, certificate identifier or token is emitted.
"""

import plistlib
import subprocess
from pathlib import Path

from signed_iphone_host_receipt import (
    APP_ATTEST, BUNDLE_ID, InvalidReceipt, bounded_file_sha256, read_signed_host,
    signed_executable_sha256, signed_tree_sha256, valid,
)

TEAM = "ZEML4LPXH4"
WATCH = "dev.djconnect.ios.watch"
EXTENSION = "dev.djconnect.ios.watch.complications"
WIDGETKIT_POINT = "com.apple.widgetkit-extension"
WIDGET_KIND = "DJConnectComplication"
APP_GROUP = "group.dev.djconnect"
GROUPS = "com.apple.security.application-groups"
APNS = "aps-environment"
APNS_INFO = "DJConnectInternalAPNSEnvironment"
MOMENTS_CAPABILITY = "DJConnectProtectedWatchMomentsFirstKey"
MOMENTS_ATTEST_INFO = "DJConnectProtectedWatchMomentsAppAttestEnvironment"
MOMENTS_ROLE = "watch_moment_app_attest_v1"
REALMS = {"development": ("development", "sandbox"), "testflight": ("production", "production")}


class InvalidWatchRelease(InvalidReceipt):
    """Bounded diagnostic; never expose native paths or raw signing stderr."""


def _need(condition):
    if not condition:
        raise InvalidWatchRelease("Signed Watch release evidence unavailable")


def _identity(entitlements, bundle):
    return (
        entitlements.get("com.apple.developer.team-identifier") == TEAM
        and entitlements.get("application-identifier") == f"{TEAM}.{bundle}"
    )


def _read_signed(bundle, identifier):
    _need(bundle.is_dir() and not bundle.is_symlink())
    info_path = bundle / "Info.plist"
    _need(info_path.is_file() and not info_path.is_symlink())
    return read_signed_host(bundle, signing_requirement=(
        f'anchor apple generic and identifier "{identifier}" '
        f'and certificate leaf[subject.OU] = "{TEAM}"'
    ))


def _contains(value, expected):
    return value == expected or isinstance(value, list) and expected in value


def _profile_facts(bundle, identifier, realm, distribution):
    path = bundle / "embedded.mobileprovision"
    if not path.exists() and not path.is_symlink():
        _need(distribution == "testflight")
        return None, None
    pin = bounded_file_sha256(path, 1_048_576)
    raw = subprocess.run(
        ["/usr/bin/security", "cms", "-D", "-i", path], check=True,
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=15,
    ).stdout
    _need(0 < len(raw) <= 1_048_576)
    profile = plistlib.loads(raw)
    _need(isinstance(profile, dict) and profile.get("TeamIdentifier") == [TEAM])
    grants = profile.get("Entitlements")
    _need(isinstance(grants, dict) and _identity(grants, identifier)
          and _contains(grants.get(APNS), realm)
          and grants.get("get-task-allow", False) is (distribution == "development")
          and isinstance(grants.get(GROUPS), list) and APP_GROUP in grants[GROUPS])
    _need(bounded_file_sha256(path, 1_048_576) == pin)
    return pin, grants


def _one_bundle(directory, suffix):
    _need(directory.is_dir() and not directory.is_symlink())
    candidates = sorted(directory.glob(f"*{suffix}"))
    _need(len(candidates) == 1 and candidates[0].is_dir() and not candidates[0].is_symlink())
    return candidates[0]


def _bundle_facts(bundle, identifier, build, distribution, realm, apns, role):
    info, grants = _read_signed(bundle, identifier)
    _need(info.get("CFBundleIdentifier") == identifier and info.get("CFBundleVersion") == build
          and info.get("CFBundleSupportedPlatforms") == ["WatchOS"]
          and info.get(APNS_INFO) == realm and _identity(grants, identifier)
          and grants.get(APNS) == realm
          and grants.get("get-task-allow", False) is (distribution == "development")
          and isinstance(grants.get(GROUPS), list) and APP_GROUP in grants[GROUPS])
    profile_digest, profile_grants = _profile_facts(bundle, identifier, realm, distribution)
    descriptor = dict(
        platform="watchos", role=role, bundle_id=identifier, team_id=TEAM,
        application_identifier=f"{TEAM}.{identifier}", signed_build=build,
        distribution=distribution, aps_environment_entitlement=realm, apns_environment=apns,
        signed_executable_sha256=signed_executable_sha256(bundle, info), app_group=APP_GROUP,
    )
    if profile_digest:
        descriptor["signed_provisioning_profile_sha256"] = profile_digest
    return info, grants, profile_grants, descriptor


def read_signed_watch_release(
    parent_app: Path, *, source_sha: str, expected_source_sha: str, signed_build: str,
    distribution: str, signed_parent_tree_sha256: str,
):
    """Return qualified role facts only; absent host/attestation/roles stay absent.

    An exact Apple-built tree does not encode its Git revision. The trusted
    ordinary exporter must bind source (and the exported IPA SHA, if relevant)
    to this verified parent app before calling. The expected parent tree is
    re-read after child verification; a moved child or artifact is rejected.
    """
    try:
        _need(valid(r"[0-9a-f]{40}", source_sha) and source_sha == expected_source_sha
              and valid(r"[1-9][0-9]{0,15}", signed_build)
              and isinstance(distribution, str) and distribution in REALMS
              and valid(r"[0-9a-f]{64}", signed_parent_tree_sha256))
        realm, apns = REALMS[distribution]
        parent = Path(parent_app)
        _need(signed_tree_sha256(parent) == signed_parent_tree_sha256)
        parent_info, parent_grants = _read_signed(parent, BUNDLE_ID)
        _need(parent_info.get("CFBundleIdentifier") == BUNDLE_ID
              and parent_info.get("CFBundleVersion") == signed_build
              and parent_info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"]
              and parent_info.get(APNS_INFO) == realm and _identity(parent_grants, BUNDLE_ID)
              and parent_grants.get(APNS) == realm)
        watch_directory = parent / "Watch"
        result = {}
        if watch_directory.exists() or watch_directory.is_symlink():
            watch = _one_bundle(watch_directory, ".app")
            info, grants, profile, host = _bundle_facts(
                watch, WATCH, signed_build, distribution, realm, apns, "watch_widget_host",
            )
            _need(info.get("WKCompanionAppBundleIdentifier") == BUNDLE_ID and "NSExtension" not in info)
            attest = grants.get(APP_ATTEST)
            if attest is not None:
                _need(attest == realm and (profile is None or _contains(profile.get(APP_ATTEST), realm)))
                host.update(
                    app_attest_environment_entitlement=attest,
                    candidate_sha=source_sha,
                    signed_parent_tree_sha256=signed_parent_tree_sha256,
                    signed_host_tree_sha256=signed_tree_sha256(watch),
                )
            plugins = watch / "PlugIns"
            if plugins.exists() or plugins.is_symlink():
                extension = _one_bundle(plugins, ".appex")
                ext_info, _, _, ext = _bundle_facts(
                    extension, EXTENSION, signed_build, distribution, realm, apns, "watch_smart_stack_extension",
                )
                point = ext_info.get("NSExtension")
                _need(isinstance(point, dict) and point.get("NSExtensionPointIdentifier") == WIDGETKIT_POINT)
                if attest is not None:
                    # Widget kind is server policy, not a claimed observation of
                    # the compiled WidgetConfiguration or of device placement.
                    ext.update(
                        candidate_sha=source_sha, signed_parent_tree_sha256=signed_parent_tree_sha256,
                        host_bundle_id=WATCH, host_signed_executable_sha256=host["signed_executable_sha256"],
                        signed_extension_point=WIDGETKIT_POINT, policy_widget_kind=WIDGET_KIND,
                    )
                    result.update(watch_widget_host=host, watch_smart_stack_extension=ext)
            if attest is not None and info.get(MOMENTS_CAPABILITY) == MOMENTS_ROLE and info.get(MOMENTS_ATTEST_INFO) == realm:
                result["watch_moment_alert_host"] = {
                    **host, "role": "watch_moment_alert_host", "signed_capability": MOMENTS_ROLE,
                    "signed_app_attest_environment_marker": realm,
                }
        _need(signed_tree_sha256(parent) == signed_parent_tree_sha256)
        return result
    except (InvalidReceipt, OSError, subprocess.SubprocessError, ValueError, TypeError, OverflowError):
        raise InvalidWatchRelease("Signed Watch release evidence unavailable") from None
