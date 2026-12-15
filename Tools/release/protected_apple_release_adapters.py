"""Private Apple release adapters. No workflow, credentials, or live defaults.

The caller is the separately pinned, protected controller, never app source.
It must obtain the hosting witnesses and immutable private asset metadata from
its authenticated hosting resolver, not from workflow inputs or build output.
"""
from contextlib import contextmanager
from dataclasses import dataclass
import hashlib
import json
import pwd
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
import unicodedata
from zipfile import ZIP_DEFLATED, ZIP_STORED, BadZipFile, ZipFile

from project_push_controller_review import (
    CI_PATH, PACKAGE_PATH, REPOSITORY_ID, ControllerPin, ControllerUnavailable,
    HostedRunWitness, PackageWitness, _run_is, require, run_internal_controller_reference,
)
from project_testflight_release_descriptor import _central_entry_count

MAX_SEAL = 8192
MAX_EXPANDED = 1_610_612_736
ROOT = "DJConnect.app"
PLATFORMS = {"ios": ("dev.djconnect.ios", "iOS-iPadOS"), "macos": ("dev.djconnect.mac", "macOS")}
SHA256 = re.compile(r"[a-f0-9]{64}\Z")
SHA1 = re.compile(r"[a-f0-9]{40}\Z")
NUMBER = re.compile(r"[1-9][0-9]{0,19}\Z")


