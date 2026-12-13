"""Publish release-level signing evidence without physical device identifiers."""

import argparse
import hashlib
import os
import subprocess
from pathlib import Path

from signed_iphone_host_receipt import (
    APP_ATTEST,
    BUNDLE_ID,
    REPOSITORY,
    TREE_FORMAT,
    canonical,
    read_signed_host,
    require,
    signed_executable_sha256,
    signed_tree_sha256,
    valid,
)

TEAM_ID = "ZEML4LPXH4"
SIGNING_REQUIREMENT = f'anchor apple generic and certificate leaf[subject.OU] = "{TEAM_ID}"'
IOS_WIDGET = "dev.djconnect.ios.track-insight-widget"
WATCH_HOST = "dev.djconnect.ios.watch"
WATCH_WIDGET = "dev.djconnect.ios.watch.complications"
WIDGET_EXTENSION_POINT = "com.apple.widgetkit-extension"
IPA_FORMAT = "sha256-ipa-v1"
DISTRIBUTIONS = {
    "development": ("development", TREE_FORMAT),
    "testflight": ("production", IPA_FORMAT),
}


def build_receipt(metadata, info, entitlements, artifact_sha256, executable_sha256):
    require(metadata.get("repository") == REPOSITORY)
    distribution = metadata.get("distribution")
    require(distribution in DISTRIBUTIONS)
    environment, digest_format = DISTRIBUTIONS[distribution]
    require(info.get("CFBundleIdentifier") == BUNDLE_ID)
    require(info.get("DJConnectInternalAPNSEnvironment") == environment)
    require(info.get("NSSupportsLiveActivities") is True)
    activity_scope_key = "DJConnectOrdinaryActivityKitUpdateScope"
    activity_scope = info.get(activity_scope_key)
    require(activity_scope_key not in info or activity_scope == "neutral_existing_activity_v1")
    playback_scope_key = "DJConnectOrdinaryActivityPlaybackUpdateScope"
    playback_scope = info.get(playback_scope_key)
    require(playback_scope_key not in info or playback_scope == "private_existing_activity_playback_v1")

    build = info.get("CFBundleVersion")
    require(valid(r"[1-9][0-9]{0,15}", build))
    families = info.get("UIDeviceFamily")
    require(
        isinstance(families, list)
        and all(type(value) is int for value in families)
        and families in ([1], [2], [1, 2])
    )
    require(
        entitlements.get("com.apple.developer.team-identifier") == TEAM_ID
        and entitlements.get("application-identifier") == f"{TEAM_ID}.{BUNDLE_ID}"
        and entitlements.get("aps-environment") == environment
        and entitlements.get(APP_ATTEST) == environment
        and entitlements.get("get-task-allow", False) is (distribution == "development")
    )
    for key in ("candidate_sha", "relay_source_sha"):
        require(valid(r"[0-9a-f]{40}", metadata.get(key)))
    for key in ("run_id", "run_attempt"):
        require(valid(r"[1-9][0-9]{0,19}", metadata.get(key)))
    require(
        valid(r"[0-9a-f]{64}", artifact_sha256)
        and valid(r"[0-9a-f]{64}", executable_sha256)
    )
    payload = {
        key: metadata[key]
        for key in (
            "repository",
            "candidate_sha",
            "relay_source_sha",
            "run_id",
            "run_attempt",
            "distribution",
        )
    }
    payload.update(
        schema_version=1,
        kind="ordinary_host_wake_signed_distribution_v1",
        signed_bundle_id=BUNDLE_ID,
        signed_team_id=TEAM_ID,
        signed_bundle_build=build,
        signed_artifact_digest_format=digest_format,
        signed_artifact_sha256=artifact_sha256,
        signed_executable_sha256=executable_sha256,
        aps_environment_entitlement=environment,
        app_attest_environment_entitlement=environment,
        device_families=families,
    )
    if activity_scope is not None:
        payload["activitykit_update_scope"] = activity_scope
    if playback_scope is not None:
        payload["activitykit_playback_update_scope"] = playback_scope
    return {
        "payload": payload,
        "signed_environment_receipt_sha256": hashlib.sha256(
            canonical(payload)
        ).hexdigest(),
    }


def widget_target(info, entitlements, build, environment, bundle_id, executable_sha256):
    require(info.get("CFBundleIdentifier") == bundle_id)
    require(info.get("CFBundleVersion") == build)
    require(info.get("DJConnectInternalAPNSEnvironment") == environment)
    groups = entitlements.get("com.apple.security.application-groups")
    require(
        entitlements.get("com.apple.developer.team-identifier") == TEAM_ID
        and entitlements.get("application-identifier") == f"{TEAM_ID}.{bundle_id}"
        and entitlements.get("aps-environment") == environment
        and isinstance(groups, list) and "group.dev.djconnect" in groups
    )
    if bundle_id in (IOS_WIDGET, WATCH_WIDGET):
        extension = info.get("NSExtension")
        require(isinstance(extension, dict) and extension.get("NSExtensionPointIdentifier") == WIDGET_EXTENSION_POINT)
    require(valid(r"[0-9a-f]{64}", executable_sha256))
    return {"bundle_id": bundle_id, "executable_sha256": executable_sha256}


