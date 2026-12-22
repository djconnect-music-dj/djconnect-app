"""Inert same-job Apple producer for the proposed keyless review wire.

No concrete publisher or hosted invocation is defined here. Hosted provenance,
exclusive upload authority and the protected caller's clock/policy are
separate prerequisites, not inferred from this module's output.
"""

from dataclasses import dataclass
import hashlib
from io import BytesIO
import json
from pathlib import Path
import stat
import subprocess
from typing import Optional, Protocol
from zipfile import BadZipFile, ZipFile

from project_macos_release_descriptor import inspect_development_macos_tree
from project_push_release_descriptor import (PLAYBACK_FIELD, PRIVATE_PLAYBACK_SCOPE,
    inspect_development_mobile_tree)
from project_testflight_release_descriptor import QualifiedWatchArtifact, inspect_testflight_mobile_ipa
from signed_iphone_host_receipt import canonical, valid

NUMBER = r"[1-9][0-9]{0,19}"
GIT = r"[a-f0-9]{40}"
DIGEST = r"[a-f0-9]{64}"
MAX_JSON = 16_384
MAX_ZIP = 32_768
MAX_SAFE = 9_007_199_254_740_991
DESCRIPTOR_KEYS = frozenset({
    "schema_version", "kind", "profile", "platform", "bundle_id", "team_id", "build", "source_sha",
    "signed_artifact_sha256", "signed_executable_sha256", "artifact_format", "distribution",
    "apns_environment", "app_attest_environment", "app_attest_signing_shape", "roles", "expires_at_ms",
})


class EvidenceUnavailable(ValueError):
    pass


def require(condition):
    if not condition:
        raise EvidenceUnavailable("Redacted Apple project release evidence unavailable")


@dataclass(frozen=True)
class ProtectedRunCoordinates:
    run_id: str
    run_attempt: str
    workflow_head_sha: str
    source_sha: str
    verifier_revision: str
    verifier_job_id: str
    expires_at_ms: int
    now_ms: int

    def common(self):
        require(all(valid(NUMBER, item) for item in (self.run_id, self.run_attempt, self.verifier_job_id))
                and all(valid(GIT, item) for item in (self.workflow_head_sha, self.source_sha, self.verifier_revision))
                and type(self.now_ms) is int and type(self.expires_at_ms) is int
                and 0 < self.now_ms < self.expires_at_ms <= MAX_SAFE)
        return {key: getattr(self, key) for key in
                ("run_id", "run_attempt", "workflow_head_sha", "source_sha", "verifier_revision")}


@dataclass(frozen=True)
class StoredRedactedArtifact:
    artifact_id: str
    artifact_name: str
    actions_digest: str
    run_id: str
    run_attempt: str
    workflow_head_sha: str
    # The protected publisher must read back the newly uploaded redacted
    # Actions ZIP by immutable ID and its independently queried metadata.
    archive_bytes: bytes
    expired: bool


class RedactedPublisher(Protocol):
    def __call__(self, *, artifact_name: str, member_name: str, json_bytes: bytes) -> StoredRedactedArtifact:
        """Publish exactly one small redacted member; no supplied path or package."""


def _check_readback(stored, context, artifact_name, payload):
    require(type(stored) is StoredRedactedArtifact and valid(NUMBER, stored.artifact_id)
            and stored.artifact_name == artifact_name and stored.run_id == context.run_id
            and stored.run_attempt == context.run_attempt and stored.workflow_head_sha == context.workflow_head_sha
            and stored.expired is False and valid("sha256:" + DIGEST, stored.actions_digest))
    archive = stored.archive_bytes
    require(type(archive) is bytes and 0 < len(archive) <= MAX_ZIP
            and stored.actions_digest == "sha256:" + hashlib.sha256(archive).hexdigest())
    try:
        with ZipFile(BytesIO(archive)) as zipped:
            members = zipped.infolist()
            require(len(members) == 1)
            item = members[0]
            kind = stat.S_IFMT(item.external_attr >> 16)
            require(item.filename == artifact_name + ".json" and not item.is_dir()
                    and kind in (0, stat.S_IFREG) and not item.flag_bits & 1
                    and item.file_size == len(payload) <= MAX_JSON)
            with zipped.open(item) as file:
                require(file.read(MAX_JSON + 1) == payload)
    except (BadZipFile, RuntimeError, NotImplementedError, OSError):
        raise EvidenceUnavailable("Redacted Apple project release evidence unavailable") from None


