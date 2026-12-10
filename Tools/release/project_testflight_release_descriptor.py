"""Private, read-only TestFlight final-IPA release evidence; not a workflow."""

from contextlib import contextmanager
from dataclasses import dataclass
import hashlib
import os
from pathlib import Path
import stat
import struct
import tempfile
import unicodedata
from zipfile import ZIP_DEFLATED, ZIP_STORED, BadZipFile, ZipFile

from project_push_release_descriptor import KIND, _mobile_projection
from signed_host_distribution import (
    BUNDLE_ID, SIGNING_REQUIREMENT, build_receipt, read_signed_host, signed_executable_sha256, widget_distribution,
)
from signed_iphone_host_receipt import REPOSITORY, InvalidReceipt, canonical, require, signed_tree_sha256, valid
from signed_watch_release import (
    EXTENSION as WATCH_EXTENSION, InvalidWatchRelease, TEAM, WATCH, WIDGETKIT_POINT, WIDGET_KIND,
    read_signed_watch_release,
)

# Closed extraction scope; no arbitrary app choice. Ignore unrelated export
# members after validating the central directory and hashing the entire IPA.
APP_PARTS = ("Payload", "DJConnect.app")
MAX_ARCHIVE_BYTES = 805_306_368
MAX_MEMBER_BYTES = 268_435_456
MAX_EXPANDED_BYTES = 1_342_177_280
MAX_ENTRIES = 12_000
MAX_CENTRAL_BYTES = 16_777_216
BLOCK = 1024 * 1024


def _identity(st):
    # A legitimate verification read can update atime; keep content, change
    # times, identity, ownership, permissions and link count bound.
    return (st.st_dev, st.st_ino, st.st_mode, st.st_uid, st.st_gid, st.st_nlink, st.st_size,
            st.st_mtime_ns, st.st_ctime_ns, getattr(st, "st_flags", None))


def _digest(stream, size):
    stream.seek(0)
    value = hashlib.sha256()
    observed = 0
    while data := stream.read(BLOCK):
        observed += len(data)
        require(observed <= size)
        value.update(data)
    require(observed == size)
    stream.seek(0)
    return value.hexdigest()


def _central_entry_count(stream, size):
    # Standard single-disk ZIP only. Preflight directory size/count before
    # Python allocates its ZipInfo table; refuse ZIP64, embedded/trailing ZIPs
    # and archives that need two different parsers to identify the payload.
    tail_size = min(size, 65_557)
    stream.seek(size-tail_size)
    tail = stream.read(tail_size)
    require(len(tail) == tail_size)
    start = tail.rfind(b"PK\x05\x06")
    require(start >= 0 and len(tail) - start >= 22)
    _, disk, directory_disk, disk_count, count, central_size, central_offset, comment_len = struct.unpack_from(
        "<4s4H2LH", tail, start
    )
    require(disk == directory_disk == 0 and disk_count == count and 0 < count <= MAX_ENTRIES
            and 0 < central_size <= MAX_CENTRAL_BYTES
            and central_offset > 0 and central_offset + central_size == size - tail_size + start
            and comment_len <= 1024 and len(tail) - start == 22 + comment_len)
    stream.seek(0)
    require(stream.read(4) == b"PK\x03\x04")
    stream.seek(0)
    return count


def _member_name(info):
    raw = info.orig_filename
    require(type(raw) is str and raw == info.filename and 0 < len(raw.encode("utf-8")) <= 1024
            and not raw.startswith("/") and "\\" not in raw and ":" not in raw
            and unicodedata.normalize("NFC", raw) == raw
            and not any(unicodedata.category(char) in {"Cc", "Cf", "Cs", "Zl", "Zp"} for char in raw))
    parts = raw.removesuffix("/").split("/")
    require(1 <= len(parts) <= 24 and all(part not in ("", ".", "..") and len(part.encode("utf-8")) <= 240
                                          for part in parts))
    return tuple(parts)


