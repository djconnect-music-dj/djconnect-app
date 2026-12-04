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
        info, entitlements = read_signed_host(
            args.app,
            signing_requirement=f'anchor apple generic and certificate leaf[subject.OU] = "{TEAM_ID}"',
        )
        executable_sha256 = signed_executable_sha256(args.app, info)
        artifact_sha256 = args.ipa_sha256 or signed_tree_sha256(args.app)
        document = build_receipt(
            metadata, info, entitlements, artifact_sha256, executable_sha256
        )
        with args.receipt.open("xb") as output:
            output.write(canonical(document) + b"\n")
    except (KeyError, ValueError, OSError, RuntimeError, subprocess.SubprocessError):
        raise SystemExit("Protected mobile signing evidence unavailable") from None


if __name__ == "__main__":
    main()