def _descriptors(app, context, profile="ios_internal", qualified_watch_artifact=None, *, require_mac_widget=False, require_playback_role=False, require_mobile_widget=False, paired_target=False, mobile_platform=None, watch_candidate=None):
    require(type(require_mac_widget) is bool and (not require_mac_widget or profile == "macos_internal"))
    require(type(require_playback_role) is bool and (not require_playback_role or profile in ("ios_internal", "ios_testflight")))
    require(type(require_mobile_widget) is bool and (not require_mobile_widget or profile == "ios_internal"))
    require(mobile_platform is None or (profile == "ios_internal"
            and mobile_platform in ("ios", "ipados")
            and (not paired_target or mobile_platform == "ios")))
    production = profile == "ios_testflight"
    if profile == "macos_internal":
        reader, platforms, bundle_id, realm, shape = (inspect_development_macos_tree, ("macos",),
            "dev.djconnect.mac", "production", "mac_cdhash_no_environment")
    elif production:
        reader, platforms, bundle_id, realm, shape = (inspect_testflight_mobile_ipa, ("ios", "ipados"),
            "dev.djconnect.ios", "production", "production")
    else:
        require(profile == "ios_internal")
        reader, platforms, bundle_id, realm, shape = (inspect_development_mobile_tree, ("ios", "ipados"),
            "dev.djconnect.ios", "development", "development")
    expected_artifact_format = "sha256-ipa-v1" if production else "djconnect-signed-app-tree-v1"
    extension_fields = {"extension_bundle_id", "extension_executable_sha256"}
    if qualified_watch_artifact is not None:
        require(production and type(qualified_watch_artifact) is QualifiedWatchArtifact)
    reader_options = {} if qualified_watch_artifact is None else {"qualified_watch_artifact": qualified_watch_artifact}
    if paired_target:
        require(paired_target is True and require_mobile_widget and require_playback_role and profile == "ios_internal")
        reader_options["paired_target"] = True
    if require_mac_widget:
        reader_options["require_widget_role"] = True
    if require_mobile_widget:
        reader_options["require_mobile_widget"] = True
    if require_playback_role:
        reader_options["require_playback_role"] = True
    try:
        candidates = reader(
            app, source_sha=context.source_sha, workflow_sha=context.workflow_head_sha,
            run_id=context.run_id, run_attempt=context.run_attempt,
            expires_at_ms=context.expires_at_ms, now_ms=context.now_ms, **reader_options,
        )
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError):
        raise EvidenceUnavailable("Redacted Apple project release evidence unavailable") from None
    require(type(candidates) is tuple and 1 <= len(candidates) <= (len(platforms) * 2 + 1 if production else len(platforms) * (1 + int(require_mobile_widget)) + int(require_mac_widget) + int(paired_target))
            and all(type(raw) is bytes and 1 <= len(raw) <= 4096 for raw in candidates))
    values = []
    subjects = set()
    host_rows = {}
    widget_rows = {}
    watch_pair = None
    for raw in sorted(candidates):
        try:
            d = json.loads(raw)
        except (ValueError, UnicodeError):
            raise EvidenceUnavailable("Redacted Apple project release evidence unavailable") from None
        require(type(d) is dict)
        is_mac_widget = require_mac_widget and d.get("profile") == "macos_widget_internal"
        is_widget = (is_mac_widget or (production and d.get("profile") == "ios_widget_testflight")
                     or (require_mobile_widget and d.get("profile") == "ios_widget_internal"))
        is_public_watch = production and d.get("profile") == "watch_widget_testflight"
        is_internal_watch = paired_target and d.get("profile") == "watch_widget_internal"
        is_watch = is_public_watch or is_internal_watch
        if is_watch:
            require((not is_public_watch or qualified_watch_artifact is not None) and d.get("platform") == "watchos")
        activity = require_playback_role and not (is_widget or is_watch)
        expected_keys = DESCRIPTOR_KEYS | (extension_fields if is_widget or is_watch else set())
        if is_mac_widget:
            expected_keys |= {"mac_cdhash_sha256"}
            require(valid(DIGEST, d.get("mac_cdhash_sha256")))
        if activity:
            expected_keys |= {PLAYBACK_FIELD}
        require(set(d) == expected_keys
                and (not activity or d.get(PLAYBACK_FIELD) == PRIVATE_PLAYBACK_SCOPE)
                and canonical(d) == raw and type(d["schema_version"]) is int and d["schema_version"] == 1
                and d["kind"] == "apple_project_push_release_v1" and d["source_sha"] == context.source_sha
                and type(d["expires_at_ms"]) is int and d["expires_at_ms"] == context.expires_at_ms
                and (is_watch or is_widget or d["profile"] == profile)
                and (is_watch or d["platform"] in platforms)
                and d["bundle_id"] == ("dev.djconnect.ios.watch" if is_watch else bundle_id)
                and d["team_id"] == "ZEML4LPXH4"
                and d["artifact_format"] == expected_artifact_format
                and d["distribution"] == ("testflight" if production else "development")
                and d["apns_environment"] == ("production" if production else "sandbox")
                and d["app_attest_environment"] == realm and d["app_attest_signing_shape"] == shape
                and valid(NUMBER, d["build"]) and valid(DIGEST, d["signed_artifact_sha256"])
                and valid(DIGEST, d["signed_executable_sha256"])
                and d["roles"] == (["watch_smart_stack"] if is_watch else
                                   ["widgetkit"] if is_widget else
                                   ["ask_dj", "live_activity", "moments"] if activity else ["ask_dj", "moments"])
                and (d["profile"], d["platform"]) not in subjects)
        if is_widget or is_watch:
            expected_extension = ("dev.djconnect.ios.watch.complications" if is_watch
                                  else "dev.djconnect.mac.track-insight-widget" if is_mac_widget
                                  else "dev.djconnect.ios.track-insight-widget")
            require(d["extension_bundle_id"] == expected_extension
                    and valid(DIGEST, d["extension_executable_sha256"])
                    and d["extension_executable_sha256"] != d["signed_executable_sha256"])
            if is_watch:
                require(watch_pair is None and (not is_public_watch
                        or d["signed_artifact_sha256"] == qualified_watch_artifact.signed_ipa_sha256))
                watch_pair = (d["signed_executable_sha256"], d["extension_executable_sha256"])
            else:
                widget_rows[d["platform"]] = (d["signed_executable_sha256"], d["extension_executable_sha256"])
        else:
            host_rows[d["platform"]] = d["signed_executable_sha256"]
        if values:
            ignored = {"platform", "profile", "roles", "bundle_id", "signed_executable_sha256", PLAYBACK_FIELD, "mac_cdhash_sha256"} | extension_fields
            require({key: value for key, value in d.items() if key not in ignored} ==
                    {key: value for key, value in json.loads(values[0]).items() if key not in ignored})
        values.append(raw.decode("ascii"))
        subjects.add((d["profile"], d["platform"]))
    require(bool(host_rows) and len(set(host_rows.values())) == 1
            and (not widget_rows or (set(widget_rows) == set(host_rows)
                and len(set(widget_rows.values())) == 1
                and all(host_rows[platform] == pair[0] for platform, pair in widget_rows.items()))))
    if require_mac_widget:
        require(set(host_rows) == set(widget_rows) == {"macos"})
    if require_mobile_widget:
        require((mobile_platform or "ipados") in widget_rows)
    require((watch_candidate is not None) is paired_target)
    require(not paired_target or watch_pair is not None)
    if watch_pair is not None:
        used = set(host_rows.values()) | {pair[1] for pair in widget_rows.values()}
        require("ios" in host_rows and len(set(watch_pair)) == 2 and not used.intersection(watch_pair))
    if paired_target:
        from project_push_release_descriptor import project_verified_watch_moments
        stack, = [json.loads(raw) for raw in values if json.loads(raw)["platform"] == "watchos"]
        try:
            native_watch = project_verified_watch_moments(
                app, stack, watch_candidate, workflow_sha=context.workflow_head_sha,
                run_id=context.run_id, run_attempt=context.run_attempt,
            )
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError):
            raise EvidenceUnavailable("Redacted Apple project release evidence unavailable") from None
        values = sorted([*values, native_watch.decode("ascii")])
    if mobile_platform is not None:
        require(mobile_platform in host_rows)
        return [raw for raw in values if json.loads(raw)["platform"] == mobile_platform
                or paired_target and json.loads(raw)["platform"] == "watchos"]
    return values


