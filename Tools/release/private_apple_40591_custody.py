"""Retain verified 40591 packages exclusively on the protected signing host."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile

from protected_watch_moment_paired_seal import MAX_ARCHIVE, private, put, sync_directory
from signed_host_distribution import SIGNING_REQUIREMENT
from signed_iphone_host_receipt import bounded_file_sha256, canonical, signed_tree_sha256
from signed_macos_widget_distribution import MAC_ATTESTATION_PROFILE

SOURCE = "a9bc496bd4bc78463c71c8febee1b481febf12bb"
REPO = "djconnect-music-dj/djconnect-app"
STORE = ".djc-apple-40591-private-signed-v1"
TARGETS = {"ipad-mini": ("ipad-mini", "apple-ipad-secure-distribution-relay.yml"),
           "macmini": ("mac-mini", "apple-secure-distribution-relay.yml"),
           "macbook": ("macbook", "apple-secure-distribution-relay.yml")}


def require(value):
    if not value:
        raise ValueError("Invalid 40591 private signing custody")


def matches(pattern, value):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def runtime(env):
    target = env["TARGET_DEVICE"]
    suffix, workflow = TARGETS[target]
    require(env["MANIFEST_ID"] == f"release-apple-internal-4.1.23-40591-{suffix}"
            and env["GITHUB_ACTIONS"] == "true" and env["GITHUB_EVENT_NAME"] == "workflow_dispatch"
            and env["GITHUB_REPOSITORY"] == REPO and env["GITHUB_REPOSITORY_ID"] == "1264041589"
            and env["GITHUB_REF"] == "refs/heads/main"
            and env["GITHUB_WORKFLOW_REF"] == f"{REPO}/.github/workflows/{workflow}@refs/heads/main"
            and env["RUNNER_NAME"] == "djconnect-apple-macos-macmini"
            and env["DJC_APPLE_RELAY_OPERATION"] == "signed_host_receipt_only"
            and env["CANDIDATE_SHA"] == SOURCE and env["RELEASE_VERSION"] == "4.1.23"
            and matches(r"[a-f0-9]{40}", env["GITHUB_SHA"])
            and matches(r"[a-f0-9]{64}", env["ARTIFACT_SHA256"])
            and all(matches(r"[1-9][0-9]{0,19}", env[k])
                    for k in ("GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT", "ARTIFACT_ID")))
    return target, {k: env[v] for k, v in (
        ("repository", "GITHUB_REPOSITORY"), ("candidate_sha", "CANDIDATE_SHA"),
        ("relay_source_sha", "GITHUB_SHA"), ("run_id", "GITHUB_RUN_ID"),
        ("run_attempt", "GITHUB_RUN_ATTEMPT"))}


def receipt(path, expected):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and 0 < info.st_size < 16384)
    raw = path.read_bytes()
    doc = json.loads(raw)
    payload = doc["payload"]
    require(doc["signed_environment_receipt_sha256"] == hashlib.sha256(canonical(payload)).hexdigest())
    # Mac host alert provenance is split between source and payload.
    identity = dict(doc.get("source", {}), **payload)
    require(all(identity.get(key) == value for key, value in expected.items()))
    return presence(payload), hashlib.sha256(raw).hexdigest()


def presence(payload):
    require(payload.get("signed_bundle_build") == "40591"
            and payload.get("aps_environment_entitlement") == "development"
            and matches(r"[a-f0-9]{64}", payload.get("signed_artifact_sha256")))
    return payload


def bound_receipts(host, widget, target, env, facts, archive_sha):
    host_expected = facts | {"manifest_id": env["MANIFEST_ID"]}
    if target != "ipad-mini":
        host_expected |= {"unsigned_artifact_id": env["ARTIFACT_ID"],
                          "unsigned_artifact_sha256": env["ARTIFACT_SHA256"]}
    h, hd = receipt(host, host_expected)
    w, wd = receipt(widget, facts)
    require(h["signed_artifact_sha256"] == w["signed_artifact_sha256"]
            and len(w["widget_targets"]) == 1)
    if target == "ipad-mini":
        require(h["kind"] == "apple_private_ipad_mini_signed_host_v1" and h["target_device"] == target
                and h["signed_bundle_version"] == "4.1.23"
                and h["app_attest_environment_entitlement"] == "development"
                and h["artifact_id"] == env["ARTIFACT_ID"] and h["artifact_sha256"] == env["ARTIFACT_SHA256"]
                and w["kind"] == "native_widget_signed_distribution_v1"
                and w["widget_targets"][0]["client_type"] == "ios")
    else:
        ordinary = ((h["kind"] == "ordinary_mac_alert_signed_distribution_v1"
                     and h["app_attest_environment_entitlement"] == "development")
                    or (h["kind"] == "ordinary_mac_alert_signed_distribution_v2"
                        and h["attestation_profile"] == MAC_ATTESTATION_PROFILE))
        require(ordinary and h["distribution"] == "development"
                and h["apns_environment"] == "sandbox" and h["mac_app_attest_opt_in"] == "CDhash"
                and w["kind"] == "native_macos_widget_signed_distribution_v1"
                and w["widget_targets"][0]["client_type"] == "macos"
                and h["signed_artifact_sha256"] == archive_sha)
    return h["signed_artifact_sha256"], hd, wd


def verify_extracted(archive, target, signed_digest):
    with tempfile.TemporaryDirectory() as scratch:
        subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, scratch],
                       check=True, capture_output=True, timeout=300)
        children = list(Path(scratch).iterdir())
        require(len(children) == 1 and children[0].name == "DJConnect.app"
                and children[0].is_dir() and not children[0].is_symlink())
        app, = children
        relative, bundle = (("Info.plist", "dev.djconnect.ios") if target == "ipad-mini"
                            else ("Contents/Info.plist", "dev.djconnect.mac"))
        info = plistlib.loads((app / relative).read_bytes())
        require(info["CFBundleShortVersionString"] == "4.1.23" and info["CFBundleVersion"] == "40591"
                and info["CFBundleIdentifier"] == bundle)
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict",
                        "-R", f"={SIGNING_REQUIREMENT}", app], check=True, capture_output=True, timeout=120)
        if target == "ipad-mini":
            require(not (app / "Watch").exists() and signed_tree_sha256(app) == signed_digest)


def retain(archive, host, widget, env, home):
    target, facts = runtime(env)
    archive_sha = bounded_file_sha256(archive, MAX_ARCHIVE)
    signed_digest, host_sha, widget_sha = bound_receipts(host, widget, target, env, facts, archive_sha)
    base = home / STORE
    base.mkdir(mode=0o700, exist_ok=True)
    private(base, 0o700, True)
    slot = base / f'{facts["run_id"]}-{facts["run_attempt"]}-{target}'
    slot.mkdir(mode=0o700)  # Existing slots are never overwritten or cleaned.
    try:
        private(slot, 0o700, True)
        output = slot / "signed-package.zip"
        with os.fdopen(os.open(archive, os.O_RDONLY | os.O_NOFOLLOW), "rb") as src:
            fd = os.open(output, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, "wb") as dst:
                size = os.fstat(src.fileno()).st_size
                require(0 < size <= MAX_ARCHIVE)
                for chunk in iter(lambda: src.read(1048576), b""):
                    require(dst.tell() + len(chunk) <= size)
                    dst.write(chunk)
                require(dst.tell() == size)
                dst.flush()
                os.fsync(dst.fileno())
        private(output, 0o600)
        require(bounded_file_sha256(output, MAX_ARCHIVE) == archive_sha)
        verify_extracted(output, target, signed_digest)
        put(slot / "custody.json", canonical(facts | {
            "build": "40591", "version": "4.1.23", "target": target,
            "manifest_id": env["MANIFEST_ID"], "archive_sha256": archive_sha, "archive_bytes": size,
            "unsigned_asset_sha256": env["ARTIFACT_SHA256"],
            "host_receipt_sha256": host_sha, "widget_receipt_sha256": widget_sha}) + b"\n")
        sync_directory(slot)
        sync_directory(base)
    except Exception:
        shutil.rmtree(slot)
        raise


if __name__ == "__main__":
    try:
        retain(*(Path(arg) for arg in sys.argv[1:]), os.environ, Path.home())
    except (KeyError, OSError, ValueError, RuntimeError, subprocess.SubprocessError):
        raise SystemExit("Protected 40591 package custody failed") from None
