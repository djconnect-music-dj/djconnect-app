"""One private performance pair. Never signs, installs, or grants push roles."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import time
from datetime import datetime, timezone
from zipfile import BadZipFile, ZipFile

from private_apple_artifact import verify_archive, verify_binding
from protected_watch_moment_evidence import ATTEST_OPT_IN, ATTEST_REALM, CAPABILITY, TEAM, signing_requirement
from protected_watch_moment_paired_seal import (
    DAY_MS, MAX_ARCHIVE, binding, check_archive_members, private, put, sync_directory,
)
from protected_watch_moment_relay import APS, app_targets, verified_cms
from protected_watch_moment_signing_plan import _read_regular, _unique_pairs
from signed_iphone_host_receipt import (
    APP_ATTEST, REPOSITORY, bounded_file_sha256, canonical, read_signed_host, require, signed_tree_sha256, valid,
)

SOURCE = "cb2073fbc665534323c3835ae778d132acd74adc"
ASSET = 862721958
DIGEST = "94eeef8f319af54941822cb767acdaf3e5aa0d843954b10bc0a0d198babde143"
ARTIFACT_REPO = 1444773078
VERSION, BUILD = "4.1.22", "40590"
SIGN_ID = "release-apple-internal-4.1.22-40590-performance-iphone-watch-seal"
INSTALL_ID = "release-apple-internal-4.1.22-40590-performance-iphone-watch-install"
WORKFLOW = ".github/workflows/apple-performance-40590-paired.yml"
HOSTED_ARTIFACT = "apple-performance-40590-pair-seal"
PHONE, WATCH = "dev.djconnect.ios", "dev.djconnect.ios.watch"
NUMBER, SHASUM = r"[1-9][0-9]{0,15}", r"[0-9a-f]{64}"
QUALIFICATION = {"run_id", "artifact_id", "receipt_sha256", "manifest_sha256"}
EXE = {
    PHONE: "5fe4674c8bd969a5412261dd82c1a66c834b944ad5e7e6cca2ac7878f44f524a",
    WATCH: "82d76fb8d7508d2f04a5427140cb2af633a757be5914e1dac3623b74d8aa479c",
    PHONE+".track-insight-widget": "d7c78bf783ff2b26d883b7328197e035ba3f409a77e7022ad7133d1182d095b4",
    WATCH+".complications": "d9611d3e4b45869946db37e6e3629a625d5db01e325baf93c6f025d0979a61d7",
}


def read_json(raw):
    return json.loads(raw, object_pairs_hook=_unique_pairs)


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


def now_ms():
    return time.time_ns() // 1_000_000


def metadata(env):
    op = env.get("OPERATION")
    mid = {"signed_host_receipt_only": SIGN_ID, "deploy": INSTALL_ID}.get(op)
    wf_sha = env.get("GITHUB_WORKFLOW_SHA")
    require(mid is not None and env.get("MANIFEST_ID") == mid and env.get("GITHUB_ACTIONS") == "true"
            and env.get("GITHUB_EVENT_NAME") == "workflow_dispatch"
            and env.get("GITHUB_REPOSITORY") == REPOSITORY and env.get("GITHUB_REPOSITORY_ID") == "1264041589"
            and env.get("GITHUB_REF") == "refs/heads/main" and env.get("GITHUB_WORKFLOW_REF") == f"{REPOSITORY}/{WORKFLOW}@refs/heads/main"
            and env.get("GITHUB_SHA") == wf_sha and valid(r"[0-9a-f]{40}", wf_sha)
            and env.get("RUNNER_NAME") == "djconnect-apple-macos-macmini" and env.get("GITHUB_RUN_ATTEMPT") == "1"
            and valid(NUMBER, env.get("GITHUB_RUN_ID")) and env.get("CANDIDATE_SHA") == SOURCE
            and env.get("ARTIFACT_ID") == str(ASSET) and env.get("ARTIFACT_SHA256") == DIGEST
            and env.get("ARTIFACT_REPOSITORY_ID") == str(ARTIFACT_REPO))
    return mid, wf_sha, env["GITHUB_RUN_ID"]


def check_manifest(raw, env):
    mid, workflow_sha, run = metadata(env)
    m = read_json(raw)
    verify_binding(m, manifest_id=mid, source_sha=SOURCE, source_repository=REPOSITORY, device="iphone",
                   repository_id=ARTIFACT_REPO, asset_id=ASSET, checksum=DIGEST, operation=env["OPERATION"])
    require(m["repositories"] == [{"repository": REPOSITORY, "source_sha": SOURCE, "version": VERSION,
                                   "build_number": BUILD}]
            and m.get("platform_version") == "4.1" and m.get("release_version") == VERSION
            and m.get("artifact_bindings") == [{"target": "apple_private_device", "target_device": "iphone",
                "signing": "local_developer_provisioning_required", "paired_watch_validation": "required",
                "github_repository_id": ARTIFACT_REPO, "github_release_asset_id": ASSET,
                "artifact_id": str(ASSET), "artifact_sha256": DIGEST}]
            and m.get("private_release_evidence") == {"packaging_run": "48658216530", "packaging_attempt": "1",
                "packaging_evidence_artifact_id": "16462099434", "release_id": 477435227}
            and m.get("performance_pair_workflow_sha") == workflow_sha)
    constraints = m["deployment_constraints"]
    expected = {"dispatch_now": [], "signing_receipt_only": ["iphone"], "watch_action": "seal_ordinary_pair"}
    if mid == SIGN_ID:
        require(constraints == expected)
        return mid, workflow_sha, run, None
    grant = constraints.get("performance_pair_qualification")
    require(constraints == {"dispatch_now": ["iphone"], "watch_action": "install_previously_sealed_ordinary_pair",
                            "performance_pair_qualification": grant}
            and isinstance(grant, dict) and set(grant) == QUALIFICATION
            and all(valid(NUMBER, grant[k]) for k in ("run_id", "artifact_id"))
            and all(valid(SHASUM, grant[k]) for k in ("receipt_sha256", "manifest_sha256"))
            and grant["run_id"] != run)
    return mid, workflow_sha, run, grant


def _validate_info(info, identifier):
    expected_platform = "WatchOS" if identifier.startswith(WATCH) else "iPhoneOS"
    require(info.get("CFBundleIdentifier") == identifier and info.get("CFBundleShortVersionString") == VERSION
            and info.get("CFBundleVersion") == BUILD and info.get("CFBundleSupportedPlatforms") == [expected_platform]
            and CAPABILITY not in info and ATTEST_REALM not in info)
    if identifier == WATCH:
        require(info.get("WKCompanionAppBundleIdentifier") == PHONE and "NSExtension" not in info)


def unsigned_archive(p):
    require(p.is_file() and not p.is_symlink())
    with p.open("rb") as stream:
        verify_archive(stream, DIGEST)
    check_archive_members(p)
    with ZipFile(p) as z:
        def entry_info(name):
            item = z.getinfo(name)
            require(0 < item.file_size <= 128*1024)
            return plistlib.loads(z.read(item))
        for expected in EXE:
            names = [name for name in z.namelist() if
                     (name in ["DJConnect.app/Info.plist", "DJConnect.app/Watch/DJConnect.app/Info.plist"]
                      or name.endswith(".appex/Info.plist")) and entry_info(name).get("CFBundleIdentifier") == expected]
            require(len(names) == 1)
            name, = names
            info = entry_info(name)
            _validate_info(info, expected)
            exe = info.get("CFBundleExecutable")
            require(valid(r"[A-Za-z0-9_-]+", exe))
            with z.open(name.rsplit("/", 1)[0]+"/"+exe) as stream:
                verify_archive(stream, EXE[expected])


def signed_pair(phone, env):
    leaf = env["SIGNING_IDENTITY"].lower()
    require(valid(r"[0-9a-f]{40}", leaf))
    watch, widgets = app_targets(phone)
    proof = {}
    for app, identifier in ((phone, PHONE), (watch, WATCH), *widgets):
        info, grants = read_signed_host(app, signing_requirement=signing_requirement(identifier, leaf))
        _validate_info(info, identifier)
        require(info.get(APS) == "development" and grants.get("aps-environment") == "development"
                and grants.get("application-identifier") == TEAM+"."+identifier
                and grants.get("com.apple.developer.team-identifier") == TEAM
                and ATTEST_OPT_IN not in grants
                and (grants.get(APP_ATTEST) == "development" if identifier == PHONE else APP_ATTEST not in grants))
        profile = verified_cms(_read_regular(app/"embedded.mobileprovision", 1024*1024))
        udid = env["WATCH_UDID" if identifier.startswith(WATCH) else "IPHONE_UDID"].lower()
        expiry = profile.get("ExpirationDate")
        require(isinstance(expiry, datetime) and (expiry if expiry.tzinfo else expiry.replace(tzinfo=timezone.utc)) > datetime.now(timezone.utc)
                and profile.get("TeamIdentifier") == [TEAM]
                and any(udid == d.lower() for d in profile.get("ProvisionedDevices", []) if isinstance(d, str))
                and any(hashlib.sha1(cert).hexdigest() == leaf for cert in profile.get("DeveloperCertificates", []) if isinstance(cert, bytes)))
        proof[identifier] = signed_tree_sha256(app)
    return proof


def slot(home, run, create=False):
    require(valid(NUMBER, run))
    directory = home/".djc-performance-40590-pair-seals"
    if create:
        directory.mkdir(mode=0o700, exist_ok=True)
    private(directory, 0o700, True)
    p = directory/run
    if create:
        p.mkdir(mode=0o700)
    private(p, 0o700, True)
    return p


def check_seal(s, *, workflow_sha, qualification, now):
    require(set(s) == {"kind", "source_sha", "workflow_sha", "run_id", "run_attempt", "asset_id", "asset_sha256",
                       "manifest_sha256", "signed_archive_sha256", "archive_bytes", "signed_trees",
                       "issued_ms", "expires_ms"}
            and (s["kind"], s["source_sha"], s["workflow_sha"], s["run_id"], s["run_attempt"], s["asset_id"],
                 s["asset_sha256"], s["manifest_sha256"]) ==
                (HOSTED_ARTIFACT, SOURCE, workflow_sha, qualification["run_id"], "1", ASSET, DIGEST, qualification["manifest_sha256"])
            and set(s["signed_trees"]) == set(EXE) and all(valid(SHASUM, x) for x in s["signed_trees"].values())
            and valid(SHASUM, s["signed_archive_sha256"]) and type(s["archive_bytes"]) is int
            and 0 < s["archive_bytes"] <= MAX_ARCHIVE and type(s["issued_ms"]) is int and type(s["expires_ms"]) is int
            and 0 < s["issued_ms"] <= now < s["expires_ms"] and s["expires_ms"]-s["issued_ms"] == DAY_MS)


def seal_pair(phone, raw, output, env, home):
    mid, wf, run, _ = check_manifest(raw, env)
    require(output.name == "performance-pair-seal.json")
    require(mid == SIGN_ID)
    trees = signed_pair(phone, env)
    p = slot(home, run, True)
    archive = p/"signed-pair.zip"
    subprocess.run(["/usr/bin/ditto", "-c", "-k", "--norsrc", "--keepParent", str(phone), str(archive)],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, timeout=300)
    archive.chmod(0o600)
    check_archive_members(archive)
    now = now_ms()
    s = dict(kind=HOSTED_ARTIFACT, source_sha=SOURCE, workflow_sha=wf, run_id=run, run_attempt="1",
             asset_id=ASSET, asset_sha256=DIGEST, manifest_sha256=sha(raw), signed_trees=trees,
             signed_archive_sha256=bounded_file_sha256(archive, MAX_ARCHIVE), archive_bytes=archive.stat().st_size,
             issued_ms=now, expires_ms=now+DAY_MS)
    check_seal(s, workflow_sha=wf, qualification={"run_id":run, "manifest_sha256":sha(raw)}, now=now)
    put(p/"seal.json", canonical({"public":s, "paired_device_binding_sha256":binding(env)})+b"\n")
    sync_directory(p)
    put(output, canonical(s)+b"\n")


def hosted_receipt(qualification, workflow_sha, run, jobs, artifact, zip_bytes):
    rid = qualification["run_id"]
    require(str(run.get("id")) == rid and run.get("run_attempt") == 1 and run.get("head_sha") == workflow_sha
            and run.get("head_branch") == "main" and run.get("event") == "workflow_dispatch"
            and run.get("path") == WORKFLOW and run.get("head_repository", {}).get("id") == 1264041589
            and (run.get("status"),run.get("conclusion")) == ("completed","success"))
    matches = [j for j in jobs["jobs"] if str(j.get("run_id")) == rid and j.get("run_attempt") == 1
               and (j.get("runner_name"),j.get("conclusion")) == ("djconnect-apple-macos-macmini","success")
               and any(s.get("name") == "Publish redacted performance seal" and s.get("conclusion") == "success"
                       for s in j.get("steps", []))]
    require(len(matches)==1 and str(artifact.get("id")) == qualification["artifact_id"]
            and artifact.get("name") == HOSTED_ARTIFACT and artifact.get("expired") is False
            and str(artifact.get("workflow_run", {}).get("id")) == rid
            and artifact.get("workflow_run", {}).get("head_sha") == workflow_sha
            and artifact.get("digest") == "sha256:"+sha(zip_bytes))
    with ZipFile(io.BytesIO(zip_bytes)) as z:
        require(z.namelist() == ["performance-pair-seal.json"] and 0 < z.getinfo(z.namelist()[0]).file_size <= 8192)
        raw = z.read(z.namelist()[0])
    require(sha(raw) == qualification["receipt_sha256"])
    return raw


def prepare_install(raw, evidence, output, env, home):
    mid, wf, deploy_run, grant = check_manifest(raw, env)
    require(mid == INSTALL_ID)
    read = lambda name, size: _read_regular(evidence/name, size)
    remote = hosted_receipt(grant, wf, read_json(read("run.json", 128*1024)),
                            read_json(read("jobs.json", 512*1024)), read_json(read("artifact.json", 32*1024)),
                            read("seal.zip", 32*1024))
    p = slot(home, grant["run_id"])
    path = p/"signed-pair.zip"
    private(p/"seal.json", 0o600)
    private(path, 0o600)
    local = read_json(_read_regular(p/"seal.json", 16384))
    s = local["public"]
    require(set(local) == {"public","paired_device_binding_sha256"}
            and local["paired_device_binding_sha256"] == binding(env) and canonical(s)+b"\n" == remote
            and not (p/"install.claim").exists())
    check_seal(s, workflow_sha=wf, qualification=grant, now=now_ms())
    output.mkdir(mode=0o700)
    snapshot = output/"signed-pair.zip"
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as src, snapshot.open("xb") as dst:
        size = 0
        while chunk := src.read(1024*1024):
            size += len(chunk)
            require(size <= s["archive_bytes"])
            dst.write(chunk)
    require(size == s["archive_bytes"] and bounded_file_sha256(snapshot, MAX_ARCHIVE) == s["signed_archive_sha256"])
    check_archive_members(snapshot)
    subprocess.run(["/usr/bin/ditto", "-x", "-k", "--norsrc", str(snapshot), str(output)],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, timeout=300)
    require(signed_pair(output/"DJConnect.app", env) == s["signed_trees"])
    check_seal(s, workflow_sha=wf, qualification=grant, now=now_ms())
    put(p/"install.claim", canonical({"run_id":deploy_run, "seal_sha256":grant["receipt_sha256"]})+b"\n")
    sync_directory(p)


def device_preflight(document, env):
    binding(env)  # Distinct bounded physical device IDs, never logged.
    for key, device_type in (("IPHONE_UDID", "iPhone"), ("WATCH_UDID", "appleWatch")):
        matches = [d for d in document["result"]["devices"] if
                   d.get("hardwareProperties", {}).get("udid", "").lower() == env[key].lower()]
        require(len(matches) == 1)
        device, = matches
        hw, props, connection = (device[name] for name in
                                 ("hardwareProperties", "deviceProperties", "connectionProperties"))
        require((hw.get("deviceType"), hw.get("reality")) == (device_type, "physical")
                and props.get("developerModeStatus") == "enabled"
                and connection.get("pairingState") == "paired"
                and (connection.get("tunnelState") == "connected" or
                     (connection.get("tunnelState") == "disconnected" and
                      connection.get("transportType") in {"localNetwork", "usb"})))


def installed(phone, watch, env):
    mid, workflow_sha, run_id = metadata(env)
    require(mid == INSTALL_ID)
    for result, identifier in ((phone, PHONE), (watch, WATCH)):
        entries = [a for a in result["result"]["apps"] if a.get("bundleIdentifier") == identifier]
        require(len(entries) == 1 and entries[0].get("version") == VERSION
                and str(entries[0].get("bundleVersion")) == BUILD)
    return dict(kind="apple_performance_40590_pair_install_readback", source_sha=SOURCE, workflow_sha=workflow_sha,
                run_id=run_id, manifest_id=mid, iphone_build=BUILD, watch_build=BUILD,
                iphone_version=VERSION, watch_version=VERSION, evidence_scope="installation_and_build_readback_only")



def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("phase", choices=("manifest", "unsigned", "seal", "prepare-install", "device-preflight", "installed"))
    parser.add_argument("paths", type=Path, nargs="+")
    a = parser.parse_args()
    require(len(a.paths) == {"manifest": 1, "unsigned": 1, "seal": 3, "prepare-install": 3,
                             "device-preflight": 1, "installed": 2}[a.phase])
    if a.phase == "unsigned":
        unsigned_archive(a.paths[0])
    elif a.phase == "device-preflight":
        require(metadata(os.environ)[0] == INSTALL_ID)
        device_preflight(read_json(_read_regular(a.paths[0], 512*1024)), os.environ)
    elif a.phase == "installed":
        report = installed(*(read_json(_read_regular(p, 1024*1024)) for p in a.paths), os.environ)
        print(canonical(report).decode())
    else:
        raw = _read_regular(a.paths[0], 64*1024)
        if a.phase == "manifest":
            check_manifest(raw, os.environ)
        elif a.phase == "seal":
            seal_pair(a.paths[1], raw, a.paths[2], os.environ, Path.home())
        else:
            prepare_install(raw, a.paths[1], a.paths[2], os.environ, Path.home())


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, TypeError, KeyError, AttributeError, RuntimeError, BadZipFile,
            subprocess.SubprocessError):
        raise SystemExit("Protected performance pair verification failed.") from None
