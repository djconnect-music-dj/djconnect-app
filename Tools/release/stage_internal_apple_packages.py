"""Seal exact unsigned bundles in a private local release staging directory."""

import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

from apple_push_package import verify_push_package


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def bundle_identity(bundle, relative_plist, relative_executable_dir, identifier):
    if bundle.is_symlink() or bundle.name != "DJConnect.app":
        raise ValueError("Expected the original DJConnect.app build product")
    with (bundle / relative_plist).open("rb") as source:
        plist = plistlib.load(source)
    version = plist["CFBundleShortVersionString"]
    build = plist["CFBundleVersion"]
    executable = plist["CFBundleExecutable"]
    if (plist.get("CFBundleIdentifier") != identifier
            or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version)
            or not re.fullmatch(r"[1-9][0-9]{0,19}", build)
            or not re.fullmatch(r"[A-Za-z0-9_-]+", executable)):
        raise ValueError("Unexpected Apple build product identity")
    binary = bundle / relative_executable_dir / executable
    if not binary.is_file() or binary.is_symlink() or not os.access(binary, os.X_OK):
        raise ValueError("Expected an executable original build product")
    return version, build, binary


def stage(ios, mac, destination, provenance):
    products = (
        ("ios", "iOS-iPadOS", ios, "Info.plist", ".", "dev.djconnect.ios"),
        ("macos", "macOS", mac, "Contents/Info.plist", "Contents/MacOS", "dev.djconnect.mac"),
    )
    metadata = [
        bundle_identity(bundle, plist, executable_dir, identifier)
        for _, _, bundle, plist, executable_dir, identifier in products
    ]
    version, build, _ = metadata[0]
    if metadata[1][:2] != (version, build):
        raise ValueError("The iOS and Mac products have different release identities")
    if destination.exists() or destination.is_symlink():
        raise FileExistsError("Release evidence is already staged for this run attempt")
    with TemporaryDirectory(dir=destination.parent) as scratch:
        prepared = Path(scratch) / "prepared"
        prepared.mkdir(mode=0o700)
        assets = {}
        for (platform, label, bundle, _, _, identifier), (_, _, binary) in zip(products, metadata):
            name = f"DJConnect-{label}-{version}-{build}-unsigned.zip"
            archive = prepared / name
            subprocess.run(["/usr/bin/ditto", "-c", "-k", "--keepParent", bundle, archive], check=True)
            subprocess.run(["/usr/bin/unzip", "-tqq", archive], check=True)
            assets[platform] = {
                "asset": name,
                "sha256": sha256(archive),
                "executable_sha256": sha256(binary),
                "bundle_id": identifier,
            }
            verify_push_package(archive, platform, version, build, assets[platform]["executable_sha256"])
        evidence = {
            "schema_version": 1,
            "kind": "apple_internal_unsigned_package",
            **provenance,
            "version": version,
            "build": build,
            "assets": assets,
        }
        (prepared / "package-evidence.json").write_text(json.dumps(evidence, sort_keys=True) + "\n")
        prepared.rename(destination)


if __name__ == "__main__":
    ios, mac, destination = map(Path, sys.argv[1:])
    stage(ios, mac, destination, {
        "source_sha": os.environ["CANDIDATE_SHA"],
        "qualification_run_id": os.environ["QUALIFICATION_RUN_ID"],
        "packaging_workflow_sha": os.environ["GITHUB_SHA"],
        "packaging_run_id": os.environ["GITHUB_RUN_ID"],
        "packaging_run_attempt": os.environ["GITHUB_RUN_ATTEMPT"],
    })
