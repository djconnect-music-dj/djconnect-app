"""Redacted internal signing receipt from the exact staged iOS host app.

The draft canonical tree format hashes a domain prefix and sorted JSON lines.
Each line records relative path, POSIX mode, type and, for files, byte count
and SHA-256 of the contents. Internal symlinks record their literal target.
This covers bundle content and signatures without publishing any paths,
profile bytes or signed package. Filesystem times, ACLs and xattrs are absent.
"""

import argparse
import hashlib
import json
import os
import plistlib
import re
import stat
import subprocess
from pathlib import Path

BUNDLE_ID = "dev.djconnect.ios"
APP_ATTEST = "com.apple.developer.devicecheck.appattest-environment"
REPOSITORY = "djconnect-music-dj/djconnect-app"
MANIFEST = re.compile(
    r"release-apple-internal-([0-9]+\.[0-9]+\.[0-9]+)-([1-9][0-9]*)(?:-[a-z0-9-]+)?"
)
TREE_FORMAT = "djconnect-signed-app-tree-v1"


class InvalidReceipt(ValueError):
    pass


def canonical(value):
    return json.dumps(
        value, sort_keys=True, separators=(",", ":"), ensure_ascii=True
    ).encode("ascii")


def require(condition):
    if not condition:
        raise InvalidReceipt("Signed iPhone host receipt unavailable")


def valid(pattern, value):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def file_entry(path, st):
    digest = hashlib.sha256()
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as stream:
        opened = os.fstat(stream.fileno())
        require(stat.S_ISREG(opened.st_mode) and opened == st)
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
        closed = os.fstat(stream.fileno())
        require(
            (opened.st_size, opened.st_mtime_ns, opened.st_ctime_ns)
            == (closed.st_size, closed.st_mtime_ns, closed.st_ctime_ns)
        )
    return {"type": "file", "size": opened.st_size, "sha256": digest.hexdigest()}


def walk_error(error):
    raise error


def signed_tree_sha256(app):
    require(app.is_dir() and not app.is_symlink())
    root = app.resolve(strict=True)
    paths = [root]
    for parent, directories, files in os.walk(
        root, onerror=walk_error, followlinks=False
    ):
        paths.extend(Path(parent) / name for name in directories + files)
    digest = hashlib.sha256(TREE_FORMAT.encode("ascii") + b"\n")
    for path in sorted(paths, key=lambda entry: entry.relative_to(root).as_posix()):
        relative = path.relative_to(root).as_posix()
        st = path.lstat()
        record = {"path": relative, "mode": stat.S_IMODE(st.st_mode)}
        if stat.S_ISDIR(st.st_mode):
            record["type"] = "directory"
        elif stat.S_ISLNK(st.st_mode):
            target = os.readlink(path)
            require(
                not Path(target).is_absolute()
                and path.resolve(strict=True).is_relative_to(root)
            )
            record.update(type="symlink", target=target)
        else:
            require(stat.S_ISREG(st.st_mode))
            record.update(file_entry(path, st))
        digest.update(canonical(record) + b"\n")
    return digest.hexdigest()


def bounded_file_sha256(path, maximum):
    st = path.lstat()
    require(stat.S_ISREG(st.st_mode) and 0 < st.st_size <= maximum)
    return file_entry(path, st)["sha256"]


def signed_executable_sha256(app, info):
    executable = info.get("CFBundleExecutable")
    require(valid(r"[A-Za-z0-9_-]+", executable))
    return bounded_file_sha256(app / executable, 134_217_728)


def signed_launch_pins(app, info):
    """Read the same two bounded regular files checked by Apple ActualHost."""
    return (
        bounded_file_sha256(app / "embedded.mobileprovision", 1_048_576),
        signed_executable_sha256(app, info),
    )


