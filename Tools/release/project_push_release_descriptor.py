"""Inert reference projection of signed Apple release evidence.

No workflow calls this module. It cannot grant an endorsement, choose a signing
identity, publish, or activate a push. Call the public development reader only
on the private final signed app tree of a protected release job. The TestFlight
projection is not an ingestion entry point: final IPA extraction and binding
must be independently qualified before exposing it.
"""

import hashlib
from pathlib import Path

from signed_host_distribution import (
    BUNDLE_ID, DISTRIBUTIONS, IOS_WIDGET, SIGNING_REQUIREMENT, TEAM_ID, WATCH_HOST, WATCH_WIDGET, build_receipt,
    read_signed_host, signed_executable_sha256, signed_tree_sha256, widget_distribution,
)
from signed_iphone_host_receipt import REPOSITORY, canonical, require, valid

DOMAIN = "DJC-APPLE-PROJECT-PUSH-RELEASE-V1"
KIND = "apple_project_push_release_v1"
MAX_SAFE_INTEGER = 9_007_199_254_740_991
DIGEST = r"[a-f0-9]{64}"
HOST_FIELDS = frozenset({
    "candidate_sha", "relay_source_sha", "repository", "run_id", "run_attempt", "distribution",
    "schema_version", "kind", "signed_bundle_id", "signed_team_id", "signed_bundle_build",
    "signed_artifact_digest_format", "signed_artifact_sha256", "signed_executable_sha256",
    "aps_environment_entitlement", "app_attest_environment_entitlement", "device_families",
})
SCOPES = {
    "activitykit_update_scope": "neutral_existing_activity_v1",
    "activitykit_playback_update_scope": "private_existing_activity_playback_v1",
}
PLAYBACK_FIELD = "activitykit_playback_update_scope"
PRIVATE_PLAYBACK_SCOPE = SCOPES[PLAYBACK_FIELD]
WIDGET_SHARED = frozenset({
    "candidate_sha", "relay_source_sha", "repository", "run_id", "run_attempt", "distribution",
    "signed_team_id", "signed_bundle_build", "aps_environment_entitlement",
    "signed_artifact_digest_format", "signed_artifact_sha256",
})


def _receipt(document):
    require(type(document) is dict and set(document) == {"payload", "signed_environment_receipt_sha256"})
    payload = document["payload"]
    require(type(payload) is dict and
            hashlib.sha256(canonical(payload)).hexdigest() == document["signed_environment_receipt_sha256"])
    return payload