def emit_development_mobile_reference(app: Path, context: ProtectedRunCoordinates,
                                      publish_redacted: RedactedPublisher, *, require_playback_role: bool = False,
                                      require_mobile_widget: bool = False, paired_target=False,
                                      mobile_platform=None, watch_candidate=None) -> tuple[str, str]:
    """Inspect final signed iOS/iPad development bytes and emit redacted-only records.

    Prepared coordinates originate out-of-band from the protected job. The
    uploader is a trusted dependency; no CLI, capability or configuration is
    installed here. Fail closed on any inconsistent bundle, attempt or readback.
    """
    return _emit(app, context, publish_redacted, "ios_internal", require_playback_role=require_playback_role,
                 require_mobile_widget=require_mobile_widget, paired_target=paired_target, mobile_platform=mobile_platform,
                               watch_candidate=watch_candidate)


def emit_development_macos_reference(app: Path, context: ProtectedRunCoordinates,
                                     publish_redacted: RedactedPublisher, *,
                                     require_widget_role: bool = False) -> tuple[str, str]:
    """Explicit dual-role mode requires both independent signed executables."""
    return _emit(app, context, publish_redacted, "macos_internal", require_mac_widget=require_widget_role)


def emit_testflight_mobile_reference(ipa: Path, context: ProtectedRunCoordinates,
                                     publish_redacted: RedactedPublisher, *,
                                     qualified_watch_artifact: Optional[QualifiedWatchArtifact] = None,
                                     require_playback_role: bool = False) -> tuple[str, str]:
    """Use the same inert redacted wire, joining to the exact final IPA."""
    return _emit(ipa, context, publish_redacted, "ios_testflight", qualified_watch_artifact,
                 require_playback_role=require_playback_role)


