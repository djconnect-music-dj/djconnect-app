"""Publish fixed-role signing evidence for the protected macOS WidgetKit build."""

import argparse
import hashlib
import json
import os
import subprocess
import sys
from pathlib import Path

from signed_host_distribution import SIGNING_REQUIREMENT, TEAM_ID
from signed_iphone_host_receipt import REPOSITORY, canonical, require, valid

MAC_APP = "dev.djconnect.mac"
MAC_WIDGET = "dev.djconnect.mac.track-insight-widget"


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


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    parser.add_argument("receipt", type=Path)
    parser.add_argument("--archive-sha256", required=True)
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
        document = build_receipt(json.loads(verified), metadata, args.archive_sha256)
        with args.receipt.open("xb") as output:
            output.write(canonical(document) + b"\n")
    except (KeyError, ValueError, OSError, RuntimeError, subprocess.SubprocessError):
        raise SystemExit("Protected macOS WidgetKit signing evidence unavailable") from None


if __name__ == "__main__":
    main()