def _members(archive):
    entries = archive.infolist()
    require(0 < len(entries) <= MAX_ENTRIES)
    nodes = {}
    selected = []
    total = 0
    for info in entries:
        parts = _member_name(info)
        mode = info.external_attr >> 16
        kind = stat.S_IFMT(mode)
        total += info.file_size
        require(0 <= info.file_size <= MAX_MEMBER_BYTES and total <= MAX_EXPANDED_BYTES
                and 0 <= info.compress_size <= MAX_ARCHIVE_BYTES
                and not info.flag_bits & 1 and info.compress_type in (ZIP_STORED, ZIP_DEFLATED)
                and not mode & (stat.S_ISUID | stat.S_ISGID | stat.S_ISVTX)
                and (kind in (0, stat.S_IFDIR) and info.file_size == 0 if info.is_dir()
                     else kind in (0, stat.S_IFREG)))
        # Reject case collisions on case-insensitive Apple volumes, including
        # spelling differences for implicit directory parents.
        for n in range(1, len(parts)+1):
            prefix = parts[:n]
            key = tuple(part.casefold() for part in prefix)
            last = n == len(parts)
            prior = nodes.get(key)
            if prior is not None:
                spelling, is_dir, explicit = prior
                require(spelling == prefix and is_dir and (not last or (info.is_dir() and not explicit)))
            nodes[key] = (prefix, info.is_dir() if last else True, last or (prior is not None and prior[2]))
        if parts[:2] == APP_PARTS:
            selected.append((parts, info, mode))
        elif len(parts) >= 2 and parts[0] == "Payload" and parts[1].casefold().endswith(".app"):
            require(False)  # No second or alternate Payload app.
    require(any(parts == APP_PARTS + ("Info.plist",) and not info.is_dir() for parts, info, _ in selected))
    return selected


def _extract(archive, selected, root):
    for parts, item, mode in selected:
        path = root.joinpath(*parts)
        if item.is_dir():
            path.mkdir(mode=0o700, parents=True, exist_ok=True)
            continue
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        copied = 0
        with archive.open(item) as source, path.open("xb") as target:
            while data := source.read(BLOCK):
                copied += len(data)
                require(copied <= item.file_size)
                target.write(data)
        require(copied == item.file_size)
        # Keep the exported executable bits when present; never make ZIP
        # content world accessible in the protected fixture directory.
        path.chmod(0o600 | (mode & 0o100))
    return root.joinpath(*APP_PARTS)


@contextmanager
def _opened_verified_ipa(ipa):
    initial = ipa.lstat()
    require(stat.S_ISREG(initial.st_mode) and initial.st_nlink == 1 and 0 < initial.st_size <= MAX_ARCHIVE_BYTES)
    with os.fdopen(os.open(ipa, os.O_RDONLY | os.O_NOFOLLOW), "rb") as stream:
        identity = _identity(initial)
        require(_identity(os.fstat(stream.fileno())) == identity)
        count = _central_entry_count(stream, initial.st_size)
        digest = _digest(stream, initial.st_size)
        with tempfile.TemporaryDirectory(prefix="djc-final-ipa-") as work:
            with ZipFile(stream) as archive:
                require(len(archive.infolist()) == count)
                signed = _extract(archive, _members(archive), Path(work))
            yield signed, digest
        require(_identity(os.fstat(stream.fileno())) == identity
                and _identity(ipa.lstat()) == identity
                and _digest(stream, initial.st_size) == digest
                and _identity(os.fstat(stream.fileno())) == identity
                and _identity(ipa.lstat()) == identity)


@dataclass(frozen=True)
class QualifiedWatchArtifact:
    """Independent protected-release package coordinates; not self-authenticating."""
    source_sha: str
    signed_ipa_sha256: str