def build_receipt(
    metadata, info, entitlements, tree_sha256, profile_sha256, executable_sha256,
    *, target_device="iphone",
):
    require(metadata.get("repository") == REPOSITORY)
    manifest_id = metadata.get("manifest_id", "")
    manifest = MANIFEST.fullmatch(manifest_id) if isinstance(manifest_id, str) else None
    require(manifest is not None)
    require(target_device in {"iphone", "ipad-mini"})
    if target_device == "ipad-mini":
        families = info.get("UIDeviceFamily")
        require(
            (manifest_id.endswith("-ipad-mini") or manifest_id == "release-apple-internal-4.1.19-40587-push-devices")
            and isinstance(families, list)
            and any(type(value) is int and value == 2 for value in families)
            and info.get("NSSupportsLiveActivities") is True
        )
    version, build = manifest.groups()
    require(
        info.get("CFBundleIdentifier") == BUNDLE_ID
        and info.get("CFBundleShortVersionString") == version
        and info.get("CFBundleVersion") == build
    )
    require(
        valid(
            r"[A-Z0-9]{10}\." + re.escape(BUNDLE_ID),
            entitlements.get("application-identifier"),
        )
    )
    aps = entitlements.get("aps-environment")
    app_attest = entitlements.get(APP_ATTEST)
    require(
        aps == "development" and info.get("DJConnectInternalAPNSEnvironment") == aps
    )
    # Current protected internal signing demands an actual, separately signed
    # scalar value. Neither the APS value nor a missing entitlement supplies it.
    require(app_attest == "development")
    for key in ("candidate_sha", "relay_source_sha"):
        require(valid("[0-9a-f]{40}", metadata.get(key)))
    for key in ("run_id", "run_attempt", "artifact_id"):
        require(valid("[1-9][0-9]*", metadata.get(key)))
    require(
        valid("[0-9a-f]{64}", tree_sha256)
        and valid("[0-9a-f]{64}", metadata.get("artifact_sha256"))
    )

    require(
        valid("[0-9a-f]{64}", profile_sha256)
        and valid("[0-9a-f]{64}", executable_sha256)
    )
    payload = {
        key: metadata[key]
        for key in (
            "repository",
            "candidate_sha",
            "relay_source_sha",
            "run_id",
            "run_attempt",
            "manifest_id",
            "artifact_id",
            "artifact_sha256",
        )
    }
    payload.update(
        kind=("apple_private_ipad_mini_signed_host_v1" if target_device == "ipad-mini"
              else "apple_private_iphone_signed_host_v1"),
        target_device=target_device,
        signed_bundle_id=BUNDLE_ID,
        signed_bundle_version=version,
        signed_bundle_build=build,
        signed_artifact_digest_format=TREE_FORMAT,
        signed_artifact_sha256=tree_sha256,
        signed_provisioning_profile_sha256=profile_sha256,
        signed_executable_sha256=executable_sha256,
        aps_environment_entitlement=aps,
        apns_environment="sandbox",
        app_attest_environment_entitlement=app_attest,
    )
    return {
        "payload": payload,
        "signed_environment_receipt_sha256": hashlib.sha256(
            canonical(payload)
        ).hexdigest(),
    }


def read_signed_host(app, *, signing_requirement=None):
    command = ["/usr/bin/codesign", "--verify", "--deep", "--strict"]
    if signing_requirement:
        command.extend(("-R", f"={signing_requirement}"))
    subprocess.run(
        [*command, app],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    result = subprocess.run(
        ["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", app],
        check=True,
        capture_output=True,
    )
    info = plistlib.loads((app / "Info.plist").read_bytes())
    entitlements = plistlib.loads(result.stdout)
    require(isinstance(info, dict) and isinstance(entitlements, dict))
    return info, entitlements


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    parser.add_argument("receipt", type=Path)
    parser.add_argument("--target-device", choices=("iphone", "ipad-mini"), default="iphone")
    args = parser.parse_args()
    env = os.environ
    try:
        metadata = {
            "repository": env["GITHUB_REPOSITORY"],
            "relay_source_sha": env["GITHUB_SHA"],
            "run_id": env["GITHUB_RUN_ID"],
            "run_attempt": env["GITHUB_RUN_ATTEMPT"],
            "candidate_sha": env["CANDIDATE_SHA"],
            "manifest_id": env["MANIFEST_ID"],
            "artifact_id": env["ARTIFACT_ID"],
            "artifact_sha256": env["ARTIFACT_SHA256"],
        }
        info, entitlements = read_signed_host(args.app)
        if args.target_device == "ipad-mini":
            require(not (args.app / "Watch").exists())
        receipt = build_receipt(
            metadata,
            info,
            entitlements,
            signed_tree_sha256(args.app),
            *signed_launch_pins(args.app, info),
            target_device=args.target_device,
        )
        with args.receipt.open("xb") as output:
            output.write(canonical(receipt) + b"\n")
    except (KeyError, ValueError, OSError, RuntimeError, subprocess.SubprocessError):
        # Tool/provisioning diagnostics and paths stay in runner custody.
        raise SystemExit("Signed iOS host receipt unavailable") from None


if __name__ == "__main__":
    main()