def canonical(record):
    return json.dumps(record, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode("ascii")


def _exact_object(raw):
    def pairs(items):
        result = dict(items)
        require(len(result) == len(items))
        return result

    require(type(raw) is bytes and 0 < len(raw) <= MAX_SEAL)
    try:
        record = json.loads(raw, object_pairs_hook=pairs)
        require(type(record) is dict and canonical(record) == raw)
        return record
    except (UnicodeError, ValueError, RecursionError):
        raise ControllerUnavailable("Protected Apple collector seal unavailable") from None


@dataclass(frozen=True)
class CollectorPolicy:
    # Construct only from the controller's independently reviewed immutable
    # policy. There is intentionally no environment/JSON loader or default.
    policy_id: str
    public_key_pem: bytes
    public_key_sha256: str
    collector_uid: int
    builder_uid: int
    signer_uid: int


@dataclass(frozen=True)
class ApprovedPrivateAsset:
    # Authenticated registry result, not a local JSON manifest or caller URL.
    repository_id: int
    identifier: str
    private: bool
    name: str
    sha256: str
    size: int


def _verify_collector_signature(policy, seal, signature):
    require(type(policy) is CollectorPolicy
            and type(policy.public_key_pem) is bytes and 0 < len(policy.public_key_pem) <= 8192
            and type(policy.public_key_sha256) is str and SHA256.fullmatch(policy.public_key_sha256)
            and hashlib.sha256(policy.public_key_pem).hexdigest() == policy.public_key_sha256
            and re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", policy.policy_id)
            and all(type(uid) is int and uid > 0 for uid in (policy.collector_uid, policy.builder_uid, policy.signer_uid))
            and len({policy.collector_uid, policy.builder_uid, policy.signer_uid}) == 3
            and policy.signer_uid == os.geteuid()
            and type(signature) is bytes and 256 <= len(signature) <= 1024)
    # SHA-256 detached signature over canonical UTF-8 bytes. The RSA key is
    # provisioned under the protected policy; neither public key nor its digest
    # may come from the collector response.
    try:
        with tempfile.TemporaryDirectory(prefix="djc-collector-proof-") as directory:
            key = Path(directory) / "pinned-public.pem"
            proof = Path(directory) / "signature.bin"
            key.write_bytes(policy.public_key_pem)
            proof.write_bytes(signature)
            result = subprocess.run(
                ["/usr/bin/openssl", "dgst", "-sha256", "-verify", str(key), "-signature", str(proof)],
                input=seal, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, cwd=directory,
                env={"PATH": "/usr/bin:/bin"}, timeout=5, check=False,
            )
            require(result.returncode == 0)
    except (OSError, subprocess.SubprocessError):
        raise ControllerUnavailable("Protected Apple collector seal unavailable") from None


def verify_promoted_package(*, pin, policy, seal, signature, qualification, packaging, asset, source, now_ms):
    """Derive the reference witness only after signature and cross-source checks."""
    require(type(pin) is ControllerPin and type(qualification) is HostedRunWitness
            and type(packaging) is HostedRunWitness and type(asset) is ApprovedPrivateAsset
            and type(source) is str and SHA1.fullmatch(source) and type(now_ms) is int and now_ms > 0
            and _run_is(qualification, path=CI_PATH, branch="main", event="push",
                        workflow_blob=pin.qualification_workflow_blob)
            and _run_is(packaging, path=PACKAGE_PATH, branch="main", event="workflow_dispatch",
                        workflow_blob=pin.package_workflow_blob)
            and qualification.status == packaging.status == "completed"
            and qualification.conclusion == packaging.conclusion == "success"
            and qualification.head_sha == source and qualification.run != packaging.run
            and type(asset.repository_id) is int and asset.repository_id == pin.existing_private_asset_repository_id
            and asset.private is True and type(asset.identifier) is str and NUMBER.fullmatch(asset.identifier)
            and type(asset.sha256) is str and SHA256.fullmatch(asset.sha256)
            and type(asset.size) is int and 0 < asset.size <= 805_306_368)
    record = _exact_object(seal)
    _verify_collector_signature(policy, seal, signature)
    expected = {
        "schema_version": 1, "kind": "apple_independent_package_promotion_v1",
        "policy_id": policy.policy_id, "application_repository_id": REPOSITORY_ID, "source_sha": source,
        "qualification_run": qualification.run, "qualification_attempt": qualification.attempt,
        "qualification_workflow_blob": qualification.workflow_blob,
        "package_run": packaging.run, "package_attempt": packaging.attempt,
        "package_workflow_head": packaging.head_sha, "package_workflow_blob": packaging.workflow_blob,
        "registry_repository_id": asset.repository_id, "asset_id": asset.identifier,
        "asset_name": asset.name, "asset_sha256": asset.sha256, "asset_size": asset.size,
    }
    additional = {"issued_at_ms", "expires_at_ms", "unsigned_executable_sha256", "platform", "version", "build", "bundle_id"}
    require(record.keys() == (set(expected) | additional)
            and all(type(record[key]) is type(value) and record[key] == value for key, value in expected.items()))
    issued, expiry = record["issued_at_ms"], record["expires_at_ms"]
    platform, version, build = record["platform"], record["version"], record["build"]
    digest = record["unsigned_executable_sha256"]
    require(type(issued) is type(expiry) is int and 0 < issued <= now_ms < expiry
            and expiry - issued <= 86_400_000 and type(platform) is str and platform in PLATFORMS
            and type(version) is str and re.fullmatch(r"[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}", version)
            and type(build) is str and NUMBER.fullmatch(build) and type(digest) is str and SHA256.fullmatch(digest))
    bundle, label = PLATFORMS[platform]
    require(record["bundle_id"] == bundle and asset.name == f"DJConnect-{label}-{version}-{build}-unsigned.zip")
    return PackageWitness(qualification, packaging, source, qualification.run, packaging.head_sha,
                          packaging.run, packaging.attempt, platform, version, build, bundle,
                          asset.name, asset.sha256, digest, asset.repository_id, asset.identifier,
                          True, asset.sha256, True)


def _paths(members):
    paths, normalized, metadata = {}, {}, []
    total = 0
    for item in members:
        raw = item.filename
        key = tuple(raw.removesuffix("/").split("/"))
        require(item.orig_filename == raw and 0 < len(raw.encode("utf-8")) <= 1024 and len(key) <= 40
                and all(part not in ("", ".", "..") and not any(ord(c) < 32 or ord(c) == 127 for c in part)
                        and not any(c in ":\\" for c in part) for part in key)
                and item.compress_type in (ZIP_STORED, ZIP_DEFLATED) and not item.flag_bits & 1)
        mode = item.external_attr >> 16
        kind = stat.S_IFMT(mode)
        require(not mode & (stat.S_ISUID | stat.S_ISGID | stat.S_ISVTX)
                and kind in (0, stat.S_IFREG, stat.S_IFDIR, stat.S_IFLNK)
                and (kind != stat.S_IFDIR or item.is_dir()) and (not item.is_dir() or (kind in (0, stat.S_IFDIR)
                                                                                      and item.file_size == 0)))
        total += item.file_size
        require(0 <= total <= MAX_EXPANDED)
        if key[0] == "__MACOSX":
            # Never extract AppleDouble metadata, resource forks or xattrs.
            require(len(key) == 1 and item.is_dir() or len(key) >= 2 and key[1] == ROOT
                    and (item.is_dir() or kind in (0, stat.S_IFREG) and key[-1].startswith("._")
                         and item.file_size <= 1024 * 1024))
            metadata.append(key)
            continue
        require(key[0] == ROOT and key not in paths)
        for depth in range(1, len(key) + 1):
            partial = key[:depth]
            folded = tuple(unicodedata.normalize("NFC", part).casefold() for part in partial)
            require(normalized.setdefault(folded, partial) == partial)
        paths[key] = (item, kind, mode)
    require(paths and len(metadata) == len(set(metadata)))
    for key in paths:
        for i in range(1, len(key)):
            require(key[:i] not in paths or paths[key[:i]][0].is_dir())
    return paths


def _inside_link(key, raw):
    require(type(raw) is str and 0 < len(raw.encode("utf-8")) <= 1024
            and not raw.startswith("/") and not any(ord(c) < 32 or ord(c) == 127 or c in ":\\" for c in raw))
    result = list(key[:-1])
    descended = False
    for part in raw.split("/"):
        if part == "..":
            # Do not lexically cancel traversal through a potential symlink.
            require(not descended and len(result) > 1)
            result.pop()
        elif part not in ("", "."):
            descended = True
            result.append(part)
    require(result and result[0] == ROOT)
    return tuple(result)


# ditto can put one com.apple.provenance attribute beside a real file or
# directory instead of under __MACOSX. No resource fork or other attributes.
_PROVENANCE_HEADER = bytes.fromhex(
    "00051607000200004d6163204f5320582020202020202020000200000009000000320000007100000002000000a300000000"
) + bytes(34) + bytes.fromhex(
    "4154545200000000000000a3000000980000000b00000000000000000000000000000001000000980000000b000015"
) + b"com.apple.provenance\0"


def _exclude_provenance(archive, paths, *, macos=False):
    for key in list(paths):
        if not key[-1].startswith("._"):
            continue
        entry, kind, mode = paths[key]
        sibling = key[:-1] + (key[-1][2:],)
        require(sibling in paths and not sibling[-1].startswith("._")
                and kind == stat.S_IFREG
                and not mode & 0o111 and not entry.is_dir() and entry.file_size == 163)
        if paths[sibling][1] == stat.S_IFLNK:
            # ditto attaches provenance to framework aliases too. The full
            # target chain must still pass the extraction checks below.
            require(macos and sibling[:3] == (ROOT, "Contents", "Frameworks")
                    and sibling[3].endswith(".framework")
                    and sibling[4:] in (("Resources",), ("Versions", "Current"),
                                        (sibling[3][:-len(".framework")],)))
        with archive.open(entry) as stream:
            data = stream.read(164)
            require(len(data) == 163 and data[:-11] == _PROVENANCE_HEADER)
        del paths[key]


def extract_sealed_unsigned_app(source, destination, *, standalone_ipad=False, macos=False):
    """Read the checked, anonymous snapshot only. Do not execute archive members."""
    require(source.readable() and not source.writable() and stat.S_ISREG(os.fstat(source.fileno()).st_mode)
            and os.fstat(source.fileno()).st_nlink == 0 and not any(destination.iterdir()))
    try:
        size = os.fstat(source.fileno()).st_size
        entry_count = _central_entry_count(source, size)
        with ZipFile(source) as archive:
            members = archive.infolist()
            require(len(members) == entry_count)
            paths = _paths(members)
            if standalone_ipad is True or macos is True:
                require(not (standalone_ipad and macos))
                _exclude_provenance(archive, paths, macos=macos)
            links = {}
            directories = {(ROOT,)}
            for key, (entry, kind, _) in paths.items():
                directories.update(key[:i] for i in range(1, len(key)))
                if entry.is_dir():
                    directories.add(key)
                elif kind == stat.S_IFLNK:
                    require(0 < entry.file_size <= 1024)
                    with archive.open(entry) as link:
                        raw = link.read(1025).decode("utf-8", "strict")
                    links[key] = raw, _inside_link(key, raw)
            # Check every intermediate symlink expansion before creating links.
            for _, target in links.values():
                seen = set()
                for _ in range(64):
                    require(target not in seen)
                    seen.add(target)
                    crossing = next((target[:i] for i in range(1, len(target) + 1) if target[:i] in links), None)
                    if crossing is None:
                        require(target in paths or target in directories)
                        break
                    target = links[crossing][1] + target[len(crossing):]
                else:
                    require(False)
            for key in sorted(directories, key=lambda row: (len(row), row)):
                destination.joinpath(*key).mkdir(mode=0o700, exist_ok=False)
            for key, (entry, _, mode) in paths.items():
                if key in links or entry.is_dir():
                    continue
                target = destination.joinpath(*key)
                permissions = 0o700 if mode & 0o111 else 0o600
                count = 0
                with archive.open(entry) as reader, os.fdopen(os.open(target, os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
                                                                            | os.O_WRONLY, permissions), "wb") as writer:
                    while data := reader.read(1024 * 1024):
                        count += len(data)
                        require(count <= entry.file_size)
                        writer.write(data)
                require(count == entry.file_size)
            for key, (value, _) in links.items():
                destination.joinpath(*key).symlink_to(value)
        return destination / ROOT
    except (BadZipFile, UnicodeError, OSError, ValueError, RuntimeError, NotImplementedError):
        raise ControllerUnavailable("Protected Apple unsigned package extraction unavailable") from None

_MAC_TOOL_FILES = (
    "Tools/release/sign_internal_macos_bundle.sh", "Tools/release/macos_development_entitlements.py",
    "Apps/DJConnectTrackInsightWidgets/DJConnectTrackInsightWidgetsMac.entitlements",
    "Apps/DJConnectMac/DJConnectMac.entitlements",
)
_IOS_TOOL_FILES = ("Tools/release/resign_internal_ios_bundle.sh", "Tools/release/select_internal_ios_profile.py")


@dataclass(frozen=True)
class InstalledSignerPolicy:
    """Protected, root-owned helper mount and previously approved signing inputs."""
    tools_root: Path
    tool_sha256: tuple
    signing_identity: str
    ios_device_udid: str
    mac_app_profile: Path
    mac_app_profile_sha256: str
    mac_widget_profile: Path
    mac_widget_profile_sha256: str
    mac_mini_provisioning_udid: str
    macbook_provisioning_udid: str


def _root_owned_file(path, digest, *, limit):
    require(path.is_absolute() and path.resolve(strict=True) == path
            and type(digest) is str and SHA256.fullmatch(digest))
    for parent in path.parents:
        parent_stat = parent.lstat()
        require(stat.S_ISDIR(parent_stat.st_mode) and parent_stat.st_uid == 0 and not parent_stat.st_mode & 0o022)
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022
            and info.st_nlink == 1 and 0 < info.st_size <= limit
            and hashlib.sha256(path.read_bytes()).hexdigest() == digest)
    return path