def _watch_widget(app, *, qualification, ipa_digest, source_sha, tree, host, expires_at_ms):
    if qualification is None:
        return ()
    require(type(qualification) is QualifiedWatchArtifact
            and valid(r"[a-f0-9]{40}", qualification.source_sha) and qualification.source_sha == source_sha
            and valid(r"[a-f0-9]{64}", qualification.signed_ipa_sha256)
            and qualification.signed_ipa_sha256 == ipa_digest)
    payload = host["payload"]
    if 1 not in payload["device_families"]:
        return ()  # A signed iPad-only app is not a Watch companion.
    build = payload["signed_bundle_build"]
    try:
        # Watch signers are independently checked in the exact private
        # extraction; no iPhone or extension proof can replace Watch App Attest.
        roles = read_signed_watch_release(
            app, source_sha=source_sha, expected_source_sha=qualification.source_sha,
            signed_build=build, distribution="testflight", signed_parent_tree_sha256=tree,
        )
    except InvalidWatchRelease:
        return ()  # Keep the optional Watch role closed.
    watch = roles.get("watch_widget_host")
    ext = roles.get("watch_smart_stack_extension")
    if watch is None or ext is None:
        return ()
    for role, subject, bundle in (("watch_widget_host", watch, WATCH),
                                  ("watch_smart_stack_extension", ext, WATCH_EXTENSION)):
        require(type(subject) is dict and subject.get("role") == role and subject.get("platform") == "watchos"
                and subject.get("bundle_id") == bundle and subject.get("team_id") == TEAM
                and subject.get("candidate_sha") == source_sha and subject.get("signed_parent_tree_sha256") == tree
                and subject.get("signed_build") == build and subject.get("distribution") == "testflight"
                and subject.get("aps_environment_entitlement") == "production"
                and subject.get("apns_environment") == "production"
                and valid(r"[a-f0-9]{64}", subject.get("signed_executable_sha256")))
    if watch.get("app_attest_environment_entitlement") != "production":
        return ()
    watch_hash, ext_hash = watch["signed_executable_sha256"], ext["signed_executable_sha256"]
    require(valid(r"[a-f0-9]{64}", watch.get("signed_host_tree_sha256"))
            and ext.get("host_bundle_id") == WATCH and ext.get("host_signed_executable_sha256") == watch_hash
            and ext.get("signed_extension_point") == WIDGETKIT_POINT and ext.get("policy_widget_kind") == WIDGET_KIND
            and len({watch_hash, ext_hash, payload["signed_executable_sha256"]}) == 3)
    # Native Moment host evidence, even if independently present in roles,
    # belongs to a different protected producer and is never projected here.
    return (canonical({
        "schema_version": 1, "kind": KIND, "profile": "watch_widget_testflight", "platform": "watchos",
        "bundle_id": WATCH, "team_id": TEAM, "build": build, "source_sha": source_sha,
        "signed_artifact_sha256": ipa_digest, "signed_executable_sha256": watch_hash,
        "artifact_format": "sha256-ipa-v1", "distribution": "testflight", "apns_environment": "production",
        "app_attest_environment": "production", "app_attest_signing_shape": "production",
        "roles": ["watch_smart_stack"], "expires_at_ms": expires_at_ms,
        "extension_bundle_id": WATCH_EXTENSION, "extension_executable_sha256": ext_hash,
    }),)

def inspect_testflight_mobile_ipa(ipa: Path, *, source_sha, workflow_sha, run_id, run_attempt,
                                  expires_at_ms, now_ms, qualified_watch_artifact=None, require_playback_role=False):
    """Emit verified mobile roles and optional independently attested Smart Stack."""
    try:
        with _opened_verified_ipa(ipa) as (app, digest):
            tree = signed_tree_sha256(app)
            info, grants = read_signed_host(app, signing_requirement=SIGNING_REQUIREMENT)
            require(info.get("CFBundleIdentifier") == BUNDLE_ID
                    and info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"]
                    and info.get("CFBundlePackageType") == "APPL")
            host = build_receipt({
                "repository": REPOSITORY, "candidate_sha": source_sha, "relay_source_sha": workflow_sha,
                "run_id": run_id, "run_attempt": run_attempt, "distribution": "testflight",
            }, info, grants, digest, signed_executable_sha256(app, info))
            extension = app / "PlugIns" / "DJConnectWidget.appex"
            widget = None
            if extension.exists() or extension.is_symlink():
                groups = grants.get("com.apple.security.application-groups")
                require(isinstance(groups, list) and "group.dev.djconnect" in groups)
                widget = widget_distribution(app, host, include_watch=False)
            result = _mobile_projection(host, expires_at_ms=expires_at_ms, now_ms=now_ms, widgets=widget,
                                        require_playback_role=require_playback_role)
            result += _watch_widget(app, qualification=qualified_watch_artifact, ipa_digest=digest,
                                    source_sha=source_sha, tree=tree, host=host, expires_at_ms=expires_at_ms)
            require(signed_tree_sha256(app) == tree)
        return result
    except (OSError, UnicodeError, BadZipFile, RuntimeError, NotImplementedError):
        raise InvalidReceipt("Final TestFlight IPA evidence unavailable") from None
