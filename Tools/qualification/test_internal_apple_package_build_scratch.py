import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import run_internal_apple_package_build as package


class ApplePackageScratchTests(unittest.TestCase):
    def setUp(self):
        self.temps = tempfile.TemporaryDirectory()
        self.addCleanup(self.temps.cleanup)
        self.temp = Path(self.temps.name).resolve()
        self.runner_temporary = self.temp / "internal"
        self.runner_temporary.mkdir()
        self.shared = self.temp / "Shared Data"
        self.shared_root = self.shared / "tmp" / package.owner_directory_name()

    def test_mini_never_falls_back_when_shared_is_missing_or_not_mounted(self):
        with self.assertRaisesRegex(ValueError, "required on the Mac mini"):
            package.choose_root(package.MINI, self.runner_temporary, self.shared)
        self.shared_root.mkdir(parents=True)
        with self.assertRaisesRegex(ValueError, "separate mounted volume"):
            package.choose_root(package.MINI, self.runner_temporary, self.shared)
        with patch.object(Path, "is_mount", return_value=True):
            with self.assertRaisesRegex(ValueError, "separate mounted volume"):
                package.choose_root(package.MINI, self.runner_temporary, self.shared)

    def test_macbook_uses_its_own_real_scratch_only_if_shared_absent(self):
        with patch.object(package, "MINIMUM_FREE_BYTES", 0):
            self.assertEqual(package.choose_root(package.MACBOOK, self.runner_temporary, self.shared),
                             self.runner_temporary)
            self.shared.mkdir()
            with self.assertRaisesRegex(ValueError, "separate mounted volume"):
                package.choose_root(package.MACBOOK, self.runner_temporary, self.shared)
        with self.assertRaisesRegex(ValueError, "not approved"):
            package.choose_root("unknown", self.runner_temporary, self.shared)

    def test_shared_preferred_on_both_hosts_and_scratch_stays_on_its_volume(self):
        self.shared_root.mkdir(parents=True)
        for runner in (package.MINI, package.MACBOOK):
            with patch.object(package, "MINIMUM_FREE_BYTES", 0), patch.object(Path, "is_mount", return_value=True):
                with patch.object(package, "directory", side_effect=[SimpleNamespace(st_dev=v) for v in (1, 2, 2)]):
                    self.assertEqual(package.choose_root(runner, self.runner_temporary, self.shared), self.shared_root)
                with patch.object(package, "directory", side_effect=[SimpleNamespace(st_dev=v) for v in (1, 2, 3)]):
                    with self.assertRaisesRegex(ValueError, "on the verified Shared Data"):
                        package.choose_root(runner, self.runner_temporary, self.shared)

    def test_local_account_is_not_taken_from_user_or_home_or_allowed_to_escape(self):
        with patch.dict(os.environ, {"HOME": "/tmp/fakehome", "USER": "../escape"}):
            self.assertEqual(self.shared_root.name, package.owner_directory_name())
        with patch.object(package.pwd, "getpwuid", return_value=SimpleNamespace(pw_name="../escape")):
            with self.assertRaisesRegex(ValueError, "Invalid local runner account"):
                package.owner_directory_name()

    def test_macmini_accepts_only_bootstrapped_work_alias(self):
        mini_runner = self.temp / "actions-runners" / package.MINI
        mini_runner.mkdir(parents=True)
        managed = self.temp / ".djconnect-runner-workspaces" / package.MINI / "_work"
        (managed / "_temp").mkdir(parents=True)
        alias = mini_runner / "_work"
        alias.symlink_to(managed)
        with patch.object(package.pwd, "getpwuid", return_value=SimpleNamespace(pw_dir=str(self.temp))):
            self.assertEqual(package.resolve_runner_temp(package.MINI, alias / "_temp"), managed / "_temp")
            with self.assertRaisesRegex(ValueError, "not a real absolute directory"):
                package.resolve_runner_temp(package.MACBOOK, alias / "_temp")
            other_alias = mini_runner / "other"
            other_alias.symlink_to(managed)
            with self.assertRaisesRegex(ValueError, "not a real absolute directory"):
                package.resolve_runner_temp(package.MINI, other_alias / "_temp")
            alias.unlink()
            unwanted = self.temp / "foreign-work"
            (unwanted / "_temp").mkdir(parents=True)
            alias.symlink_to(unwanted)
            with self.assertRaisesRegex(ValueError, "not a real absolute directory"):
                package.resolve_runner_temp(package.MINI, alias / "_temp")


    def test_no_build_on_symlink_or_group_writable_root_or_low_disk(self):
        self.shared.symlink_to(self.runner_temporary)
        with self.assertRaisesRegex(ValueError, "not a real absolute directory"):
            package.choose_root(package.MINI, self.runner_temporary, self.shared)
        self.shared.unlink()
        self.runner_temporary.chmod(0o775)
        with self.assertRaisesRegex(ValueError, "not controlled"):
            package.choose_root(package.MACBOOK, self.runner_temporary, self.shared)
        self.runner_temporary.chmod(0o700)
        with patch.object(package, "MINIMUM_FREE_BYTES", 10**30):
            with self.assertRaisesRegex(ValueError, "free space"):
                package.choose_root(package.MACBOOK, self.runner_temporary, self.shared)

    def test_failure_removes_only_the_private_directory_and_never_follows_symlinks(self):
        sentinel = self.temp / "keep"
        sentinel.write_text("unchanged")
        previous_run = self.runner_temporary / "apple-package-81-1-previous"
        previous_run.mkdir()

        def run(command, *, env):
            scratch = Path(env["DJCONNECT_PACKAGE_SCRATCH"])
            tmp = Path(env["TMPDIR"])
            self.assertEqual(command, ["mock-xcode"])
            self.assertEqual(scratch.parent, self.runner_temporary)
            self.assertTrue(scratch.name.startswith("apple-package-81-2-"))
            self.assertEqual(tmp, scratch / "tmp")
            self.assertEqual(stat.S_IMODE(scratch.stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE(tmp.stat().st_mode), 0o700)
            (tmp / "foreign").symlink_to(sentinel)
            (tmp / "partial-build.o").write_bytes(b"partial")
            return subprocess.CompletedProcess(command, 73)

        with patch.object(package.subprocess, "run", side_effect=run):
            self.assertEqual(package.run_build(["mock-xcode"], self.runner_temporary, "81", "2", {}), 73)
        self.assertEqual(list(self.runner_temporary.iterdir()), [previous_run])
        self.assertEqual(sentinel.read_text(), "unchanged")

    def test_cleanup_refuses_replaced_directory_and_bad_run_coordinate(self):
        with patch.object(package.subprocess, "run") as child:
            with self.assertRaisesRegex(ValueError, "run coordinate"):
                package.run_build(["mock-xcode"], self.runner_temporary, "../escape", "1", {})
            child.assert_not_called()
        target = self.temp / "leave"
        target.mkdir()
        scratch = self.runner_temporary / "our-run"
        scratch.mkdir()
        former_metadata = scratch.stat()
        scratch.rename(self.runner_temporary / "preserve-original")
        scratch.symlink_to(target)
        fd = os.open(self.runner_temporary, os.O_DIRECTORY)
        try:
            with self.assertRaisesRegex(ValueError, "Refusing to remove"):
                package.remove_created_directory(fd, scratch.name, former_metadata)
        finally:
            os.close(fd)
        self.assertTrue(target.is_dir())
        self.assertTrue(scratch.is_symlink())

    def test_success_and_raised_interruption_also_clean(self):
        self.assertEqual(package.run_build(["/usr/bin/true"], self.runner_temporary, "95", "1", os.environ), 0)
        self.assertEqual(list(self.runner_temporary.iterdir()), [])
        with patch.object(package.subprocess, "run", side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                package.run_build(["mock-xcode"], self.runner_temporary, "95", "2", {})
        self.assertEqual(list(self.runner_temporary.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
