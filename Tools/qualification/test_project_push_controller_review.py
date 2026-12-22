"""Offline controller boundary tests. No operational authority or signing."""
from contextlib import contextmanager
from dataclasses import replace
import hashlib
import json
import os
from io import BytesIO
import plistlib
from zipfile import ZipFile
from pathlib import Path
import tempfile
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import project_push_controller_review as controller
import test_apple_redacted_push_evidence as redacted_fixture
import test_project_macos_release_descriptor as mac_fixture
import project_macos_release_descriptor as mac


class ControllerBoundaryFixtures(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.input = self.root / "unsigned.zip"
        self.native_unsigned = b"private synthetic executable bytes, never export"
        digest = self.package_zip()
        self.pin = controller.ControllerPin("a"*40, "d"*40, "c"*40, "e"*40, "f"*40, 88)
        ci = controller.HostedRunWitness(controller.REPOSITORY_ID, controller.CI_PATH, "b"*40, "e"*40,
                                        "main", "push", "13", "1", "completed", "success")
        packaging = controller.HostedRunWitness(controller.REPOSITORY_ID, controller.PACKAGE_PATH, "b"*40, "f"*40,
                                               "main", "workflow_dispatch", "15", "1", "completed", "success")
        protected_run = controller.HostedRunWitness(controller.REPOSITORY_ID, controller.CONTROLLER_PATH, "a"*40, "d"*40,
                                                   controller.CONTROLLER_BRANCH, "workflow_dispatch", "11", "2",
                                                   "in_progress", "")
        self.job = controller.ControllerJobWitness(protected_run, controller.RUNNER, controller.JOB, "83",
                                                   controller.ENVIRONMENT, "c"*40, True, False)
        self.package = controller.PackageWitness(ci, packaging, "b"*40, "13", "b"*40, "15", "1",
                                                 "ios", "4.1.22", "40590", "dev.djconnect.ios",
                                                  "DJConnect-iOS-iPadOS-4.1.22-40590-unsigned.zip", digest,
                                                 hashlib.sha256(self.native_unsigned).hexdigest(),
                                                 88, "73", True, digest, True)
        self.bridge = redacted_fixture.RedactedEvidenceFixture()
        self.bridge.setUp()
        self.addCleanup(self.bridge.doCleanups)
        self.visits = []
        self.signing_lifetime = False

    def package_zip(self, platform="ios", build="40590"):
        root = "DJConnect.app/Contents/" if platform == "macos" else "DJConnect.app/"
        bundle = "dev.djconnect.mac" if platform == "macos" else "dev.djconnect.ios"
        content = BytesIO()
        with ZipFile(content, "w") as archive:
            archive.writestr(root+"Info.plist", plistlib.dumps({
                "CFBundleIdentifier":bundle, "CFBundleShortVersionString":"4.1.22",
                "CFBundleVersion":build, "CFBundleExecutable":"DJConnect",
            }))
            archive.writestr(root+("MacOS/" if platform == "macos" else "")+"DJConnect", self.native_unsigned)
        self.package_bytes = content.getvalue()
        self.input.write_bytes(self.package_bytes)
        self.input.chmod(0o600)
        return hashlib.sha256(self.package_bytes).hexdigest()

    @contextmanager
    def fixture_signer(self, *, opened_package, package):
        self.assertFalse(opened_package.writable())
        self.assertEqual(os.fstat(opened_package.fileno()).st_nlink, 0)
        self.assertEqual(opened_package.read(), self.package_bytes)
        self.visits.append("synthetic sign")
        self.signing_lifetime = True
        try:
            yield self.bridge.app
        finally:
            self.signing_lifetime = False

    def uploader(self, **kwargs):
        self.assertTrue(self.signing_lifetime)
        self.assertNotIn(self.package_bytes, kwargs["json_bytes"])
        self.assertNotIn(self.native_unsigned, kwargs["json_bytes"])
        self.assertNotIn(str(self.input).encode(), kwargs["json_bytes"])
        self.assertNotIn(self.bridge.native_bytes, kwargs["json_bytes"])
        return self.bridge.publish(**kwargs)

    def perform(self, **kw):
        args = dict(pin=self.pin, job=self.job, package=self.package, private_unsigned_path=self.input,
                    signing_adapter=self.fixture_signer, publish_redacted=self.uploader, now_ms=1000, expires_at_ms=9000)
        return controller.run_internal_controller_reference(**(args | kw))

    def test_mobile_emits_only_redacted_while_same_job_owns_final_bytes(self):
        with self.bridge.verify_synthetic_signature():
            self.assertEqual(self.perform(), ("91", "92"))
        self.assertFalse(self.signing_lifetime)
        rows = [json.loads(d) for d in json.loads(self.bridge.calls[0][2])["descriptors"]]
        self.assertEqual({row["source_sha"] for row in rows}, {self.package.source_sha})
        self.assertEqual({row["build"] for row in rows}, {self.package.build})
        self.assertEqual(self.visits, ["synthetic sign"])

    def test_mac_uses_qualified_existing_unsigned_data_only_path(self):
        fixture = mac_fixture.MacReleaseDescriptorFixtures()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        app, info, grants, profile, leaf, _ = fixture.inputs()
        self.bridge.app = app
        digest = self.package_zip(platform="macos")
        mac_package = replace(self.package, platform="macos", bundle_id="dev.djconnect.mac",
                              asset_name="DJConnect-macOS-4.1.22-40590-unsigned.zip",
                              package_sha256=digest, registry_asset_sha256=digest)
        with patch.object(mac, "_read_mac_role", return_value=(info, grants, profile, leaf, "")):
            self.assertEqual(self.perform(package=mac_package), ("91", "92"))
        rows = [json.loads(d) for d in json.loads(self.bridge.calls[0][2])["descriptors"]]
        self.assertEqual([row["profile"] for row in rows], ["macos_internal"])

    def test_untrusted_or_changed_controller_and_source_code_execution_close_before_signing(self):
        for changed in (
            replace(self.job, candidate_source_executed=True),
            replace(self.job, trusted_code_and_sole_uploader_verified=False),
            replace(self.job, verifier_revision="9"*40),
            replace(self.job, run=replace(self.job.run, event="pull_request")),
            replace(self.job, run=replace(self.job.run, head_sha="b"*40)),
            replace(self.job, run=replace(self.job.run, workflow_blob="b"*40)),
        ):
            with self.subTest(changed=changed), self.assertRaises(controller.ControllerUnavailable):
                self.perform(job=changed)
        self.assertEqual(self.visits, [])
        self.assertEqual(self.bridge.calls, [])

    def test_unapproved_or_misbound_artifact_build_and_platform_fail_closed(self):
        for changed in (
            replace(self.package, independent_package_origin_verified=False),
            replace(self.package, registry_is_private=False),
            replace(self.package, registry_asset_sha256="0"*64),
            replace(self.package, platform="testflight"),
            replace(self.package, packaging_run_attempt="2"),
            replace(self.package, unsigned_executable_sha256="0"*64),
            replace(self.package, qualification_run=replace(self.package.qualification_run, head_sha="9"*40)),
            replace(self.package, packaging_run=replace(self.package.packaging_run, workflow_blob="9"*40)),
        ):
            with self.subTest(changed=changed), self.assertRaises(controller.ControllerUnavailable):
                self.perform(package=changed)
        self.assertEqual(self.visits, [])
        self.assertEqual(self.bridge.calls, [])

    def test_package_mutation_before_or_during_sign_never_emits(self):
        self.input.write_bytes(b"tampered before signer")
        with self.assertRaises(controller.ControllerUnavailable):
            self.perform()
        self.assertEqual(self.visits, [])
        self.input.write_bytes(self.package_bytes)

        @contextmanager
        def mutate(**inputs):
            with self.fixture_signer(**inputs) as signed:
                self.input.write_bytes(b"changed after original data had been read")
                yield signed
        with self.assertRaises(controller.ControllerUnavailable):
            self.perform(signing_adapter=mutate)
        self.assertEqual(self.visits, ["synthetic sign"])
        self.assertEqual(self.bridge.calls, [])

    def test_signed_build_never_replaces_approved_package_build(self):
        digest = self.package_zip(build="40591")
        package = replace(self.package, build="40591", asset_name="DJConnect-iOS-iPadOS-4.1.22-40591-unsigned.zip",
                          package_sha256=digest, registry_asset_sha256=digest)
        with self.bridge.verify_synthetic_signature(), self.assertRaises(controller.ControllerUnavailable):
            self.perform(package=package)
        self.assertEqual(self.visits, ["synthetic sign"])
        self.assertEqual(self.bridge.calls, [])
