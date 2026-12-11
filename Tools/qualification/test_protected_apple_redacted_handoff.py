"""Authenticated ports are synthetic; no host, signatures or uploads happen."""
from dataclasses import replace
import unittest

import test_apple_redacted_push_evidence as fixtures
from apple_redacted_push_evidence import EvidenceUnavailable
from protected_apple_redacted_handoff import ProtectedAppleRedactedHandoff, ScopedUploadReceipt


class ProtectedAppleRedactedHandoffFixture(unittest.TestCase):
    def setUp(self):
        self.fixture = fixtures.RedactedEvidenceFixture()
        self.fixture.setUp()
        self.addCleanup(self.fixture.doCleanups)
        self.current = True
        self.records = {}
        self.reads = []

    def upload(self, **payload):
        stored = self.fixture.publish(**payload)
        self.records[stored.artifact_id] = stored
        return ScopedUploadReceipt(stored.artifact_id, stored.run_id, stored.run_attempt,
                                   stored.workflow_head_sha, "83")

    def read(self, identifier):
        self.reads.append(identifier)
        return self.records[identifier]

    def port(self, upload=None, read=None):
        return ProtectedAppleRedactedHandoff(coordinates=self.fixture.context,
            exclusive_job_is_current=lambda c: self.current and c == self.fixture.context,
            upload_exact_member=upload or self.upload, read_by_id=read or self.read)

    def test_existing_emitter_uses_exact_ids_redacted_only(self):
        publisher = self.port()
        self.assertEqual(self.fixture.emit(publisher), ("91", "92"))
        self.assertEqual(self.reads, ["91", "92"])
        self.assertTrue(publisher.complete)
        self.assertTrue(all(self.fixture.native_bytes not in args[2] for args in self.fixture.calls))
        with self.assertRaises(EvidenceUnavailable):
            self.fixture.emit(publisher)

    def test_wrong_attempt_job_or_readback_id_never_emits_verification(self):
        for part in ("attempt", "job", "id"):
            with self.subTest(part=part):
                self.fixture.calls.clear()
                def upload(**payload):
                    receipt = self.upload(**payload)
                    if part == "attempt":
                        return replace(receipt, run_attempt="1")
                    if part == "job":
                        return replace(receipt, verifier_job_id="84")
                    return receipt

                def read(identifier):
                    stored = self.read(identifier)
                    return replace(stored, artifact_id="99") if part == "id" else stored

                publisher = self.port(upload, read)
                with self.assertRaises(EvidenceUnavailable):
                    self.fixture.emit(publisher)
                self.assertEqual(len(self.fixture.calls), 1)
                with self.assertRaises(EvidenceUnavailable):
                    self.fixture.emit(publisher)
                self.assertEqual(len(self.fixture.calls), 1)

    def test_role_revocation_during_upload_blocks_readback_and_verification(self):
        def upload(**payload):
            stored = self.upload(**payload)
            self.current = False
            return stored
        with self.assertRaises(EvidenceUnavailable):
            self.fixture.emit(self.port(upload=upload))
        self.assertEqual(len(self.fixture.calls), 1)
        self.assertEqual(self.reads, [])

    def test_report_first_or_native_bytes_never_reach_writer(self):
        with self.assertRaises(EvidenceUnavailable):
            self.port()(artifact_name="project-push-verification-11-2",
                        member_name="project-push-verification-11-2.json", json_bytes=b"{}")
        self.assertEqual(self.fixture.calls, [])

    def test_closed_job_stops_before_package_or_signing_custody(self):
        from pathlib import Path
        from types import SimpleNamespace
        from unittest.mock import patch
        import protected_apple_release_adapters as adapter
        self.current = False
        c = self.fixture.context
        job = SimpleNamespace(run=SimpleNamespace(run=c.run_id, attempt=c.run_attempt,
                                                   head_sha=c.workflow_head_sha), job_id=c.verifier_job_id)
        pin = SimpleNamespace(verifier_revision=c.verifier_revision, mobile_playback_activity_role=False)
        with patch.object(adapter, "verify_promoted_package", side_effect=AssertionError("not reached")):
            with self.assertRaises(adapter.ControllerUnavailable):
                adapter.run_authenticated_development_handoff(pin=pin, job=job, source=c.source_sha,
                    now_ms=c.now_ms, expires_at_ms=c.expires_at_ms, exclusive_job_is_current=lambda _: self.current,
                    upload_exact_member=self.upload, read_by_id=self.read, collector_policy=None, signer_policy=None,
                    seal=b"", signature=b"", qualification=None, packaging=None, asset=None,
                    private_unsigned_path=Path("/not-used"))
        self.assertEqual(self.fixture.calls, [])

    def test_mobile_playback_emits_only_exact_current_signed_scope_when_pinned(self):
        from unittest.mock import patch
        import json
        import apple_redacted_push_evidence as producer
        import project_push_release_descriptor as projection
        from signed_host_distribution import BUNDLE_ID, TEAM_ID, APP_ATTEST

        info = {"CFBundleIdentifier": BUNDLE_ID, "CFBundleExecutable": "DJConnect",
                "CFBundleVersion": "40591", "NSSupportsLiveActivities": True, "UIDeviceFamily": [1, 2],
                "DJConnectInternalAPNSEnvironment": "development",
                "DJConnectOrdinaryActivityPlaybackUpdateScope": "private_existing_activity_playback_v1"}
        grants = {"com.apple.developer.team-identifier": TEAM_ID, "application-identifier": TEAM_ID + "." + BUNDLE_ID,
                  "aps-environment": "development", APP_ATTEST: "development", "get-task-allow": True}
        def publisher():
            return ProtectedAppleRedactedHandoff(coordinates=self.fixture.context, exclusive_job_is_current=lambda _: True,
                upload_exact_member=self.upload, read_by_id=self.read, require_playback_role=True)
        for changed in (
            {k:v for k,v in info.items() if not k.endswith("PlaybackUpdateScope")},
            info | {"DJConnectOrdinaryActivityPlaybackUpdateScope": "remote_start_v1"},
            info | {"NSSupportsLiveActivities": False},
        ):
            with self.subTest(changed=changed), patch.object(projection, "read_signed_host", return_value=(changed, grants)):
                with self.assertRaises(EvidenceUnavailable):
                    producer.emit_development_mobile_reference(self.fixture.app, self.fixture.context, publisher(), require_playback_role=True)
            self.assertEqual(self.fixture.calls, [])
        protected = publisher()
        with patch.object(projection, "read_signed_host", return_value=(info, grants)):
            self.assertEqual(producer.emit_development_mobile_reference(self.fixture.app, self.fixture.context,
                protected, require_playback_role=True), ("91", "92"))
        rows = [json.loads(row) for row in json.loads(self.fixture.calls[0][2])["descriptors"]]
        self.assertEqual([row["platform"] for row in rows], ["ios", "ipados"])
        for row in rows:
            self.assertEqual(row["roles"], ["ask_dj", "live_activity", "moments"])
            self.assertEqual(row["activitykit_playback_update_scope"], "private_existing_activity_playback_v1")
            self.assertNotIn("activitykit_update_scope", row)
            self.assertNotIn("extension_bundle_id", row)