def _qualify_ios_bundle_paths(app):
    """Do not let an unknown nested bundle supply a signing script pathname."""
    watch = app / "Watch"
    require(not watch.is_symlink())
    widget_ids = []
    for path in app.rglob("*"):
        relative = path.relative_to(app)
        if relative.parts[0] == "Watch":
            continue  # The development mobile helper removes this entire subtree.
        if not path.name.lower().endswith((".app", ".appex")):
            continue
        require(relative.parts[0] == "PlugIns" and len(relative.parts) == 2
                and path.name.endswith(".appex") and path.is_dir() and not path.is_symlink())
        info = path / "Info.plist"
        require(info.is_file() and not info.is_symlink() and 0 < info.stat().st_size <= 128 * 1024)
        try:
            contents = plistlib.loads(info.read_bytes())
        except (ValueError, plistlib.InvalidFileException):
            raise ControllerUnavailable("Unqualified Apple mobile bundle layout") from None
        require(type(contents) is dict and contents.get("CFBundleIdentifier") == "dev.djconnect.ios.track-insight-widget")
        widget_ids.append(contents["CFBundleIdentifier"])
    require(widget_ids == ["dev.djconnect.ios.track-insight-widget"])


@contextmanager
def sign_checked_bundle(*, opened_package, package, policy, standalone_ipad=False, paired=None):
    """Invoke only a pinned existing sign-only recipe; final tree stays private."""
    require(sys.platform == "darwin" and type(policy) is InstalledSignerPolicy
            and type(package) is PackageWitness and package.platform in PLATFORMS
            and type(policy.signing_identity) is str and re.fullmatch(r"[a-fA-F0-9]{40}", policy.signing_identity))
    files = _MAC_TOOL_FILES if package.platform == "macos" else _IOS_TOOL_FILES
    pins = dict(policy.tool_sha256)
    require(len(pins) == len(policy.tool_sha256) and set(files).issubset(pins))
    try:
        for name in files:
            _root_owned_file(policy.tools_root / name, pins[name], limit=512 * 1024)
        host_home = pwd.getpwuid(os.geteuid()).pw_dir
        with tempfile.TemporaryDirectory(prefix="djc-protected-signing-") as work:
            directory = Path(work)
            signed = extract_sealed_unsigned_app(opened_package, directory, standalone_ipad=standalone_ipad,
                                                 macos=package.platform == "macos")
            environment = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": host_home,
                           "TMPDIR": work, "PYTHONNOUSERSITE": "1"}
            arguments = ["/bin/bash", str(policy.tools_root / files[0]), str(signed), policy.signing_identity]
            if package.platform == "macos":
                require(all(type(value) is str and re.fullmatch(r"[A-Fa-f0-9-]{8,64}", value)
                            for value in (policy.mac_mini_provisioning_udid, policy.macbook_provisioning_udid)))
                environment.update(
                    MAC_APP_PROFILE=str(_root_owned_file(policy.mac_app_profile, policy.mac_app_profile_sha256,
                                                         limit=2 * 1024 * 1024)),
                    MAC_WIDGET_PROFILE=str(_root_owned_file(policy.mac_widget_profile, policy.mac_widget_profile_sha256,
                                                            limit=2 * 1024 * 1024)),
                    MAC_MINI_PROVISIONING_UDID=policy.mac_mini_provisioning_udid,
                    MACBOOK_PROVISIONING_UDID=policy.macbook_provisioning_udid,
                )
            else:
                _qualify_ios_bundle_paths(signed)
                require(type(policy.ios_device_udid) is str and re.fullmatch(r"[A-Fa-f0-9-]{8,64}", policy.ios_device_udid))
                # The approved helper removes a bundled Watch target when no
                # separately qualified Watch is provided. Do not pass Watch or
                # TestFlight settings via this development-only closure.
                arguments.append(policy.ios_device_udid)
                if paired is not None:
                    from project_paired_signing import prepare
                    review, job, validate, capture_watch = paired
                    validate()
                    folder, verify_pair = prepare(signed, package, review, policy, job)
                    arguments.extend([review.pair.watch_udid, str(folder)])
                    environment.update(OPERATION="signed_host_receipt_only",
                                       GITHUB_REF="refs/heads/project-release-controller",
                                       MANIFEST_ID=json.loads(review.manifest)["manifest_id"],
                                       DJC_PROJECT_RELEASE=package.version + "-" + package.build)
                    validate()
            subprocess.run(arguments, cwd=policy.tools_root, env=environment, stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120, check=True)
            if paired is not None:
                validate()
                capture_watch(verify_pair())
                validate()
            yield signed
    except (OSError, subprocess.SubprocessError):
        raise ControllerUnavailable("Protected Apple signer unavailable") from None


