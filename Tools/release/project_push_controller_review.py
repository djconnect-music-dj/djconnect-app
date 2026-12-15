"""Inert protected same-job controller reference.

It does not authenticate GitHub, sign, use a credential, unpack an archive or
upload. An approved controller would bind each trusted port independently.
Never call this with candidate-supplied run/asset facts or a caller-supplied
controller pin. No configured pins or operational entry point are present.
"""
from contextlib import contextmanager
from dataclasses import dataclass, replace
import hashlib
import json
import os
from pathlib import Path
import plistlib
import stat
import tempfile
from typing import BinaryIO, ContextManager, Protocol
from zipfile import BadZipFile, ZipFile

from apple_redacted_push_evidence import (
    ProtectedRunCoordinates, RedactedPublisher, emit_development_macos_reference,
    emit_development_mobile_reference,
)
from project_testflight_release_descriptor import _central_entry_count
from signed_iphone_host_receipt import InvalidReceipt, valid

REPOSITORY_ID = 1264041589
CI_PATH = ".github/workflows/ci.yml"
PACKAGE_PATH = ".github/workflows/apple-internal-unsigned-package.yml"
CONTROLLER_PATH = ".github/workflows/apple-project-release-controller.yml"
CONTROLLER_BRANCH = "project-release-controller"
JOB = "Sign and verify exact Apple push release"
ENVIRONMENT = "apple-project-release-signing"
RUNNER = "djconnect-apple-project-signer-macmini"
DIGEST = r"[a-f0-9]{64}"
GIT = r"[a-f0-9]{40}"
NUMBER = r"[1-9][0-9]{0,19}"
MAX_UNSIGNED_BYTES = 805_306_368


class ControllerUnavailable(ValueError):
    pass


def require(condition):
    if not condition:
        raise ControllerUnavailable("Protected Apple project release controller unavailable")


@dataclass(frozen=True)
class ControllerPin:
    # Reviewed immutable provenance from standing project policy, never a
    # workflow input; APP source advances independently.
    controller_revision: str
    controller_workflow_blob: str
    verifier_revision: str
    qualification_workflow_blob: str
    package_workflow_blob: str
    existing_private_asset_repository_id: int
    # Explicit protected opt-in; old alert-only controller pins stay unchanged.
    macos_widget_role: bool = False
    mobile_playback_activity_role: bool = False
    mobile_widget_role: bool = False


@dataclass(frozen=True)
class HostedRunWitness:
    """Already authenticated hosted metadata, not self-asserted JSON."""
    repository_id: int
    path: str
    head_sha: str
    workflow_blob: str
    branch: str
    event: str
    run: str
    attempt: str
    status: str
    conclusion: str


@dataclass(frozen=True)
class ControllerJobWitness:
    run: HostedRunWitness
    runner: str
    job: str
    job_id: str
    environment: str
    verifier_revision: str
    trusted_code_and_sole_uploader_verified: bool
    candidate_source_executed: bool


@dataclass(frozen=True)
class PackageWitness:
    """Approved asset facts independently corroborated against the builder run.

    The authenticators for package/source/load custody are not implemented.
    Existing package JSON alone doesn't prove controlled artifact lineage.
    """
    qualification_run: HostedRunWitness
    packaging_run: HostedRunWitness
    source_sha: str
    qualification_run_id: str
    packaging_workflow_sha: str
    packaging_run_id: str
    packaging_run_attempt: str
    platform: str
    version: str
    build: str
    bundle_id: str
    asset_name: str
    package_sha256: str
    unsigned_executable_sha256: str
    private_registry_id: int
    private_asset_id: str
    registry_is_private: bool
    registry_asset_sha256: str
    independent_package_origin_verified: bool


class IsolatedUnsignedPackageSigner(Protocol):
    def __call__(self, *, opened_package: BinaryIO, package: PackageWitness) -> ContextManager[Path]:
        """Pinned data-only extraction/signing into its own transient private scope.

        The reader is read-only. Never execute candidate code, reopen a
        user-supplied package path, expose private profiles, or retain final
        native bytes across jobs. Current test harness is synthetic only.
        """