def read_widget_target(bundle, host, bundle_id, *, standalone_ipad=False):
    require(not bundle.is_symlink() and bundle.is_dir())
    info, grants = read_signed_host(bundle, signing_requirement=SIGNING_REQUIREMENT)
    if standalone_ipad:
        families = info.get("UIDeviceFamily")
        require(bundle_id == IOS_WIDGET and host["distribution"] == "development"
                and grants.get("get-task-allow") is True
                and type(families) is list and all(type(value) is int for value in families)
                and 2 in families and families == host["device_families"])
    return widget_target(
        info, grants, host["signed_bundle_build"], host["aps_environment_entitlement"], bundle_id,
        signed_executable_sha256(bundle, info),
    )


def only_bundle(directory, pattern):
    require(not directory.is_symlink() and directory.is_dir())
    matches = list(directory.glob(pattern))
    require(len(matches) == 1)
    return matches[0]


def widget_distribution(app, host_document, *, include_watch=True, standalone_ipad=False):
    host = host_document["payload"]
    plugins = app / "PlugIns"
    require(not plugins.is_symlink() and plugins.is_dir())
    options = {"standalone_ipad": True} if standalone_ipad else {}
    widget = read_widget_target(plugins / "DJConnectWidget.appex", host, IOS_WIDGET, **options)
    targets = [{
        "client_type": "ios",
        "device_families": host["device_families"],
        "host": {"bundle_id": BUNDLE_ID, "executable_sha256": host["signed_executable_sha256"]},
        "extension": widget,
    }]
    watch = app / "Watch"
    if include_watch and (watch.exists() or watch.is_symlink()):
        watch_host = only_bundle(watch, "*.app")
        watch_app = read_widget_target(watch_host, host, WATCH_HOST)
        watch_widget = read_widget_target(only_bundle(watch_host / "PlugIns", "*.appex"), host, WATCH_WIDGET)
        targets.append({"client_type": "watchos", "host": watch_app, "extension": watch_widget})
    require(not include_watch or host["distribution"] != "testflight" or len(targets) == 2)
    payload = {
        key: host[key]
        for key in ("repository", "run_id", "run_attempt", "relay_source_sha", "candidate_sha",
                    "distribution", "signed_team_id", "signed_bundle_build", "aps_environment_entitlement",
                    "signed_artifact_digest_format", "signed_artifact_sha256")
    }
    payload.update(
        schema_version=1,
        kind="native_widget_signed_distribution_v1",
        host_receipt_sha256=host_document["signed_environment_receipt_sha256"],
        widget_targets=targets,
    )
    return {
        "payload": payload,
        "signed_environment_receipt_sha256": hashlib.sha256(
            canonical(payload)
        ).hexdigest(),
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    parser.add_argument("receipt", type=Path)
    parser.add_argument("--distribution", choices=DISTRIBUTIONS, required=True)
    parser.add_argument("--ipa-sha256")
    parser.add_argument("--widget-receipt", type=Path)
    args = parser.parse_args()
    env = os.environ
    try:
        require((args.ipa_sha256 is not None) == (args.distribution == "testflight"))
        metadata = {
            "repository": env["GITHUB_REPOSITORY"],
            "relay_source_sha": env["GITHUB_SHA"],
            "run_id": env["GITHUB_RUN_ID"],
            "run_attempt": env["GITHUB_RUN_ATTEMPT"],
            "candidate_sha": env["CANDIDATE_SHA"],
            "distribution": args.distribution,
        }
        require(
            args.receipt.name
            == f'host-wake-signed-distribution-{metadata["run_id"]}-{metadata["run_attempt"]}.json'
        )
        info, entitlements = read_signed_host(args.app, signing_requirement=SIGNING_REQUIREMENT)
        executable_sha256 = signed_executable_sha256(args.app, info)
        artifact_sha256 = args.ipa_sha256 or signed_tree_sha256(args.app)
        document = build_receipt(
            metadata, info, entitlements, artifact_sha256, executable_sha256
        )
        if args.widget_receipt is not None:
            require(
                args.widget_receipt.name
                == f'native-widget-signed-distribution-{metadata["run_id"]}-{metadata["run_attempt"]}.json'
            )
            widget_document = widget_distribution(args.app, document)
            with args.widget_receipt.open("xb") as output:
                output.write(canonical(widget_document) + b"\n")
        with args.receipt.open("xb") as output:
            output.write(canonical(document) + b"\n")
    except (KeyError, ValueError, OSError, RuntimeError, subprocess.SubprocessError):
        raise SystemExit("Protected mobile signing evidence unavailable") from None


if __name__ == "__main__":
    main()
