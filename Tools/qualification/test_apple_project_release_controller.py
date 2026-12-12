import sys
import unittest
from contextlib import nullcontext
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import apple_project_release_controller as runner
from project_push_controller_review import CONTROLLER_BRANCH, CONTROLLER_PATH, ControllerUnavailable


class AppleProjectControllerTests(unittest.TestCase):
    def setUp(self):
        repo = "djconnect-music-dj/djconnect-app"
        ref = "refs/heads/" + CONTROLLER_BRANCH
        self.env = dict(GITHUB_REPOSITORY=repo, GITHUB_REPOSITORY_ID="1264041589",
                        GITHUB_REF=ref, GITHUB_REF_PROTECTED="true", GITHUB_EVENT_NAME="workflow_dispatch",
                        GITHUB_WORKFLOW_REF=repo + "/" + CONTROLLER_PATH + "@" + ref,
                        GITHUB_SHA="a"*40, GITHUB_WORKFLOW_SHA="a"*40, APPROVED_CONTROLLER_SHA="a"*40,
                        GITHUB_RUN_ID="11", GITHUB_RUN_ATTEMPT="2", PACKAGE_RUN="19",
                        PACKAGE_ATTEMPT="1", CANDIDATE_SHA="b"*40)

    def test_exact_dispatch(self):
        self.assertEqual(runner.dispatch(self.env),
                         runner.Dispatch("a"*40, "11", "2", "b"*40, "19", "1"))

    def test_closed_on_unapproved_dispatch(self):
        for key, value in (("GITHUB_REPOSITORY_ID", "1"), ("GITHUB_REF", "refs/heads/main"),
                           ("GITHUB_REF_PROTECTED", "false"), ("GITHUB_EVENT_NAME", "pull_request"),
                           ("GITHUB_WORKFLOW_REF", CONTROLLER_PATH), ("GITHUB_WORKFLOW_SHA", "e"*40),
                           ("APPROVED_CONTROLLER_SHA", ""), ("CANDIDATE_SHA", "a"*40),
                           ("PACKAGE_RUN", "11"), ("PACKAGE_ATTEMPT", "latest")):
            with self.subTest(key=key), self.assertRaises(ControllerUnavailable):
                runner.dispatch(self.env | {key: value})

    def test_wrong_package_attempt_stops_before_signing_or_upload(self):
        request = runner.dispatch(self.env)
        authority = SimpleNamespace(
            job=SimpleNamespace(run=SimpleNamespace(head_sha=request.controller, run=request.run, attempt=request.attempt)),
            pin=SimpleNamespace(controller_revision=request.controller), qualification=SimpleNamespace(head_sha=request.candidate),
            packaging=SimpleNamespace(run=request.packaging_run, attempt="2"))
        custody = Mock()
        custody.open_exact_attempt.return_value = nullcontext(authority)
        with patch.object(runner, "run_authenticated_development_handoff") as sign:
            with self.assertRaises(ControllerUnavailable):
                runner.execute(request, custody)
            sign.assert_not_called()
        custody.open_exact_attempt.assert_called_once_with(request)

    def test_isolated_archive_executes_entrypoint_and_denies_an_unbound_run(self):
        import hashlib
        import subprocess
        import tempfile
        from build_apple_project_controller import assemble

        repo = Path(__file__).resolve().parents[2]
        revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()
        custody = b"raise RuntimeError('fixture custody must never be reached')\n"
        digest = hashlib.sha256(custody).hexdigest()
        with self.assertRaises(ValueError):
            assemble(revision, custody, "0"*64, repo=repo)
        payload = assemble(revision, custody, digest, repo=repo)
        self.assertEqual(payload, assemble(revision, custody, digest, repo=repo))
        with tempfile.TemporaryDirectory() as directory:
            archive = Path(directory) / "controller.pyz"
            archive.write_bytes(payload)
            proc = subprocess.run([sys.executable, "-I", "-S", "-B", str(archive)], env={},
                                  cwd=directory, text=True, capture_output=True)
            self.assertNotEqual(proc.returncode, 0)
            self.assertEqual(proc.stderr.strip(), "Protected Apple signing controller unavailable")