def _run_is(run, *, path, branch, event, workflow_blob):
    return (type(run) is HostedRunWitness and run.repository_id == REPOSITORY_ID and run.path == path
            and run.branch == branch and run.event == event and run.workflow_blob == workflow_blob
            and valid(GIT, run.head_sha) and valid(NUMBER, run.run) and valid(NUMBER, run.attempt))


def _qualify(pin, job, package):
    require(type(pin) is ControllerPin and type(job) is ControllerJobWitness and type(package) is PackageWitness)
    require(all(valid(GIT, value) for value in (pin.controller_revision, pin.controller_workflow_blob,
                 pin.verifier_revision, pin.qualification_workflow_blob, pin.package_workflow_blob))
            and type(pin.existing_private_asset_repository_id) is int and pin.existing_private_asset_repository_id > 0)
    require(_run_is(job.run, path=CONTROLLER_PATH, branch=CONTROLLER_BRANCH,
                    event="workflow_dispatch", workflow_blob=pin.controller_workflow_blob)
            and job.run.head_sha == pin.controller_revision and job.run.status == "in_progress"
            and job.run.conclusion in ("", None)
            and job.runner == RUNNER and job.job == JOB and job.environment == ENVIRONMENT
            and valid(NUMBER, job.job_id) and job.verifier_revision == pin.verifier_revision
            and job.trusted_code_and_sole_uploader_verified is True and job.candidate_source_executed is False)
    ci, pack = package.qualification_run, package.packaging_run
    require(_run_is(ci, path=CI_PATH, branch="main", event="push", workflow_blob=pin.qualification_workflow_blob)
            and _run_is(pack, path=PACKAGE_PATH, branch="main", event="workflow_dispatch",
                        workflow_blob=pin.package_workflow_blob)
            and ci.status == pack.status == "completed" and ci.conclusion == pack.conclusion == "success"
            and ci.head_sha == package.source_sha and ci.run == package.qualification_run_id
            and pack.head_sha == package.packaging_workflow_sha
            and pack.run == package.packaging_run_id and pack.attempt == package.packaging_run_attempt
            and len({ci.run, pack.run, job.run.run}) == 3 and package.source_sha != job.run.head_sha
            and package.independent_package_origin_verified is True)
    variants = {"ios": ("dev.djconnect.ios", "iOS-iPadOS"), "macos": ("dev.djconnect.mac", "macOS")}
    require(package.platform in variants and valid(r"[0-9]+\.[0-9]+\.[0-9]+", package.version)
            and valid(NUMBER, package.build))
    bundle, label = variants[package.platform]
    require(package.bundle_id == bundle
            and package.asset_name == f"DJConnect-{label}-{package.version}-{package.build}-unsigned.zip"
            and valid(DIGEST, package.package_sha256) and valid(DIGEST, package.unsigned_executable_sha256)
            and package.registry_is_private is True and package.private_registry_id == pin.existing_private_asset_repository_id
            and valid(NUMBER, package.private_asset_id) and package.registry_asset_sha256 == package.package_sha256)


def _identity(st):
    return (st.st_dev, st.st_ino, st.st_mode, st.st_uid, st.st_gid, st.st_nlink, st.st_size,
            st.st_mtime_ns, st.st_ctime_ns, getattr(st, "st_flags", None))


def _check_exact_package(file, path, initial, digest):
    require(_identity(os.fstat(file.fileno())) == _identity(initial) and _identity(path.lstat()) == _identity(initial))
    file.seek(0)
    value = hashlib.sha256()
    size = 0
    while data := file.read(1024 * 1024):
        size += len(data)
        require(size <= initial.st_size)
        value.update(data)
    require(size == initial.st_size and value.hexdigest() == digest
            and _identity(os.fstat(file.fileno())) == _identity(initial) and _identity(path.lstat()) == _identity(initial))
    file.seek(0)