def _mobile_projection(host_document, *, expires_at_ms, now_ms, widgets=None, require_playback_role=False, require_mobile_widget=False, require_watch_widget=False):
    """Project outputs of the existing verified readers, never arbitrary receipts."""
    host = _receipt(host_document)
    require(HOST_FIELDS <= host.keys() <= HOST_FIELDS | SCOPES.keys())
    require(all(key not in host or host[key] == expected for key, expected in SCOPES.items()))
    require(host["schema_version"] == 1 and host["kind"] == "ordinary_host_wake_signed_distribution_v1"
            and host["repository"] == REPOSITORY and host["signed_bundle_id"] == BUNDLE_ID
            and host["signed_team_id"] == TEAM_ID and host["distribution"] in DISTRIBUTIONS
            and valid(r"[1-9][0-9]{0,15}", host["signed_bundle_build"])
            and all(valid(r"[a-f0-9]{40}", host[key]) for key in ("candidate_sha", "relay_source_sha"))
            and all(valid(r"[1-9][0-9]{0,19}", host[key]) for key in ("run_id", "run_attempt"))
            and all(valid(DIGEST, host[key]) for key in ("signed_artifact_sha256", "signed_executable_sha256"))
            and type(now_ms) is int and type(expires_at_ms) is int and 0 < now_ms < expires_at_ms <= MAX_SAFE_INTEGER)
    realm, artifact_format = DISTRIBUTIONS[host["distribution"]]
    require(host["aps_environment_entitlement"] == realm == host["app_attest_environment_entitlement"]
            and host["signed_artifact_digest_format"] == artifact_format)
    families = host["device_families"]
    require(type(families) is list and all(type(value) is int for value in families)
            and families in ([1], [2], [1, 2]))
    platforms = tuple("ios" if family == 1 else "ipados" for family in families)
    require(type(require_playback_role) is bool)
    if require_playback_role:
        require(host.get(PLAYBACK_FIELD) == PRIVATE_PLAYBACK_SCOPE)
    public = host["distribution"] == "testflight"
    base = {
        "schema_version": 1,
        "kind": KIND,
        "profile": "ios_testflight" if public else "ios_internal",
        "bundle_id": BUNDLE_ID,
        "team_id": TEAM_ID,
        "build": host["signed_bundle_build"],
        "source_sha": host["candidate_sha"],
        "signed_artifact_sha256": host["signed_artifact_sha256"],
        "signed_executable_sha256": host["signed_executable_sha256"],
        "artifact_format": artifact_format,
        "distribution": host["distribution"],
        "apns_environment": "production" if public else "sandbox",
        "app_attest_environment": realm,
        "app_attest_signing_shape": realm,
        "roles": ["ask_dj", "moments"],
        "expires_at_ms": expires_at_ms,
    }
    playback = {PLAYBACK_FIELD: PRIVATE_PLAYBACK_SCOPE, "roles": ["ask_dj", "live_activity", "moments"]} if require_playback_role else {}
    out = [canonical(base | playback | {"platform": platform}) for platform in platforms]
    require(type(require_mobile_widget) is bool)
    if require_mobile_widget:
        require(not public and widgets is not None and 2 in families)
    if require_watch_widget:
        require(require_mobile_widget and not public and 1 in families)
    if widgets is not None:
        payload = _receipt(widgets)
        require(set(payload) == WIDGET_SHARED | {"schema_version", "kind", "host_receipt_sha256", "widget_targets"}
                and payload["schema_version"] == 1 and payload["kind"] == "native_widget_signed_distribution_v1"
                and all(payload[key] == host[key] for key in WIDGET_SHARED)
                and payload["host_receipt_sha256"] == host_document["signed_environment_receipt_sha256"])
        targets = payload["widget_targets"]
        require(type(targets) is list and all(type(target) is dict for target in targets))
        mobile = [target for target in targets if target.get("client_type") == "ios"]
        require(len(mobile) == 1 and (not require_mobile_widget or len(targets) == 1 + int(require_watch_widget)))
        target = mobile[0]
        require(set(target) == {"client_type", "device_families", "host", "extension"}
                and target["device_families"] == families
                and target["host"] == {"bundle_id": BUNDLE_ID, "executable_sha256": host["signed_executable_sha256"]})
        extension = target["extension"]
        require(type(extension) is dict and set(extension) == {"bundle_id", "executable_sha256"}
                and extension["bundle_id"] == IOS_WIDGET and valid(DIGEST, extension["executable_sha256"])
                and extension["executable_sha256"] != host["signed_executable_sha256"])
        if public or require_mobile_widget:
            out.extend(canonical(base | {
                "profile": "ios_widget_testflight" if public else "ios_widget_internal", "platform": platform, "roles": ["widgetkit"],
                "extension_bundle_id": IOS_WIDGET, "extension_executable_sha256": extension["executable_sha256"],
            }) for platform in platforms)
        if require_watch_widget:
            watches = [target for target in targets if target.get("client_type") == "watchos"]
            require(len(watches) == 1 and set(watches[0]) == {"client_type", "host", "extension"})
            watch, complication = watches[0]["host"], watches[0]["extension"]
            require(all(type(role) is dict and set(role) == {"bundle_id","executable_sha256"}
                        and valid(DIGEST, role["executable_sha256"]) for role in (watch, complication)))
            require(watch["bundle_id"] == WATCH_HOST and complication["bundle_id"] == WATCH_WIDGET
                    and len({host["signed_executable_sha256"], extension["executable_sha256"],
                             watch["executable_sha256"], complication["executable_sha256"]}) == 4)
            out.append(canonical(base | {
                "profile": "watch_widget_internal", "platform": "watchos", "bundle_id": WATCH_HOST,
                "roles": ["watch_smart_stack"], "signed_executable_sha256": watch["executable_sha256"],
                "extension_bundle_id": WATCH_WIDGET, "extension_executable_sha256": complication["executable_sha256"],
            }))
    return tuple(out)


def profile_and_leaf_expiry_ms(profile, leaf) -> int:
    """Return the earlier verified profile or signing leaf deadline."""
    from datetime import datetime, timezone
    import subprocess

    def expiry_ms(date):
        require(isinstance(date, datetime))
        if date.tzinfo is None:
            date = date.replace(tzinfo=timezone.utc)
        return int(date.timestamp() * 1000)

    certificates = profile.get("DeveloperCertificates")
    require(profile.get("TeamIdentifier") == [TEAM_ID] and type(certificates) is list and leaf in certificates)
    end = subprocess.check_output(
        ["/usr/bin/openssl", "x509", "-inform", "DER", "-noout", "-enddate"],
        input=leaf, stderr=subprocess.DEVNULL, timeout=10,
    ).decode("ascii").strip()
    require(end.startswith("notAfter="))
    certificate_expiry = datetime.strptime(end.removeprefix("notAfter="), "%b %d %H:%M:%S %Y GMT")
    return min(expiry_ms(profile.get("ExpirationDate")), expiry_ms(certificate_expiry))


