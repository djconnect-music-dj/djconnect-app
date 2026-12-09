"""Offline-only same-job harness; genuine local hashing, synthetic signatures."""
from dataclasses import replace
import hashlib
from io import BytesIO
import json
from pathlib import Path
import tempfile
import sys
import unittest
from unittest.mock import patch
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import apple_redacted_push_evidence as producer
import project_push_release_descriptor as projection
import signed_host_distribution as mobile
from signed_iphone_host_receipt import canonical


def archive(member, payload, extra=None):
    data = BytesIO()
    with ZipFile(data, "w") as zipped:
        zipped.writestr(member, payload)
        if extra is not None:
            zipped.writestr("surprise", extra)
    return data.getvalue()


def digest(payload):
    return "sha256:" + hashlib.sha256(payload).hexdigest()


class RedactedEvidenceFixture(unittest.TestCase):
    def setUp(self):
        self.context = producer.ProtectedRunCoordinates("11", "2", "a"*40, "b"*40, "c"*40,
                                                        "83", 3000, 1000)
        self.calls = []
        self.native_bytes = b"NATIVE TEST BYTES - never upload"
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.app = Path(self.temp.name) / "DJConnect.app"
        self.app.mkdir()
        (self.app / "DJConnect").write_bytes(self.native_bytes)

    def verify_synthetic_signature(self):
        info = {"CFBundleIdentifier": mobile.BUNDLE_ID, "CFBundleExecutable": "DJConnect",
                "CFBundleVersion": "40590", "NSSupportsLiveActivities": True,
                "UIDeviceFamily": [1, 2], "DJConnectInternalAPNSEnvironment": "development"}
        entitlements = {"com.apple.developer.team-identifier": mobile.TEAM_ID,
                        "application-identifier": mobile.TEAM_ID + "." + mobile.BUNDLE_ID,
                        "aps-environment": "development", mobile.APP_ATTEST: "development", "get-task-allow": True}
        return patch.object(projection, "read_signed_host", return_value=(info, entitlements))

    def publish(self, *, artifact_name, member_name, json_bytes):
        self.calls.append((artifact_name, member_name, json_bytes))
        content = archive(member_name, json_bytes)
        return producer.StoredRedactedArtifact(str(90+len(self.calls)), artifact_name, digest(content),
                                               "11", "2", "a"*40, content, False)

    def emit(self, publish=None):
        with self.verify_synthetic_signature():
            return producer.emit_development_mobile_reference(self.app, self.context, publish or self.publish)

    def test_exact_run_two_redacted_artifacts_no_package_bytes(self):
        self.assertEqual(self.emit(), ("91", "92"))
        self.assertEqual([x[0] for x in self.calls],
                         ["project-push-role-evidence-11-2", "project-push-verification-11-2"])
        for name, member, payload in self.calls:
            self.assertEqual(member, name + ".json")
            self.assertNotIn(self.native_bytes, payload)
            self.assertNotIn(str(self.app).encode(), payload)
        body, report = (json.loads(x[2]) for x in self.calls)
        self.assertEqual(body["kind"], "project_push_role_evidence_v1")
        self.assertEqual(report["kind"], "project_push_redacted_verification_v1")
        self.assertEqual(body["source_sha"], "b"*40)
        self.assertEqual(report["workflow_head_sha"], "a"*40)
        self.assertEqual(report["verifier_job_id"], "83")
        self.assertEqual(report["role_evidence_artifact_id"], "91")
        self.assertEqual(report["role_evidence_artifact_digest"],
                         digest(archive(self.calls[0][1], self.calls[0][2])))
        self.assertEqual(report["descriptor_digests"],
                         sorted(hashlib.sha256(d.encode()).hexdigest() for d in body["descriptors"]))
        for row in map(json.loads, body["descriptors"]):
            self.assertEqual(row["signed_artifact_sha256"], mobile.signed_tree_sha256(self.app))
            self.assertEqual(row["roles"], ["ask_dj", "moments"])

    def test_wrong_upload_attempt_or_artifact_never_emits_report(self):
        for changed in ({"run_attempt":"1"}, {"run_id":"12"}, {"workflow_head_sha":"9"*40},
                        {"artifact_name":"some-other-name"}, {"expired":True}, {"artifact_id":"09"},
                        {"actions_digest":"sha256:"+"0"*64}):
            self.calls.clear()
            def upload(**kwargs):
                return replace(self.publish(**kwargs), **changed)
            with self.subTest(changed=changed), self.assertRaises(producer.EvidenceUnavailable):
                self.emit(upload)
            self.assertEqual(len(self.calls), 1)

    def test_same_id_with_other_bytes_or_extra_member_never_emits_report(self):
        for altered in ("wrong bytes", "wrong archive member", "extra member", "native archive"):
            self.calls.clear()
            def upload(**kwargs):
                stored = self.publish(**kwargs)
                member, payload = kwargs["member_name"], kwargs["json_bytes"]
                zip_bytes = {
                    "wrong bytes": archive(member, b'{}'),
                    "wrong archive member": archive("misbound.json", payload),
                    "extra member": archive(member, payload, self.native_bytes),
                    "native archive": archive("DJConnect.app", self.native_bytes),
                }[altered]
                return replace(stored, archive_bytes=zip_bytes, actions_digest=digest(zip_bytes))
            with self.subTest(altered=altered), self.assertRaises(producer.EvidenceUnavailable):
                self.emit(upload)
            self.assertEqual(len(self.calls), 1)

    def test_unknown_roles_and_private_extra_fail_before_upload(self):
        with self.verify_synthetic_signature():
            original = producer._descriptors(self.app, self.context)[0]
        for extra in ({"path":str(self.app)}, {"source_sha":"9"*40}, {"roles":["watch_smart_stack"]},
                      {"signed_artifact_sha256":self.native_bytes.decode()}, {"expires_at_ms":1000}):
            with self.subTest(extra=extra), patch.object(producer, "inspect_development_mobile_tree",
                    return_value=(canonical(json.loads(original) | extra),)), self.assertRaises(producer.EvidenceUnavailable):
                self.emit()
            self.assertEqual(self.calls, [])