def _reviewed_mobile_platform(review):
    if review is None:
        return None
    return {"iphone": "ios", "ipad": "ipados", "ipad-mini": "ipados"}.get(review.target)


def _reviewed_mac_target(review):
    return review is not None and review.target in ("macmini", "macbook")


def run_authenticated_development_release(
    *, pin, job, collector_policy, signer_policy, seal, signature, qualification, packaging,
    asset, source, private_unsigned_path, publish_redacted, now_ms, expires_at_ms, exclusive_job_guard=None,
    ipad_review=None,
):
    """End-to-end protected entry point for the one internal platform artifact.

    'publish_redacted' is the installed exclusive writer/readback port. The
    reference gives it canonical in-memory JSON only, never the signed tree.
    The caller authenticates all hosted witness metadata and the protected job.
    No untrusted process may supply those objects or the scoped publisher.
    """
    if exclusive_job_guard is not None:
        require(exclusive_job_guard() is True)
    package = verify_promoted_package(pin=pin, policy=collector_policy, seal=seal, signature=signature,
                                      qualification=qualification, packaging=packaging, asset=asset,
                                      source=source, now_ms=now_ms)
    require(0 < now_ms < expires_at_ms <= _exact_object(seal)["expires_at_ms"]
            and private_unsigned_path.lstat().st_size == asset.size)

    verified_watch = None

    def capture_watch(result):
        nonlocal verified_watch
        require(verified_watch is None)
        verified_watch = result

    @contextmanager
    def signer(*, opened_package, package):
        if exclusive_job_guard is not None:
            require(exclusive_job_guard() is True)
        if ipad_review is not None:
            from ipad_signed_custody import check_review, reserve, retain
            from signed_iphone_host_receipt import signed_tree_sha256
            if package.platform == "macos":
                require(pin.macos_widget_role is True and ipad_review.target in ("macmini", "macbook"))
                device = (signer_policy.mac_mini_provisioning_udid if ipad_review.target == "macmini"
                          else signer_policy.macbook_provisioning_udid)
            else:
                require(pin.mobile_playback_activity_role is True and pin.mobile_widget_role is True)
                device = signer_policy.ios_device_udid

            def validate():
                check_review(ipad_review, package, device,
                             exclusive_job_guard, expires_at_ms)

            validate()
            slot = reserve(ipad_review.directory, package)
            validate()
        options = {}
        if ipad_review is not None and ipad_review.target == "iphone":
            options["paired"] = (ipad_review, job, validate, capture_watch)
        with sign_checked_bundle(opened_package=opened_package, package=package, policy=signer_policy, **options,
                                 standalone_ipad=ipad_review is not None and package.platform == "ios") as app:
            if ipad_review is not None:
                original = signed_tree_sha256(app)
            yield app
            # Exceptions from either evidence readback skip retention.
            if ipad_review is not None:
                require(publish_redacted.complete and not publish_redacted.failed)
                retain(slot, app, original, package, job, ipad_review, validate)

    mobile_platform = _reviewed_mobile_platform(ipad_review)
    return run_internal_controller_reference(
        pin=pin, job=job, package=package, private_unsigned_path=private_unsigned_path, signing_adapter=signer,
        paired_target=ipad_review is not None and ipad_review.target == "iphone",
        watch_candidate_readback=(lambda: verified_watch) if mobile_platform == "ios" else None,
        **({"mac_release_target": True} if _reviewed_mac_target(ipad_review) else {}),
        **({"mobile_platform": mobile_platform} if mobile_platform is not None else {}),
        publish_redacted=publish_redacted, now_ms=now_ms, expires_at_ms=expires_at_ms,
    )


