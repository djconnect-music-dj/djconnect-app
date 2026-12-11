"""Draft: verify previously signed package and reserve a one-use install claim."""
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import zipfile

from private_apple_40591_custody import STORE, SOURCE, TARGETS, verify_extracted
from protected_watch_moment_paired_seal import MAX_ARCHIVE, private, put, sync_directory
from signed_iphone_host_receipt import bounded_file_sha256, canonical

SIGNING_SHA = "37b7b20b7beaa04544dad9195bf16d46a8e56188"
REPO = "djconnect-music-dj/djconnect-app"
ALLOWED = frozenset({"ipad-mini", "macmini"})
RECEIPT_NAMES = {
    "ipad-mini": {"host": "apple-ipad-signed-host-receipt", "widget": "native-widget-signed-distribution"},
    "macmini": {"host": "ordinary-mac-alert-signed-distribution", "widget": "native-widget-signed-distribution"},
}


def require(predicate):
    if not predicate:
        raise ValueError("Protected 40591 custody or evidence mismatch")


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


def gh(path, raw=False):
    args = ["gh", "api", "--hostname", "github.com", f"repos/{REPO}/{path}"]
    out = subprocess.check_output(args, timeout=30, stderr=subprocess.DEVNULL)
    return out if raw else json.loads(out)


def verified_hosted_receipts(target, run, attempt, pinned):
    run_info = gh(f"actions/runs/{run}")
    require(run_info["head_sha"] == SIGNING_SHA and run_info["head_branch"] == "main"
            and run_info["conclusion"] == "success" and run_info["event"] == "workflow_dispatch"
            and run_info["path"] == f".github/workflows/{TARGETS[target][1]}"
            and str(run_info["run_attempt"]) == attempt)
    jobs = gh(f"actions/runs/{run}/attempts/{attempt}/jobs")["jobs"]
    require(sum(job["conclusion"] == "success" and job["runner_name"] == "djconnect-apple-macos-macmini"
                for job in jobs) == 1)
    docs = {}
    for role, name in RECEIPT_NAMES[target].items():
        proof = pinned[role]
        asset_id = proof["id"]
        require(asset_id.isdecimal())
        meta = gh(f"actions/artifacts/{asset_id}")
        require(meta["name"] == name and not meta["expired"] and str(meta["workflow_run"]["id"]) == run
                and meta["workflow_run"]["head_sha"] == SIGNING_SHA and meta["digest"] == proof["zip_digest"]
                and 0 < meta["size_in_bytes"] < 16384)
        raw = gh(f"actions/artifacts/{asset_id}/zip", raw=True)
        require(f"sha256:{sha(raw)}" == meta["digest"])
        with zipfile.ZipFile(io.BytesIO(raw)) as archive:
            member, = archive.infolist()
            require(member.filename.endswith(".json") and "/" not in member.filename and 0 < member.file_size < 16384)
            data = archive.read(member)
        require(sha(data) == proof["receipt_sha256"])
        doc = json.loads(data)
        require(sha(canonical(doc["payload"])) == doc["signed_environment_receipt_sha256"])
        require(doc["payload"]["signed_bundle_build"] == "40591")
        docs[role] = doc["payload"]
    require(docs["host"]["signed_artifact_sha256"] == docs["widget"]["signed_artifact_sha256"])
    return docs["host"]["signed_artifact_sha256"]


def prepare(descriptor, target, out, env, home):
    require(target in ALLOWED and env["GITHUB_REPOSITORY"] == REPO
            and env["GITHUB_REPOSITORY_ID"] == "1264041589" and env["GITHUB_REF"] == "refs/heads/main"
            and env["GITHUB_EVENT_NAME"] == "workflow_dispatch"
            and env["RUNNER_NAME"] == "djconnect-apple-macos-macmini"
            and env["GITHUB_WORKFLOW_REF"] == f"{REPO}/.github/workflows/apple-40591-private-sealed-install.yml@refs/heads/main")
    require(descriptor["operation"] == "install_exact_existing_signed_package_only"
            and descriptor["version"] == "4.1.23" and descriptor["build"] == "40591"
            and descriptor["product_sha"] == SOURCE and descriptor["signing_workflow_sha"] == SIGNING_SHA
            and set(descriptor["targets"]) == ALLOWED)
    selected = descriptor["targets"][target]
    run, attempt = selected["signing_run"], selected["attempt"]
    require(run.isdecimal() and attempt == "1")
    store = home / STORE
    slot = store / f"{run}-{attempt}-{target}"
    private(store, 0o700, True)
    private(slot, 0o700, True)
    archive, record, claim = (slot / n for n in ("signed-package.zip", "custody.json", "install.claim"))
    private(archive, 0o600)
    private(record, 0o600)
    require(not claim.exists() and not claim.is_symlink())
    prior = json.loads(record.read_bytes())
    for key, v in {"target":target, "version":"4.1.23", "build":"40591", "run_id":run, "run_attempt":attempt,
                   "relay_source_sha":SIGNING_SHA, "candidate_sha":SOURCE, "archive_sha256":selected["signed_zip_sha256"],
                   "archive_bytes":selected["signed_zip_bytes"], "host_receipt_sha256":selected["receipts"]["host"]["receipt_sha256"],
                   "widget_receipt_sha256":selected["receipts"]["widget"]["receipt_sha256"]}.items():
        require(prior[key] == v)
    signed_digest = verified_hosted_receipts(target, run, attempt, selected["receipts"])
    require(target == "ipad-mini" or signed_digest == prior["archive_sha256"])
    snapshot = out / "signed-package.zip"
    with os.fdopen(os.open(archive, os.O_RDONLY | os.O_NOFOLLOW), "rb") as source, snapshot.open("xb") as destination:
        require(os.fstat(source.fileno()).st_size == prior["archive_bytes"] <= MAX_ARCHIVE)
        shutil.copyfileobj(source, destination, length=1048576)
    require(snapshot.stat().st_size == prior["archive_bytes"]
            and bounded_file_sha256(snapshot, MAX_ARCHIVE) == prior["archive_sha256"])
    verify_extracted(snapshot, target, signed_digest)
    # Caller must pass independently verified device identity/inventory before
    # invoking this helper. Claim follows all verification and precedes effects.
    put(claim, canonical({"target":target, "signed_archive_sha256":prior["archive_sha256"],
                          "install_run":env["GITHUB_RUN_ID"],"attempt":env["GITHUB_RUN_ATTEMPT"]}) + b"\n")
    sync_directory(slot)


if __name__ == "__main__":
    try:
        prepare(json.loads(Path(sys.argv[1]).read_bytes()), sys.argv[2], Path(sys.argv[3]), os.environ, Path.home())
    except (KeyError, OSError, ValueError, RuntimeError, subprocess.SubprocessError, zipfile.BadZipFile):
        raise SystemExit("Protected 40591 install custody verification failed") from None
