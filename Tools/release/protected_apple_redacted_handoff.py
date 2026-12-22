"""One protected Apple verifier job's bounded, single-use hosted artifact port.

No default uploader, credentials, workflow, executable, shell, or route. Caller
must provide already authenticated exclusive host custody and independently
authenticated upload receipt, artifact metadata, and exact immutable ZIP bytes.
"""
from dataclasses import dataclass
import hashlib
import json

from apple_redacted_push_evidence import (
    DESCRIPTOR_KEYS, DIGEST, MAX_JSON, NUMBER, ProtectedRunCoordinates,
    StoredRedactedArtifact, _check_readback, require,
)
from project_push_release_descriptor import PLAYBACK_FIELD, PRIVATE_PLAYBACK_SCOPE
from signed_iphone_host_receipt import canonical, valid


@dataclass(frozen=True)
class ScopedUploadReceipt:
    artifact_id: str
    run_id: str
    run_attempt: str
    workflow_head_sha: str
    verifier_job_id: str


class ProtectedAppleRedactedHandoff:
    """Bind the existing redacted emitter to an independently scoped writer."""

    def __init__(self, *, coordinates, exclusive_job_is_current, upload_exact_member, read_by_id, require_playback_role=False, require_mobile_widget=False, mobile_platform=None, require_watch_widget=False, require_watch_moments=False, allow_mac_release_expiry=False):
        require(type(coordinates) is ProtectedRunCoordinates)
        require(type(require_playback_role) is bool)
        require(type(require_mobile_widget) is bool)
        require(mobile_platform in (None, "ios", "ipados"))
        require(type(require_watch_widget) is bool and (not require_watch_widget
                or require_mobile_widget and require_playback_role and mobile_platform == "ios"))
        require(type(require_watch_moments) is bool and (not require_watch_moments or require_watch_widget))
        require(type(allow_mac_release_expiry) is bool and (not allow_mac_release_expiry
                or mobile_platform is None and not require_mobile_widget and not require_playback_role))
        self.allow_mac_release_expiry = allow_mac_release_expiry
        self.require_watch_moments = require_watch_moments
        self.require_watch_widget = require_watch_widget
        self.mobile_platform = mobile_platform
        self.require_mobile_widget = require_mobile_widget
        self.require_playback_role = require_playback_role
        self.coordinates = coordinates
        self.common = coordinates.common()
        self.current = exclusive_job_is_current
        self.upload = upload_exact_member
        self.read_by_id = read_by_id
        self.stage = 0
        self.complete = False
        self.failed = False
        self.evidence = None
        self.descriptor_digests = None

    def __call__(self, *, artifact_name, member_name, json_bytes):
        require(not self.failed and not self.complete)
        stage = self.stage
        # Quarantine any malformed data, uncertain remote result, re-entry,
        # changed job custody, or readback mismatch. Never retry by artifact name.
        self.failed = True
        c = self.coordinates
        require(self.current(c) is True and type(json_bytes) is bytes and 0 < len(json_bytes) <= MAX_JSON)
        prefix = ("project-push-role-evidence-", "project-push-verification-")[stage]
        expected = prefix + c.run_id + "-" + c.run_attempt
        require(artifact_name == expected and member_name == expected + ".json")
        payload = json.loads(json_bytes)
        require(type(payload) is dict and canonical(payload) == json_bytes)
        if stage == 0:
            require(set(payload) == set(self.common) | {"kind", "descriptors"}
                    and payload["kind"] == "project_push_role_evidence_v1"
                    and all(payload[k] == v for k, v in self.common.items()))
            items = payload["descriptors"]
            require(type(items) is list and 1 <= len(items) <= 8)
            digests = []
            pairs = {}
            mac_rows = {}
            watch_widget = None
            watch_moments = None
            for item in items:
                require(type(item) is str)
                descriptor = json.loads(item)
                require(type(descriptor) is dict and canonical(descriptor).decode("ascii") == item)
                profile = descriptor.get("profile")
                platform = descriptor.get("platform")
                mobile_widget = self.require_mobile_widget and profile == "ios_widget_internal"
                watch = self.require_watch_widget and profile == "watch_widget_internal" and platform == "watchos"
                moments = self.require_watch_moments and profile == "watch_moments_internal" and platform == "watchos"
                require(watch or moments or ((profile == "ios_internal" or mobile_widget) and platform in ("ios", "ipados")) or
                        (profile in ("macos_internal", "macos_widget_internal") and platform == "macos"))
                require(watch or moments or self.mobile_platform is None or platform == self.mobile_platform)
                widget = profile == "macos_widget_internal" or mobile_widget or watch
                mobile = profile == "ios_internal" or mobile_widget or watch or moments
                activity = mobile and not (widget or moments) and self.require_playback_role
                expected = DESCRIPTOR_KEYS | ({"extension_bundle_id", "extension_executable_sha256"} if widget else set())
                if profile == "macos_widget_internal":
                    expected |= {"mac_cdhash_sha256"}
                    require(valid(DIGEST, descriptor.get("mac_cdhash_sha256")))
                if activity:
                    expected |= {PLAYBACK_FIELD}
                if moments:
                    expected |= {"signed_capability", "signed_app_attest_environment_marker"}
                require(set(descriptor) == expected
                        and (not activity or descriptor[PLAYBACK_FIELD] == PRIVATE_PLAYBACK_SCOPE)
                        and (not moments or (
                            descriptor["signed_capability"] == "watch_moment_app_attest_v1"
                            and descriptor["signed_app_attest_environment_marker"] == "development"))
                        and descriptor["source_sha"] == c.source_sha
                        and type(descriptor["schema_version"]) is int and descriptor["schema_version"] == 1
                        and descriptor["kind"] == "apple_project_push_release_v1"
                        and descriptor["team_id"] == "ZEML4LPXH4"
                        and descriptor["bundle_id"] == ("dev.djconnect.ios.watch" if (watch or moments) else "dev.djconnect.ios" if mobile else "dev.djconnect.mac")
                        and descriptor["distribution"] == "development"
                        and descriptor["artifact_format"] == "djconnect-signed-app-tree-v1"
                        and descriptor["apns_environment"] == "sandbox"
                        and descriptor["app_attest_environment"] == ("development" if mobile else "production")
                        and descriptor["app_attest_signing_shape"] == ("development" if mobile else "mac_cdhash_no_environment")
                        and descriptor["roles"] == (["watch_moments"] if moments else ["watch_smart_stack"] if watch else ["widgetkit"] if widget else
                                                    ["ask_dj", "live_activity", "moments"] if activity else ["ask_dj", "moments"])
                        and valid(NUMBER, descriptor["build"])
                        and valid(DIGEST, descriptor["signed_artifact_sha256"])
                        and valid(DIGEST, descriptor["signed_executable_sha256"])
                        and type(descriptor["expires_at_ms"]) is int
                        and (c.now_ms < descriptor["expires_at_ms"] <= 2**53 - 1
                             if self.mobile_platform is not None or self.allow_mac_release_expiry
                             else descriptor["expires_at_ms"] == c.expires_at_ms))
                if widget:
                    require(descriptor["extension_bundle_id"] == descriptor["bundle_id"] + (".complications" if watch else ".track-insight-widget")
                            and valid(DIGEST, descriptor["extension_executable_sha256"])
                            and descriptor["extension_executable_sha256"] != descriptor["signed_executable_sha256"])
                if watch:
                    require(watch_widget is None)
                    watch_widget = descriptor
                elif moments:
                    require(watch_moments is None)
                    watch_moments = descriptor
                elif self.require_mobile_widget:
                    require(mobile and (platform, widget) not in pairs)
                    pairs[platform, widget] = descriptor
                if self.allow_mac_release_expiry:
                    require(platform == "macos" and profile not in mac_rows)
                    mac_rows[profile] = descriptor
                digests.append(hashlib.sha256(item.encode("ascii")).hexdigest())
            if self.require_mobile_widget:
                families = {platform for platform, _ in pairs}
                require((self.mobile_platform or "ipados") in families and len(pairs) == 2 * len(families)
                        and len({d["extension_executable_sha256"] for (_, w), d in pairs.items() if w}) == 1
                        and len({(d["signed_artifact_sha256"], d["signed_executable_sha256"], d["build"], d["expires_at_ms"])
                                 for d in pairs.values()}) == 1)
            if self.allow_mac_release_expiry:
                require(set(mac_rows) == {"macos_internal", "macos_widget_internal"})
                host = mac_rows["macos_internal"]
                widget = mac_rows["macos_widget_internal"]
                require(all(host[k] == widget[k] for k in ("build", "signed_artifact_sha256", "signed_executable_sha256", "expires_at_ms")))
            require((watch_widget is not None) is self.require_watch_widget)
            if watch_widget is not None:
                phone, widget = pairs["ios", False], pairs["ios", True]
                require(all(watch_widget[k] == phone[k] for k in ("build", "signed_artifact_sha256", "expires_at_ms"))
                        and len({watch_widget["signed_executable_sha256"], watch_widget["extension_executable_sha256"],
                                 phone["signed_executable_sha256"], widget["extension_executable_sha256"]}) == 4)
            require((watch_moments is not None) is self.require_watch_moments)
            if watch_moments is not None:
                require(all(watch_moments[k] == watch_widget[k]
                            for k in ("build", "signed_executable_sha256", "expires_at_ms"))
                        and watch_moments["signed_artifact_sha256"] != watch_widget["signed_artifact_sha256"])
            require(len(set(digests)) == len(digests))
            self.descriptor_digests = sorted(digests)
        else:
            require(self.evidence is not None and payload == self.common | {
                "kind": "project_push_redacted_verification_v1", "verifier_job_id": c.verifier_job_id,
                "role_evidence_artifact_id": self.evidence.artifact_id,
                "role_evidence_artifact_digest": self.evidence.actions_digest,
                "descriptor_digests": self.descriptor_digests,
            })
        require(self.current(c) is True)
        receipt = self.upload(artifact_name=artifact_name, member_name=member_name, json_bytes=json_bytes)
        require(type(receipt) is ScopedUploadReceipt and valid(NUMBER, receipt.artifact_id)
                and receipt.run_id == c.run_id and receipt.run_attempt == c.run_attempt
                and receipt.workflow_head_sha == c.workflow_head_sha
                and receipt.verifier_job_id == c.verifier_job_id and self.current(c) is True)
        if stage:
            require(receipt.artifact_id != self.evidence.artifact_id)
        stored = self.read_by_id(receipt.artifact_id)
        _check_readback(stored, c, artifact_name, json_bytes)
        require(type(stored) is StoredRedactedArtifact and stored.artifact_id == receipt.artifact_id
                and self.current(c) is True)
        if stage == 0:
            self.evidence = stored
        else:
            self.complete = True
        self.stage += 1
        self.failed = False
        return stored