def signed_mobile_release_expiry(app: Path, *, now_ms: int, paired_target: bool) -> int:
    """Bound published mobile provenance by the exact installed signing material."""
    from protected_watch_moment_relay import app_targets, verified_cms
    from protected_watch_moment_signing_plan import _read_regular
    from signed_macos_widget_distribution import read_macos_signing_leaf

    if paired_target:
        watch, widgets = app_targets(app)
        bundles = [app, watch, *(bundle for bundle, _ in widgets)]
    else:
        plugins = app / "PlugIns"
        require(plugins.is_dir() and not plugins.is_symlink())
        bundles = [app, plugins / "DJConnectWidget.appex"]

    expiries = []
    for bundle in bundles:
        require(bundle.is_dir() and not bundle.is_symlink())
        profile = verified_cms(_read_regular(bundle / "embedded.mobileprovision", 1_048_576))
        expiry = profile_and_leaf_expiry_ms(profile, read_macos_signing_leaf(bundle))
        expiries.append(expiry)
    deadline = min(expiries)
    require(now_ms < deadline <= MAX_SAFE_INTEGER)
    return deadline


def inspect_development_mobile_tree(app: Path, *, source_sha, workflow_sha, run_id, run_attempt, expires_at_ms, now_ms, require_playback_role=False, require_mobile_widget=False, paired_target=False):
    """Inspect an exact private iOS development signing output, without writing."""
    before = signed_tree_sha256(app)
    info, entitlements = read_signed_host(app, signing_requirement=SIGNING_REQUIREMENT)
    executable = signed_executable_sha256(app, info)
    after = signed_tree_sha256(app)
    require(before == after)
    host = build_receipt({
        "repository": REPOSITORY, "candidate_sha": source_sha, "relay_source_sha": workflow_sha,
        "run_id": run_id, "run_attempt": run_attempt, "distribution": "development",
    }, info, entitlements, after, executable)
    widgets = None
    if require_mobile_widget:
        watch = app / "Watch"
        if paired_target:
            from protected_watch_moment_relay import app_targets
            require(paired_target is True and require_playback_role)
            watch_app, _ = app_targets(app)
            _, watch_entitlements = read_signed_host(watch_app, signing_requirement=SIGNING_REQUIREMENT)
            require(watch_entitlements.get("com.apple.developer.devicecheck.appattest-environment") == "development")
        else:
            require(not watch.exists() and not watch.is_symlink())
        groups = entitlements.get("com.apple.security.application-groups")
        require(type(groups) is list and "group.dev.djconnect" in groups)
        widgets = widget_distribution(app, host, include_watch=paired_target, standalone_ipad=True)
        require(signed_tree_sha256(app) == before)
    return _mobile_projection(host, expires_at_ms=expires_at_ms, now_ms=now_ms,
                              widgets=widgets, require_mobile_widget=require_mobile_widget,
                              require_playback_role=require_playback_role, require_watch_widget=paired_target)


def project_verified_watch_moments(app, stack, candidate, *, workflow_sha, run_id, run_attempt):
    """Project the paired signer's exact post-signing verification result."""
    from protected_watch_moment_evidence import FACTS_KEYS
    from protected_watch_moment_relay import app_targets

    require(type(candidate) is dict and set(candidate) == {"candidate_evidence", "policy_projection"})
    proof = candidate["candidate_evidence"]
    policy = candidate["policy_projection"]
    require(type(proof) is dict and type(policy) is dict
            and set(proof) == set(FACTS_KEYS) | {"kind", "schema_version", "platform", "bundle_id", "team_id",
                "signed_build", "distribution", "apns_environment", "aps_environment_entitlement",
                "app_attest_environment_entitlement", "signed_artifact_sha256", "signed_provisioning_profile_sha256",
                "signed_executable_sha256"}
            and policy.get("protected_release_receipt_sha256") == hashlib.sha256(canonical(proof)).hexdigest())
    watch, _ = app_targets(app)
    require(proof["kind"] == "ordinary_watch_moment_signed_distribution_v1"
            and proof["schema_version"] == 1 and proof["repository"] == REPOSITORY
            and proof["relay_source_sha"] == workflow_sha and proof["run_id"] == run_id
            and proof["run_attempt"] == run_attempt
            and proof["candidate_sha"] == stack["source_sha"]
            and proof["signed_build"] == stack["build"] and proof["team_id"] == TEAM_ID
            and proof["platform"] == "watchos" and proof["bundle_id"] == WATCH_HOST
            and proof["distribution"] == "development" and proof["apns_environment"] == "sandbox"
            and proof["aps_environment_entitlement"] == proof["app_attest_environment_entitlement"] == "development"
            and proof["signed_artifact_sha256"] == signed_tree_sha256(watch)
            and proof["signed_artifact_sha256"] != stack["signed_artifact_sha256"]
            and proof["signed_executable_sha256"] == stack["signed_executable_sha256"])
    return canonical({key: value for key, value in stack.items()
                      if key not in {"extension_bundle_id", "extension_executable_sha256"}} | {
        "profile": "watch_moments_internal", "roles": ["watch_moments"],
        "signed_artifact_sha256": proof["signed_artifact_sha256"],
        "signed_capability": "watch_moment_app_attest_v1",
        "signed_app_attest_environment_marker": "development",
    })


def provenance_bytes(canonical_descriptor: bytes) -> bytes:
    """Domain-separated bytes to endorse; this operation is not an endorsement."""
    return canonical([DOMAIN, canonical_descriptor.decode("ascii")])
