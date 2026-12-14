"""Assemble the reviewed release code and independently supplied custody adapter."""

import argparse
import hashlib
import io
from pathlib import Path
import re
import subprocess
from zipfile import ZIP_STORED, ZipFile, ZipInfo

# Fixed module set. Nothing from the candidate application is packaged.
MODULES = (
    "ipad_signed_custody", "project_paired_signing",
    "apple_project_release_controller", "apple_redacted_push_evidence", "macos_development_entitlements",
    "private_apple_artifact", "project_macos_release_descriptor", "project_push_controller_review",
    "project_push_release_descriptor", "project_testflight_release_descriptor", "protected_apple_redacted_handoff",
    "protected_apple_release_adapters", "protected_watch_moment_evidence", "protected_watch_moment_relay",
    "protected_watch_moment_signing_plan", "signed_host_distribution", "signed_iphone_host_receipt",
    "signed_macos_widget_distribution", "signed_watch_release",
)
ENTRY = b"from apple_project_release_controller import main\nmain()\n"


def assemble(revision, custody, expected_sha, *, repo):
    if not re.fullmatch(r"[a-f0-9]{40}", revision) or hashlib.sha256(custody).hexdigest() != expected_sha:
        raise ValueError("Invalid reviewed source or custody digest")
    if not 0 < len(custody) <= 1024 * 1024:
        raise ValueError("Invalid custody module size")
    stream = io.BytesIO()
    with ZipFile(stream, "w", compression=ZIP_STORED) as archive:
        def add(name, content):
            entry = ZipInfo(name, (1980, 1, 1, 0, 0, 0))
            entry.create_system = 3
            entry.external_attr = 0o100444 << 16
            archive.writestr(entry, content)

        add("__main__.py", ENTRY)
        for module in MODULES:
            path = "Tools/release/" + module + ".py"
            content = subprocess.check_output(["git", "show", revision + ":" + path], cwd=repo)
            add(module + ".py", content)
        add("apple_project_controller_custody.py", custody)
    return stream.getvalue()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--controller-revision", required=True)
    parser.add_argument("--custody-module", required=True, type=Path)
    parser.add_argument("--custody-sha256", required=True)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    with args.custody_module.open("rb") as source:
        payload = assemble(args.controller_revision, source.read(1024 * 1024 + 1), args.custody_sha256,
                           repo=Path(__file__).resolve().parents[2])
    with args.output.open("xb") as target:
        target.write(payload)
    print(hashlib.sha256(payload).hexdigest())
