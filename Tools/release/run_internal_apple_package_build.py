"""Run only the canonical unsigned package build in an isolated work directory."""

import os
from pathlib import Path
import pwd
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile

MINI = "djconnect-apple-macos-macmini"
MACBOOK = "djconnect-apple-ci-macbook"
SHARED = Path("/Volumes/Shared Data")
MINIMUM_FREE_BYTES = 10 * 1024**3


def directory(path, *, owner_only=False):
    if not path.is_absolute() or path.resolve(strict=True) != path:
        raise ValueError("Package scratch path is not a real absolute directory")
    metadata = path.lstat()
    if not stat.S_ISDIR(metadata.st_mode):
        raise ValueError("Package scratch path is not a directory")
    if owner_only and (metadata.st_uid != os.getuid() or stat.S_IMODE(metadata.st_mode) & 0o022):
        raise ValueError("Package scratch root is not controlled by the runner")
    return metadata


def owner_directory_name():
    # Use the effective local account record, not an editable HOME/USER variable.
    name = pwd.getpwuid(os.getuid()).pw_name
    if not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,63}", name):
        raise ValueError("Invalid local runner account name")
    return name


def resolve_runner_temp(runner, runner_temp):
    if not runner_temp.is_absolute():
        raise ValueError("Package scratch path is not a real absolute directory")
    physical = runner_temp.resolve(strict=True)
    if physical == runner_temp:
        return physical
    # The Mac mini host bootstrap deliberately relocates the runner's _work
    # directory. Recognize only that exact owner-controlled symlink and target.
    home = Path(pwd.getpwuid(os.getuid()).pw_dir)
    runner_home = home / "actions-runners" / MINI
    workspace = home / ".djconnect-runner-workspaces" / MINI / "_work"
    link = runner_home / "_work"
    if (runner != MINI or runner_temp != link / "_temp" or physical != workspace / "_temp"):
        raise ValueError("Package scratch path is not a real absolute directory")
    directory(runner_home, owner_only=True)
    directory(workspace, owner_only=True)
    metadata = link.lstat()
    if not stat.S_ISLNK(metadata.st_mode) or metadata.st_uid != os.getuid() or link.resolve(strict=True) != workspace:
        raise ValueError("Unexpected Mac mini runner workspace relocation")
    return physical


def choose_root(runner, runner_temp, shared=SHARED):
    if runner not in {MINI, MACBOOK}:
        raise ValueError("This runner is not approved for Apple package scratch")
    internal = directory(resolve_runner_temp(runner, runner_temp), owner_only=True)
    if runner == MINI or shared.exists() or shared.is_symlink():
        if not shared.exists() and not shared.is_symlink():
            raise ValueError("Shared Data is required on the Mac mini; refusing internal build fallback")
        volume = directory(shared)
        if not shared.is_mount() or volume.st_dev == internal.st_dev:
            raise ValueError("Shared Data must be a separate mounted volume; refusing internal build fallback")
        root = shared / "tmp" / owner_directory_name()
        if directory(root, owner_only=True).st_dev != volume.st_dev:
            raise ValueError("Shared package scratch must be on the verified Shared Data volume")
    else:
        # The existing MacBook runner has no Shared Data mount. This is not a
        # fallback for a missing or misconfigured volume on the Mac mini.
        root = runner_temp
    if shutil.disk_usage(root).free < MINIMUM_FREE_BYTES:
        raise ValueError("Package build scratch needs at least 10 GiB of free space")
    return root


def remove_created_directory(root_fd, name, created):
    current = os.stat(name, dir_fd=root_fd, follow_symlinks=False)
    if (current.st_dev, current.st_ino, current.st_uid, current.st_mode) != (
        created.st_dev, created.st_ino, created.st_uid, created.st_mode
    ) or not shutil.rmtree.avoids_symlink_attacks:
        raise ValueError("Refusing to remove a changed Apple package scratch directory")
    # Keep cleanup rooted at the already opened directory even if its path has
    # been moved. Python's fd-based rmtree does not follow child symlinks.
    previous = os.open(".", os.O_DIRECTORY)
    try:
        os.fchdir(root_fd)
        shutil.rmtree(name)
    finally:
        os.fchdir(previous)
        os.close(previous)


def run_build(command, root, run_id, attempt, env):
    if any(not re.fullmatch(r"[1-9][0-9]{0,19}", value) for value in (run_id, attempt)):
        raise ValueError("Invalid Apple package workflow run coordinate")
    expected_root = directory(root, owner_only=True)
    root_fd = os.open(root, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        root_metadata = os.fstat(root_fd)
        if not os.path.samestat(expected_root, root_metadata):
            raise ValueError("The chosen Apple package scratch root changed")
        scratch = Path(tempfile.mkdtemp(prefix=f"apple-package-{run_id}-{attempt}-", dir=root))
        created = os.stat(scratch.name, dir_fd=root_fd, follow_symlinks=False)
        try:
            if (not stat.S_ISDIR(created.st_mode) or stat.S_IMODE(created.st_mode) != 0o700
                    or created.st_uid != os.getuid() or created.st_dev != root_metadata.st_dev):
                raise ValueError("Expected private package build scratch on the selected volume")
            build_tmp = scratch / "tmp"
            build_tmp.mkdir(mode=0o700)
            result = subprocess.run(
                command, env=dict(env, DJCONNECT_PACKAGE_SCRATCH=str(scratch), TMPDIR=f"{build_tmp}/")
            )
            return result.returncode if result.returncode >= 0 else 128 - result.returncode
        finally:
            remove_created_directory(root_fd, scratch.name, created)
    finally:
        os.close(root_fd)


def stop(signum, _frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, stop)
    try:
        runner_temp = Path(os.environ["RUNNER_TEMP"])
        root = choose_root(os.environ["RUNNER_NAME"], runner_temp)
        print("Apple package build scratch: " + ("runner volume" if root == runner_temp else "Shared Data"), flush=True)
        sys.exit(run_build(
            sys.argv[1:], root, os.environ["GITHUB_RUN_ID"], os.environ["GITHUB_RUN_ATTEMPT"], os.environ
        ))
    except OSError as error:
        sys.exit(f"Apple package scratch filesystem check: {error.strerror or type(error).__name__}")
    except ValueError as error:
        sys.exit(f"Apple package scratch: {error}")