def run_authenticated_development_handoff(*, pin, job, source, now_ms, expires_at_ms,
        exclusive_job_is_current, upload_exact_member, read_by_id, **admission):
    """Protected job callsite; all three scoped host ports are mandatory."""
    from apple_redacted_push_evidence import ProtectedRunCoordinates
    from protected_apple_redacted_handoff import ProtectedAppleRedactedHandoff
    coordinates = ProtectedRunCoordinates(job.run.run, job.run.attempt, job.run.head_sha, source,
                                          pin.verifier_revision, job.job_id, expires_at_ms, now_ms)
    publisher = ProtectedAppleRedactedHandoff(coordinates=coordinates,
        exclusive_job_is_current=exclusive_job_is_current, upload_exact_member=upload_exact_member,
        read_by_id=read_by_id, require_playback_role=pin.mobile_playback_activity_role,
        require_mobile_widget=pin.mobile_widget_role, mobile_platform=_reviewed_mobile_platform(admission.get("ipad_review")),
        require_watch_widget=_reviewed_mobile_platform(admission.get("ipad_review")) == "ios",
        require_watch_moments=_reviewed_mobile_platform(admission.get("ipad_review")) == "ios",
        allow_mac_release_expiry=_reviewed_mac_target(admission.get("ipad_review")))
    receipt_ids = run_authenticated_development_release(pin=pin, job=job, source=source,
        now_ms=now_ms, expires_at_ms=expires_at_ms, publish_redacted=publisher,
        exclusive_job_guard=lambda: exclusive_job_is_current(coordinates), **admission)
    require(publisher.complete and not publisher.failed)
    return receipt_ids