def _emit(app, context, publish_redacted, profile, qualified_watch_artifact=None, *, require_mac_widget=False, require_playback_role=False, require_mobile_widget=False, paired_target=False, mobile_platform=None, watch_candidate=None):
    exact = context.common()
    descriptors = _descriptors(app, context, profile, qualified_watch_artifact, require_mac_widget=require_mac_widget, require_playback_role=require_playback_role,
                               require_mobile_widget=require_mobile_widget, paired_target=paired_target, mobile_platform=mobile_platform,
                               watch_candidate=watch_candidate)
    tag = context.run_id + "-" + context.run_attempt
    evidence_name = "project-push-role-evidence-" + tag
    report_name = "project-push-verification-" + tag
    evidence = canonical(exact | {"kind": "project_push_role_evidence_v1", "descriptors": descriptors})
    require(len(evidence) <= MAX_JSON)
    stored = publish_redacted(artifact_name=evidence_name, member_name=evidence_name + ".json", json_bytes=evidence)
    _check_readback(stored, context, evidence_name, evidence)
    report = canonical(exact | {
        "kind": "project_push_redacted_verification_v1", "verifier_job_id": context.verifier_job_id,
        "role_evidence_artifact_id": stored.artifact_id, "role_evidence_artifact_digest": stored.actions_digest,
        "descriptor_digests": sorted(hashlib.sha256(raw.encode("ascii")).hexdigest() for raw in descriptors),
    })
    require(len(report) <= MAX_JSON)
    review = publish_redacted(artifact_name=report_name, member_name=report_name + ".json", json_bytes=report)
    _check_readback(review, context, report_name, report)
    require(review.artifact_id != stored.artifact_id)
    return stored.artifact_id, review.artifact_id
