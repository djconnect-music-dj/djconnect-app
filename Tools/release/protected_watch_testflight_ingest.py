"""Observe the authorised final Watch-inclusive TestFlight IPA, never sign/run it."""
from contextlib import contextmanager
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import stat
import tempfile

from apple_redacted_push_evidence import ProtectedRunCoordinates, emit_testflight_mobile_reference
from project_push_controller_review import (
    CI_PATH, CONTROLLER_BRANCH, CONTROLLER_PATH, ENVIRONMENT, JOB, REPOSITORY_ID, RUNNER,
    ControllerJobWitness, ControllerPin, HostedRunWitness, _identity, _run_is, require,
)
from project_testflight_release_descriptor import QualifiedWatchArtifact, _opened_verified_ipa
from protected_apple_release_adapters import (
    ApprovedPrivateAsset, NUMBER, SHA1, SHA256, _exact_object, _verify_collector_signature, canonical,
)
from signed_iphone_host_receipt import signed_tree_sha256
from signed_watch_release import APP_GROUP, EXTENSION, MOMENTS_ROLE, TEAM, WATCH, WIDGETKIT_POINT, WIDGET_KIND, _read_signed, read_signed_watch_release

TESTFLIGHT_PATH = ".github/workflows/testflight-beta.yml"
MAX_IPA = 805_306_368


@dataclass(frozen=True)
class WatchPromotionPin:
    qualification_workflow_blob: str
    testflight_workflow_blob: str
    private_registry_repository_id: int


@dataclass(frozen=True)
class VerifiedWatchPackage:
    ipa: Path
    smart_stack: QualifiedWatchArtifact
    # A static observation for the *separate* native Watch role verifier.
    # Never pass it to the ordinary two-artifact writer or a runtime registry.
    native_moments: bytes


def _watch_promotion(*, pin, collector, seal, signature, qualification, export_run, asset,
                     source_sha, release_tag, context):
    require(type(pin) is WatchPromotionPin and type(qualification) is HostedRunWitness
            and type(export_run) is HostedRunWitness and type(asset) is ApprovedPrivateAsset
            and type(context) is ProtectedRunCoordinates and type(source_sha) is str and SHA1.fullmatch(source_sha)
            and type(release_tag) is str and release_tag.startswith("v")
            and type(pin.qualification_workflow_blob) is str and SHA1.fullmatch(pin.qualification_workflow_blob)
            and type(pin.testflight_workflow_blob) is str and SHA1.fullmatch(pin.testflight_workflow_blob)
            and _run_is(qualification, path=CI_PATH, branch="main", event="push",
                        workflow_blob=pin.qualification_workflow_blob)
            and _run_is(export_run, path=TESTFLIGHT_PATH, branch="main", event="workflow_dispatch",
                        workflow_blob=pin.testflight_workflow_blob)
            and qualification.status == export_run.status == "completed"
            and qualification.conclusion == export_run.conclusion == "success"
            and source_sha == context.source_sha == qualification.head_sha
            and len({qualification.run, export_run.run, context.run_id}) == 3
            and context.workflow_head_sha != source_sha
            and type(pin.private_registry_repository_id) is int and pin.private_registry_repository_id > 0
            and type(asset.repository_id) is int and asset.repository_id == pin.private_registry_repository_id
            and asset.private is True and type(asset.identifier) is str and NUMBER.fullmatch(asset.identifier)
            and type(asset.name) is str and asset.name.endswith(".ipa") and "/" not in asset.name
            and type(asset.sha256) is str and SHA256.fullmatch(asset.sha256)
            and type(asset.size) is int and 0 < asset.size <= MAX_IPA)
    context.common()
    record = _exact_object(seal)
    _verify_collector_signature(collector, seal, signature)
    expected = {
        "schema_version": 1, "kind": "apple_independent_signed_watch_testflight_v1",
        "policy_id": collector.policy_id, "application_repository_id": REPOSITORY_ID,
        "source_sha": source_sha, "release_tag": release_tag,
        "qualification_run": qualification.run, "qualification_attempt": qualification.attempt,
        "qualification_workflow_blob": qualification.workflow_blob,
        "export_run": export_run.run, "export_attempt": export_run.attempt,
        "export_workflow_head": export_run.head_sha, "export_workflow_blob": export_run.workflow_blob,
        "registry_repository_id": asset.repository_id, "asset_id": asset.identifier, "asset_name": asset.name,
        "signed_ipa_sha256": asset.sha256, "signed_ipa_size": asset.size,
        "distribution": "testflight", "apns_environment": "production", "app_attest_environment": "production",
    }
    private_fields = {"version", "build", "signed_parent_tree_sha256", "issued_at_ms", "expires_at_ms"}
    require(record.keys() == (set(expected) | private_fields)
            and all(type(record[k]) is type(v) and record[k] == v for k, v in expected.items()))
    version, build = record["version"], record["build"]
    tree, issued, expiry = record["signed_parent_tree_sha256"], record["issued_at_ms"], record["expires_at_ms"]
    require(type(version) is str and len(version) <= 32
            and len(version.split(".")) == 3 and all(part.isascii() and part.isdecimal() for part in version.split("."))
            and release_tag == "v" + version and type(build) is str and NUMBER.fullmatch(build)
            and type(tree) is str and SHA256.fullmatch(tree)
            and type(issued) is type(expiry) is int and 0 < issued <= context.now_ms < context.expires_at_ms <= expiry
            and expiry - issued <= 86_400_000)
    return version, build, tree


