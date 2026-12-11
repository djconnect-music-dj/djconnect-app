import json
from pathlib import Path
import tempfile
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import protected_watch_moment_paired_seal as seal


class WatchResumeTests(unittest.TestCase):
    def fixtures(self, root):
        run = {"id":int(seal.WATCH_RESUME_PARTIAL_RUN),"run_attempt":1,"head_sha":seal.WATCH_RESUME_PARTIAL_SHA,
               "head_branch":"main","status":"completed","conclusion":"failure","event":"workflow_dispatch",
               "path":".github/workflows/apple-40591-private-paired-install.yml","head_repository":{"id":1264041589}}
        grant = {"qualification_seal_sha256":"a"*64}
        claim = {"version":1,"deploy_run_id":seal.WATCH_RESUME_PARTIAL_RUN,"deploy_run_attempt":"1",
                 "seal_sha256":grant["qualification_seal_sha256"]}
        (root/"partial-run.json").write_text(json.dumps(run))
        (root/"install.claim").write_text(json.dumps(claim))
        (root/"install.claim").chmod(0o600)
        return run, claim, grant

    def test_exact_partial_failure_and_original_claim(self):
        with tempfile.TemporaryDirectory() as test:
            root=Path(test)
            _,_,grant=self.fixtures(root)
            seal.validate_watch_resume(root,root,grant)

    def test_refuses_unrelated_or_successful_run(self):
        with tempfile.TemporaryDirectory() as test:
            root=Path(test)
            run,_,grant=self.fixtures(root)
            for change in ({"conclusion":"success"},{"id":7},{"head_sha":"0"*40},{"run_attempt":2}):
                (root/"partial-run.json").write_text(json.dumps(run|change))
                with self.assertRaises((ValueError,RuntimeError)):
                    seal.validate_watch_resume(root,root,grant)

    def test_refuses_missing_or_mismatched_original_claim(self):
        with tempfile.TemporaryDirectory() as test:
            root=Path(test)
            _,claim,grant=self.fixtures(root)
            (root/"install.claim").write_text(json.dumps(claim|{"deploy_run_id":"7"}))
            with self.assertRaises((ValueError,RuntimeError)):
                seal.validate_watch_resume(root,root,grant)
            (root/"install.claim").unlink()
            with self.assertRaises(FileNotFoundError):
                seal.validate_watch_resume(root,root,grant)