@contextmanager
def _private_read_only_snapshot(file, path, initial, digest):
    """Seal the bytes for signing without leaving a named package handoff."""
    require(_identity(os.fstat(file.fileno())) == _identity(initial) and _identity(path.lstat()) == _identity(initial))
    with tempfile.TemporaryDirectory(prefix="djc-controller-package-") as work:
        copy = Path(work) / "unsigned.zip"
        value = hashlib.sha256()
        size = 0
        file.seek(0)
        with os.fdopen(os.open(copy, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "wb") as target:
            while data := file.read(1024 * 1024):
                size += len(data)
                require(size <= initial.st_size)
                value.update(data)
                target.write(data)
        require(size == initial.st_size and value.hexdigest() == digest
                and _identity(os.fstat(file.fileno())) == _identity(initial)
                and _identity(path.lstat()) == _identity(initial))
        with os.fdopen(os.open(copy, os.O_RDONLY | os.O_NOFOLLOW), "rb") as source:
            copy.unlink()  # No file name re-open or write handle in the signer.
            require(not source.writable() and os.fstat(source.fileno()).st_nlink == 0)
            yield source


def _check_unsigned_bundle_identity(file, package, size):
    """Independently check the two pinned Apple stage members, never extract."""
    root = "DJConnect.app/Contents/" if package.platform == "macos" else "DJConnect.app/"
    try:
        # Same bounded ZIP directory preflight as exact IPA inputs. The Mac
        # package legitimately has framework symlinks: this probe reads only
        # two closed, regular root members; it never unpacks those links.
        count = _central_entry_count(file, size)
        with ZipFile(file) as zipped:
            infos = zipped.infolist()
            require(len(infos) == count)

            def regular_member(name, maximum):
                candidates = [i for i in infos if i.filename.casefold() == name.casefold()]
                require(len(candidates) == 1)
                item = candidates[0]
                require(item.orig_filename == item.filename == name and not item.is_dir()
                        and stat.S_IFMT(item.external_attr >> 16) in (0, stat.S_IFREG)
                        and not item.flag_bits & 1 and 0 < item.file_size <= maximum)
                return item

            plist_file = regular_member(root + "Info.plist", 128 * 1024)
            with zipped.open(plist_file) as member:
                info = plistlib.loads(member.read(128 * 1024 + 1))
            require(type(info) is dict and info.get("CFBundleIdentifier") == package.bundle_id
                    and info.get("CFBundleShortVersionString") == package.version
                    and info.get("CFBundleVersion") == package.build)
            executable = info.get("CFBundleExecutable")
            require(valid(r"[A-Za-z0-9_-]+", executable))
            name = root + ("MacOS/" if package.platform == "macos" else "") + executable
            subject = regular_member(name, 134_217_728)
            value = hashlib.sha256()
            observed = 0
            with zipped.open(subject) as member:
                while data := member.read(1024 * 1024):
                    observed += len(data)
                    require(observed <= subject.file_size)
                    value.update(data)
            require(observed == subject.file_size and value.hexdigest() == package.unsigned_executable_sha256)
    except (InvalidReceipt, BadZipFile, OSError, ValueError, RuntimeError, NotImplementedError):
        raise ControllerUnavailable("Protected Apple project release controller unavailable") from None
    file.seek(0)


def run_internal_controller_reference(
    *, pin: ControllerPin, job: ControllerJobWitness, package: PackageWitness, private_unsigned_path: Path,
    signing_adapter: IsolatedUnsignedPackageSigner, publish_redacted: RedactedPublisher, now_ms: int, expires_at_ms: int,
    paired_target=False, mobile_platform=None, watch_candidate_readback=None, mac_release_target=False,
) -> tuple[str, str]:
    """Only internal signed-tree profiles. An injected signer is never provided here."""
    _qualify(pin, job, package)
    source = package.source_sha
    coordinates = ProtectedRunCoordinates(job.run.run, job.run.attempt, job.run.head_sha, source,
                                         pin.verifier_revision, job.job_id, expires_at_ms, now_ms)
    coordinates.common()
    demand_profile = "ios_internal" if package.platform == "ios" else "macos_internal"
    require(type(pin.macos_widget_role) is bool and type(pin.mobile_playback_activity_role) is bool)
    require(type(pin.mobile_widget_role) is bool)
    require(mobile_platform is None or (package.platform == "ios" and mobile_platform in ("ios", "ipados")))
    platform_options = {"mobile_platform": mobile_platform} if mobile_platform is not None else {}
    with_widget = package.platform == "ios" and pin.mobile_widget_role
    with_playback = package.platform == "ios" and pin.mobile_playback_activity_role
    with_mac_widget = package.platform == "macos" and pin.macos_widget_role
    require(type(mac_release_target) is bool and (not mac_release_target or with_mac_widget))
    expected_profiles = {demand_profile, "macos_widget_internal"} if with_mac_widget else {demand_profile}
    if with_widget:
        expected_profiles.add("ios_widget_internal")
    require(type(paired_target) is bool and (not paired_target or (with_widget and with_playback and mobile_platform == "ios")))
    require((watch_candidate_readback is not None) is paired_target)
    if paired_target:
        require(callable(watch_candidate_readback))
        expected_profiles.update(("watch_widget_internal", "watch_moments_internal"))
    initial = private_unsigned_path.lstat()
    require(stat.S_ISREG(initial.st_mode) and initial.st_nlink == 1 and initial.st_uid == os.getuid()
            and stat.S_IMODE(initial.st_mode) == 0o600 and 0 < initial.st_size <= MAX_UNSIGNED_BYTES)
    emitter = emit_development_mobile_reference if package.platform == "ios" else emit_development_macos_reference

    def redacted_only(*, artifact_name, member_name, json_bytes):
        require(type(json_bytes) is bytes and 0 < len(json_bytes) <= 16_384)
        payload = json.loads(json_bytes)
        require(type(payload) is dict and payload.get("source_sha") == source)
        if payload.get("kind") == "project_push_role_evidence_v1":
            records = payload.get("descriptors")
            require(type(records) is list and bool(records))
            profiles = set()
            for record in records:
                item = json.loads(record)
                require(item.get("profile") in expected_profiles and item.get("source_sha") == source
                        and item.get("bundle_id") == ("dev.djconnect.ios.watch" if item["profile"] in ("watch_widget_internal", "watch_moments_internal")
                                                      else package.bundle_id) and item.get("build") == package.build)
                profiles.add(item["profile"])
            require(profiles == expected_profiles and (not with_mac_widget or len(records) == 2))
        else:
            require(payload.get("kind") == "project_push_redacted_verification_v1")
        return publish_redacted(artifact_name=artifact_name, member_name=member_name, json_bytes=json_bytes)

    with os.fdopen(os.open(private_unsigned_path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as file:
        with _private_read_only_snapshot(file, private_unsigned_path, initial, package.package_sha256) as sealed:
            _check_unsigned_bundle_identity(sealed, package, initial.st_size)
            with signing_adapter(opened_package=sealed, package=package) as privately_signed:
                _check_exact_package(file, private_unsigned_path, initial, package.package_sha256)
                # Signature, full stable tree and exact signed executable are
                # read inside the signer's same isolated staging lifetime.
                if with_mac_widget:
                    release_coordinates = coordinates
                    if mac_release_target:
                        from project_macos_release_descriptor import signed_macos_release_expiry
                        from signed_host_distribution import signed_tree_sha256
                        original_tree = signed_tree_sha256(privately_signed)
                        release_expiry = signed_macos_release_expiry(privately_signed, now_ms=now_ms)
                        require(signed_tree_sha256(privately_signed) == original_tree)
                        release_coordinates = replace(coordinates, expires_at_ms=release_expiry)
                    return emitter(privately_signed, release_coordinates, redacted_only, require_widget_role=True)
                if with_widget:
                    release_coordinates = coordinates
                    if mobile_platform is not None:
                        from project_push_release_descriptor import signed_mobile_release_expiry
                        from signed_host_distribution import signed_tree_sha256
                        original_tree = signed_tree_sha256(privately_signed)
                        release_expiry = signed_mobile_release_expiry(
                            privately_signed, now_ms=now_ms, paired_target=paired_target)
                        require(signed_tree_sha256(privately_signed) == original_tree)
                        release_coordinates = replace(coordinates, expires_at_ms=release_expiry)
                    return emitter(privately_signed, release_coordinates, redacted_only,
                                   require_playback_role=with_playback, require_mobile_widget=True,
                                   **({"paired_target": True, "watch_candidate": watch_candidate_readback()}
                                      if paired_target else {}), **platform_options)
                if with_playback:
                    return emitter(privately_signed, coordinates, redacted_only, require_playback_role=True, **platform_options)
                return emitter(privately_signed, coordinates, redacted_only, **platform_options)