@contextmanager
def _checked_snapshot(path, asset):
    initial = path.lstat()
    require(stat.S_ISREG(initial.st_mode) and initial.st_nlink == 1 and initial.st_size == asset.size
            and initial.st_uid == os.geteuid() and stat.S_IMODE(initial.st_mode) == 0o600)
    with tempfile.TemporaryDirectory(prefix="djc-final-watch-ipa-") as folder:
        private = Path(folder) / "sealed.ipa"
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(descriptor, "rb") as source, os.fdopen(os.open(private, os.O_CREAT | os.O_EXCL | os.O_WRONLY,
                                                                     0o400), "wb") as destination:
            require(os.path.samestat(os.fstat(source.fileno()), initial))
            seen, digest = 0, hashlib.sha256()
            while chunk := source.read(1024 * 1024):
                seen += len(chunk)
                require(seen <= asset.size)
                digest.update(chunk)
                destination.write(chunk)
            require(seen == asset.size and digest.hexdigest() == asset.sha256 and _identity(os.fstat(source.fileno())) == _identity(initial))
        yield private


def _native_projection(roles, *, context, asset, build, tree):
    """Emit only the separate canonical native Watch proof, never ordinary intake."""
    host, extension, moment = (roles.get(key) for key in
                               ("watch_widget_host", "watch_smart_stack_extension", "watch_moment_alert_host"))
    for role, identifier, facts in (
        ("watch_widget_host", WATCH, host), ("watch_smart_stack_extension", EXTENSION, extension),
        ("watch_moment_alert_host", WATCH, moment),
    ):
        require(type(facts) is dict and all(facts.get(key) == value for key, value in {
            "role": role, "platform": "watchos", "bundle_id": identifier, "team_id": TEAM,
            "application_identifier": f"{TEAM}.{identifier}", "signed_build": build, "distribution": "testflight",
            "apns_environment": "production", "aps_environment_entitlement": "production",
            "candidate_sha": context.source_sha, "signed_parent_tree_sha256": tree, "app_group": APP_GROUP,
        }.items()) and type(facts.get("signed_executable_sha256")) is str
                and SHA256.fullmatch(facts["signed_executable_sha256"]))
    binary_hash = host["signed_executable_sha256"]
    require(extension["signed_executable_sha256"] != binary_hash
            and extension.get("host_bundle_id") == WATCH and extension.get("host_signed_executable_sha256") == binary_hash
            and extension.get("signed_extension_point") == WIDGETKIT_POINT and extension.get("policy_widget_kind") == WIDGET_KIND
            and host.get("app_attest_environment_entitlement") == "production"
            and moment.get("app_attest_environment_entitlement") == "production"
            and host.get("signed_host_tree_sha256") == moment.get("signed_host_tree_sha256")
            and type(host.get("signed_host_tree_sha256")) is str and SHA256.fullmatch(host["signed_host_tree_sha256"])
            and moment["signed_executable_sha256"] == binary_hash and moment.get("signed_capability") == MOMENTS_ROLE
            and moment.get("signed_app_attest_environment_marker") == "production")
    return canonical({
        "schema_version": 1, "kind": "apple_project_push_release_v1", "profile": "watch_moments_testflight",
        "platform": "watchos", "bundle_id": WATCH, "team_id": TEAM, "build": build, "source_sha": context.source_sha,
        "signed_artifact_sha256": asset.sha256, "signed_executable_sha256": binary_hash,
        "artifact_format": "sha256-ipa-v1", "distribution": "testflight", "apns_environment": "production",
        "app_attest_environment": "production", "app_attest_signing_shape": "production",
        "roles": ["watch_moments"], "expires_at_ms": context.expires_at_ms,
        "signed_capability": MOMENTS_ROLE, "signed_app_attest_environment_marker": "production",
    })


