"""Private, one-use iPad mini retention after both project evidence readbacks.

No dispatch, credential lookup, installation or publishing. The installed
custodian authenticates protected Core main and the exact enrolled target.
"""
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import tempfile
import time
from typing import Callable

from project_push_controller_review import require
from signed_iphone_host_receipt import bounded_file_sha256, signed_tree_sha256


@dataclass(frozen=True)
class IPadReview:
    directory: Path
    core_sha: str
    # Fresh protected Core read and independent iPad enrollment check.
    resolve: Callable
    manifest: bytes


def check_review(review, package, device, guard, expires):
    require(type(review) is IPadReview and callable(guard) and guard() is True
            and time.time_ns() // 1_000_000 < expires
            and re.fullmatch("[0-9a-f]{40}", review.core_sha)
            and package.platform == "ios" and package.bundle_id == "dev.djconnect.ios"
            and type(review.manifest) is bytes and 0 < len(review.manifest) <= 16384)
    raw = review.resolve(review.core_sha, "ipad-mini", device)
    require(type(raw) is bytes and 0 < len(raw) <= 16384)
    name = f"release-apple-internal-{package.version}-{package.build}-ipad-mini"
    descriptor = dict(schema_version=1, kind="private_apple_signing_descriptor",
                      operation="signed_host_receipt_only", apple_product_sha=package.source_sha,
                      build=int(package.build), release_version=package.version,
                      manifests={name: dict(target="ipad-mini",
                          name=f"PLATFORM_4_1_APPLE_{package.build}_IPAD_MINI_SIGNING_MANIFEST.json",
                          sha256=hashlib.sha256(review.manifest).hexdigest())})
    require(raw == (json.dumps(descriptor, sort_keys=True, indent=2) + "\n").encode())
    data = json.loads(review.manifest)
    require(review.manifest == (json.dumps(data, sort_keys=True, indent=2) + "\n").encode()
            and data["kind"] == "platform_release_operational_manifest"
            and data["schema_version"] == 1 and data["platform_version"] == "4.1"
            and data["release_profile"] == "INTERNAL_RELEASE"
            and data["status"] == "PROTECTED_CORE_REVIEW_REQUIRED"
            and data["approval"]["state"] == "REQUIRES_PROTECTED_DESCRIPTOR"
            and data["manifest_id"] == name and data["release_version"] == package.version
            and data["deployment_constraints"] == dict(dispatch_now=[], signing_receipt_only=["ipad-mini"])
            and data["repositories"] == [dict(repository="djconnect-music-dj/djconnect-app",
                source_sha=package.source_sha, version=package.version, build_number=package.build)]
            and data["artifact_bindings"] == [dict(target="apple_private_device", target_device="ipad-mini",
                github_repository_id=package.private_registry_id, artifact_id=package.private_asset_id,
                github_release_asset_id=int(package.private_asset_id), artifact_sha256=package.package_sha256,
                signing="local_developer_provisioning_required")])
    proof = data["private_release_evidence"]
    require(str(proof["main_ci_run"]) == package.qualification_run_id
            and str(proof["packaging_run"]) == package.packaging_run_id
            and str(proof["packaging_attempt"]) == package.packaging_run_attempt
            and guard() is True and time.time_ns() // 1_000_000 < expires)


def reserve(directory, package):
    require(directory.is_absolute() and directory.resolve(strict=True) == directory
            and re.fullmatch("[a-f0-9]{64}", package.package_sha256) and os.geteuid() != 0)
    st = directory.lstat()
    require(stat.S_ISDIR(st.st_mode) and st.st_uid == os.geteuid()
            and stat.S_IMODE(st.st_mode) == 0o700)
    # A failed or uncertain run leaves its reservation for independent review.
    slot = directory / package.package_sha256
    slot.mkdir(mode=0o700)
    return slot


def retain(slot, app, original, package, job, review, validate):
    validate()
    require(app.name == "DJConnect.app" and not os.path.lexists(app / "Watch")
            and signed_tree_sha256(app) == original)
    for folder, identifier in ((app, package.bundle_id),
                               (app / "PlugIns/DJConnectWidget.appex", "dev.djconnect.ios.track-insight-widget")):
        info = plistlib.loads((folder / "Info.plist").read_bytes())
        require(info["CFBundleIdentifier"] == identifier and info["CFBundleVersion"] == package.build
                and info["CFBundleShortVersionString"] == package.version and 2 in info["UIDeviceFamily"])
    archive = slot / "signed.zip"
    with tempfile.TemporaryDirectory(dir=slot) as temp:
        dest = Path(temp)
        for args in (["-c", "-k", "--norsrc", "--keepParent", app, archive],
                     ["-x", "-k", "--norsrc", archive, dest]):
            subprocess.run(["/usr/bin/ditto", *args], check=True, timeout=120,
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           env={"PATH": "/usr/bin:/bin"})
        archive.chmod(0o600)
        require(signed_tree_sha256(dest / app.name) == original == signed_tree_sha256(app))
    digest = bounded_file_sha256(archive, 805306368)
    with archive.open("rb") as stream:
        os.fsync(stream.fileno())
    record = dict(target="ipad-mini", source=package.source_sha, build=package.build,
                  version=package.version, unsigned_sha256=package.package_sha256,
                  signed_sha256=digest, signed_tree_sha256=original, signing_core_sha=review.core_sha,
                  controller=job.run.head_sha, run=job.run.run, attempt=job.run.attempt, job=job.job_id)
    validate()
    # The receipt is the commit marker. No partial result grants install authority.
    staging = slot / "pending.json"
    with staging.open("xb") as stream:
        os.fchmod(stream.fileno(), 0o600)
        stream.write(json.dumps(record, sort_keys=True, separators=(",", ":")).encode())
        stream.flush()
        os.fsync(stream.fileno())
    validate()
    os.rename(staging, slot / "retained.json")