@contextmanager
def verify_independently_sealed_testflight_watch(*, private_ipa, context, **admission):
    """Give the protected job a qualified input; leave both actual outputs to approved ports.

    After an independent native proof intake is qualified, the caller can send
    it through that separate restricted path. The existing canonical Apple
    emitter accepts the private IPA and smart_stack qualifier for ordinary
    host, WidgetKit and Watch Smart Stack proof; never add native_moments to it.
    """
    version, build, tree = _watch_promotion(context=context, **admission)
    asset = admission["asset"]
    with _checked_snapshot(private_ipa, asset) as private:
        with _opened_verified_ipa(private) as (app, digest):
            require(digest == asset.sha256 and signed_tree_sha256(app) == tree)
            parent, _ = _read_signed(app, "dev.djconnect.ios")
            families = parent.get("UIDeviceFamily")
            require(parent.get("CFBundleShortVersionString") == version
                    and parent.get("CFBundleVersion") == build and type(families) is list
                    and any(type(family) is int and family == 1 for family in families))
            facts = read_signed_watch_release(
                app, source_sha=context.source_sha, expected_source_sha=admission["source_sha"],
                signed_build=build, distribution="testflight", signed_parent_tree_sha256=tree,
            )
            proof = _native_projection(facts, context=context, asset=asset, build=build, tree=tree)
            require(signed_tree_sha256(app) == tree)
        yield VerifiedWatchPackage(private, QualifiedWatchArtifact(context.source_sha, asset.sha256), proof)

def _require_ordinary_watch_rows(raw, asset, context):
    parsed = json.loads(raw)
    if parsed.get("kind") != "project_push_role_evidence_v1":
        require(parsed.get("kind") == "project_push_redacted_verification_v1")
        return
    rows = [json.loads(row) for row in parsed.get("descriptors", [])]
    matching = [row for row in rows if row.get("profile") == "watch_widget_testflight"
                and row.get("platform") == "watchos" and row.get("roles") == ["watch_smart_stack"]
                and row.get("source_sha") == context.source_sha and row.get("signed_artifact_sha256") == asset.sha256]
    require(len(matching) == 1 and not any(row.get("profile") == "watch_moments_testflight" for row in rows)
            and any(row.get("profile") == "ios_widget_testflight" and row.get("roles") == ["widgetkit"] for row in rows))


def emit_authenticated_testflight_watch(*, private_ipa, context, controller_pin, job, publish_redacted, **admission):
    """Route verified Smart Stack into the existing publisher. Native proof is separate."""
    require(type(controller_pin) is ControllerPin and type(job) is ControllerJobWitness
            and type(context) is ProtectedRunCoordinates and callable(publish_redacted)
            and _run_is(job.run, path=CONTROLLER_PATH, branch=CONTROLLER_BRANCH, event="workflow_dispatch",
                        workflow_blob=controller_pin.controller_workflow_blob)
            and job.run.head_sha == context.workflow_head_sha == controller_pin.controller_revision
            and job.run.run == context.run_id and job.run.attempt == context.run_attempt
            and job.job_id == context.verifier_job_id
            and job.verifier_revision == context.verifier_revision == controller_pin.verifier_revision
            and job.run.status == "in_progress" and job.run.conclusion in (None, "")
            and job.runner == RUNNER and job.job == JOB and job.environment == ENVIRONMENT
            and job.trusted_code_and_sole_uploader_verified is True and job.candidate_source_executed is False
            and type(admission.get("pin")) is WatchPromotionPin
            and admission["pin"].qualification_workflow_blob == controller_pin.qualification_workflow_blob
            and admission["pin"].private_registry_repository_id == controller_pin.existing_private_asset_repository_id)
    def ordinary_only(*, artifact_name, member_name, json_bytes):
        # The generic canonical producer treats Watch as optional. For this
        # dedicated Watch-inclusive path a silent downgrade is not success.
        _require_ordinary_watch_rows(json_bytes, admission["asset"], context)
        return publish_redacted(artifact_name=artifact_name, member_name=member_name, json_bytes=json_bytes)

    with verify_independently_sealed_testflight_watch(private_ipa=private_ipa, context=context, **admission) as checked:
        ordinary = emit_testflight_mobile_reference(
            checked.ipa, context, ordinary_only, qualified_watch_artifact=checked.smart_stack,
        )
        return ordinary, checked.native_moments
