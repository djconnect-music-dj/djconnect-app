"""Protected paired Watch signing inputs and receipt-only readback. Never signs or installs."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import tempfile
from zipfile import BadZipFile, ZipFile

from private_apple_artifact import verify_archive
from protected_watch_moment_evidence import (
    APP_ATTEST, APP_GROUP, APP_GROUPS, ATTEST_OPT_IN, ATTEST_REALM, CAPABILITY, PHONE,
    PHONE_WIDGET, TEAM, WATCH, WATCH_WIDGET, read_candidate, signing_requirement,
)
from protected_watch_moment_signing_plan import ROLE_KEY, _read_regular, _unique_pairs, make_plan
from signed_iphone_host_receipt import REPOSITORY, bounded_file_sha256, canonical, read_signed_host, require, valid

MANIFEST_ID = "release-apple-internal-4.1.20-40588-iphone-watch-moment-attest"
SUCCESSOR_MANIFEST_ID = "release-apple-internal-4.1.22-40590-iphone-watch-moment-attest"
CONSOLIDATED_MANIFEST_ID = "release-apple-internal-4.1.23-40591-iphone-watch-moment-attest"
CONSOLIDATED_PRODUCT_SHA = "a9bc496bd4bc78463c71c8febee1b481febf12bb"
PAIRED_RELEASES = {MANIFEST_ID: ("4.1.20", "40588"), SUCCESSOR_MANIFEST_ID: ("4.1.22", "40590"),
                   CONSOLIDATED_MANIFEST_ID: ("4.1.23", "40591")}


def paired_release(manifest_id):
    require(manifest_id in PAIRED_RELEASES)
    return PAIRED_RELEASES[manifest_id]


WORKFLOW_REF = REPOSITORY + "/.github/workflows/apple-iphone-secure-distribution-relay.yml@refs/heads/main"
APS = "DJConnectInternalAPNSEnvironment"
DIGEST = r"[0-9a-f]{64}"
WATCH_REL = Path("Watch/DJConnect.app")


def metadata(env, *, workflow_ref=WORKFLOW_REF):
    # The protected environment and approved immutable Core manifest are the
    # authority. These equality fences never confer that authority by themselves.
    require(env.get("GITHUB_ACTIONS") == "true" and env.get("GITHUB_EVENT_NAME") == "workflow_dispatch"
            and env.get("GITHUB_REPOSITORY") == REPOSITORY and env.get("GITHUB_REPOSITORY_ID") == "1264041589"
            and env.get("GITHUB_REF") == "refs/heads/main" and env.get("GITHUB_WORKFLOW_REF") == workflow_ref
            and env.get("RUNNER_NAME") == "djconnect-apple-macos-macmini"
            and env.get("OPERATION") == "signed_host_receipt_only" and env.get("MANIFEST_ID") in PAIRED_RELEASES
            and (env.get("CANDIDATE_SHA") == CONSOLIDATED_PRODUCT_SHA
                 if env.get("MANIFEST_ID") == CONSOLIDATED_MANIFEST_ID
                 else env.get("CANDIDATE_SHA") == env.get("GITHUB_SHA"))
            and valid(r"[0-9a-f]{40}", env.get("GITHUB_SHA"))
            and valid(r"[0-9a-f]{40}", env.get("CANDIDATE_SHA"))
            and valid(r"[1-9][0-9]{0,15}", env.get("ARTIFACT_ID"))
            and valid(DIGEST, env.get("ARTIFACT_SHA256"))
            and valid(r"[1-9][0-9]{0,15}", env.get("GITHUB_RUN_ID"))
            and valid(r"[1-9][0-9]{0,15}", env.get("GITHUB_RUN_ATTEMPT")))
    return {"repository": REPOSITORY, "candidate_sha": env["CANDIDATE_SHA"], "relay_source_sha": env["GITHUB_SHA"],
            "run_id": env["GITHUB_RUN_ID"], "run_attempt": env["GITHUB_RUN_ATTEMPT"], "manifest_id": env["MANIFEST_ID"],
            "artifact_id": env["ARTIFACT_ID"], "artifact_sha256": env["ARTIFACT_SHA256"]}


def unchanged_phone(info, manifest_id=MANIFEST_ID):
    version, build = paired_release(manifest_id)
    return (info.get("CFBundleIdentifier") == PHONE and info.get("CFBundleShortVersionString") == version
            and info.get("CFBundleVersion") == build and info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"]
            and CAPABILITY not in info and ATTEST_REALM not in info)


def app_targets(phone):
    watch = phone / WATCH_REL
    require(all(p.is_dir() and not p.is_symlink() for p in (phone, watch.parent, watch))
            and phone.name == "DJConnect.app" and list(watch.parent.glob("*.app")) == [watch])
    result = []
    for app, identifier in ((phone, PHONE_WIDGET), (watch, WATCH_WIDGET)):
        plugins = app / "PlugIns"
        require(plugins.is_dir() and not plugins.is_symlink())
        matches = []
        for extension in plugins.glob("*.appex"):
            require(extension.is_dir() and not extension.is_symlink())
            info = plistlib.loads(_read_regular(extension / "Info.plist", 128 * 1024))
            if info.get("CFBundleIdentifier") == identifier:
                matches.append(extension)
        require(len(matches) == 1)
        result.append((matches[0], identifier))
    return watch, result


def archive_inputs(archive_path, expected_sha, phone, *, exact_unsigned_executables=False, manifest_id=MANIFEST_ID):
    require(archive_path.is_file() and not archive_path.is_symlink())
    required = [("DJConnect.app/Info.plist", phone / "Info.plist"),
                ("DJConnect.app/Watch/DJConnect.app/Info.plist", phone / WATCH_REL / "Info.plist")]
    with archive_path.open("rb") as stream:
        verify_archive(stream, expected_sha)
        stream.seek(0)
        with ZipFile(stream) as archive:
            require(len(archive.infolist()) <= 12_000)
            values = []
            for name, staged in required:
                members = [x for x in archive.infolist() if x.filename == name]
                require(len(members) == 1 and 0 < members[0].file_size <= 128 * 1024)
                data = archive.read(members[0])
                # Keep the original unsigned Watch Info as approval input,
                # even after the staging copy gets the two final markers.
                if name == required[0][0]:
                    candidate = plistlib.loads(data)
                    signed = plistlib.loads(_read_regular(staged, 128 * 1024))
                    require(unchanged_phone(candidate, manifest_id) and unchanged_phone(signed, manifest_id)
                            and all(signed.get(k) == v for k, v in candidate.items() if k != APS))
                values.append(plistlib.loads(data))
                if exact_unsigned_executables:
                    executable = values[-1].get("CFBundleExecutable")
                    require(valid(r"[A-Za-z0-9_-]+", executable))
                    exe_name = name.rsplit("/", 1)[0] + "/" + executable
                    programs = [x for x in archive.infolist() if x.filename == exe_name]
                    require(len(programs) == 1 and 0 < programs[0].file_size <= 134_217_728)
                    staged_sha = bounded_file_sha256(staged.parent / executable, 134_217_728)
                    with archive.open(programs[0]) as archived:
                        verify_archive(archived, staged_sha)
    return values[1]


def verified_cms(blob):
    # System Apple public root anchors only, real CMS signature verification;
    # neither public nor private signing identities are selected here.
    roots = subprocess.run(["/usr/bin/security", "find-certificate", "-a", "-c", "Apple Root CA", "-p",
                            "/System/Library/Keychains/SystemRootCertificates.keychain"],
                           check=True, capture_output=True, timeout=10).stdout
    require(1 <= roots.count(b"-----BEGIN CERTIFICATE-----") <= 8)
    with tempfile.TemporaryDirectory() as work:
        anchors = Path(work) / "public-apple-roots.pem"
        anchors.write_bytes(roots)
        decoded = subprocess.run(["/usr/bin/openssl", "cms", "-verify", "-binary", "-inform", "DER",
                                  "-CAfile", str(anchors), "-purpose", "any"],
                                 input=blob, check=True, capture_output=True, timeout=10).stdout
    return plistlib.loads(decoded)


def selected_staged_profile(pinned_sha, home, manifest_id=MANIFEST_ID):
    # The receipt-only transfer creates a private owner-only directory and a
    # single profile file. Ordinary provisioning roots are never candidates.
    _, build = paired_release(manifest_id)
    # The 40591 manifest intentionally pins the same existing Apple-issued
    # development CMS bytes independently of either app build or signature.
    profile_stage_build = "40590" if manifest_id == CONSOLIDATED_MANIFEST_ID else build
    staging_prefix = (".djc-watch-receipt-only." if manifest_id == MANIFEST_ID
                      else f".djc-watch-receipt-only.{profile_stage_build}.")
    folders = list(home.glob(staging_prefix + "????????"))
    require(len(folders) <= 16)
    matches = []
    for folder in folders:
        if not re.fullmatch(re.escape(staging_prefix) + r"[A-Za-z0-9]{8}", folder.name):
            continue
        attributes = folder.lstat()
        if not (stat.S_ISDIR(attributes.st_mode) and stat.S_IMODE(attributes.st_mode) == 0o700
                and attributes.st_uid == os.getuid()):
            continue
        profile_path = folder / "watch-development.mobileprovision"
        if not profile_path.exists() or profile_path.is_symlink():
            continue
        attributes = profile_path.lstat()
        if not (stat.S_ISREG(attributes.st_mode) and stat.S_IMODE(attributes.st_mode) == 0o600
                and attributes.st_uid == os.getuid()):
            continue
        blob = _read_regular(profile_path, 1_048_576)
        if hashlib.sha256(blob).hexdigest() == pinned_sha:
            matches.append((profile_path, blob))
    require(len(matches) == 1)
    return matches[0]


def protected_inputs(manifest_bytes, manifest_sha, original_watch, profile_blob, *, profile, facts, watch_udid, leaf, now):
    expected = hashlib.sha256(profile_blob).hexdigest()
    plan = make_plan(manifest_bytes=manifest_bytes, approved_manifest_sha256=manifest_sha,
                     manifest_id=facts["manifest_id"], candidate_sha=facts["candidate_sha"],
                     artifact_id=int(facts["artifact_id"]), artifact_sha256=facts["artifact_sha256"],
                     nested_watch_info=original_watch, selected_profile=profile, selected_profile_sha256=expected,
                     expected_watch_udid=watch_udid, signing_identity_sha1=leaf, now=now)
    # Copy ordinary grants unmodified and replace the independent realm with
    # the explicit scalar signed value. The CMS may authorize both realms.
    info = dict(original_watch, **plan["marker_updates"], **{APS: "development"})
    grants = dict(profile["Entitlements"], **plan["expected_signed_entitlement_updates"])
    return expected, info, grants


def post_verify(phone, watch, widgets, profile_sha, info, grants, facts, leaf):
    version, build = paired_release(facts["manifest_id"])
    signed_info, signed_grants = read_signed_host(watch, signing_requirement=signing_requirement(WATCH, leaf))
    require(signed_info == info and signed_grants == grants)
    for path, identifier in ((phone, PHONE), *widgets):
        other, entitlements = read_signed_host(path, signing_requirement=signing_requirement(identifier, leaf))
        require(other.get("CFBundleIdentifier") == identifier
                and other.get("CFBundleVersion") == build
                and other.get("CFBundleShortVersionString") == version
                and CAPABILITY not in other and ATTEST_REALM not in other
                and ATTEST_OPT_IN not in entitlements
                and entitlements.get("application-identifier") == TEAM + "." + identifier
                and entitlements.get("com.apple.developer.team-identifier") == TEAM
                and entitlements.get("aps-environment") == "development"
                and APP_GROUP in entitlements.get(APP_GROUPS, []))
        if identifier in {PHONE_WIDGET, WATCH_WIDGET}:
            require(other.get("NSExtension", {}).get("NSExtensionPointIdentifier") == "com.apple.widgetkit-extension")
    return read_candidate(phone, watch, facts, expected_profile_sha256=profile_sha, signing_leaf_sha1=leaf)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("phase", choices=("prepare", "receipt"))
    parser.add_argument("--approved-manifest", type=Path, required=True)
    parser.add_argument("--approved-manifest-sha256", required=True)
    parser.add_argument("--verified-archive", type=Path, required=True)
    parser.add_argument("--phone-app", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    facts = metadata(os.environ)
    watch, widgets = app_targets(args.phone_app)
    manifest_bytes = _read_regular(args.approved_manifest, 64 * 1024)
    require(hashlib.sha256(manifest_bytes).hexdigest() == args.approved_manifest_sha256)
    constraint = json.loads(manifest_bytes, object_pairs_hook=_unique_pairs)["deployment_constraints"][ROLE_KEY]
    pinned_sha = constraint["selected_watch_profile_sha256"]
    require(valid(DIGEST, pinned_sha))
    profile_path, profile_blob = selected_staged_profile(pinned_sha, Path.home(), facts["manifest_id"])
    profile = verified_cms(profile_blob)
    leaf = os.environ["SIGNING_IDENTITY"].lower()
    require(valid(r"[A-Fa-f0-9-]{18,54}", os.environ.get("WATCH_UDID")))
    original = archive_inputs(args.verified_archive, facts["artifact_sha256"], args.phone_app,
                              exact_unsigned_executables=args.phase == "prepare", manifest_id=facts["manifest_id"])
    profile_sha, info, grants = protected_inputs(manifest_bytes, args.approved_manifest_sha256, original,
                                                profile_blob, profile=profile, facts=facts,
                                                watch_udid=os.environ["WATCH_UDID"], leaf=leaf,
                                                now=datetime.now(timezone.utc))
    if args.phase == "prepare":
        require(plistlib.loads(_read_regular(watch / "Info.plist", 128 * 1024)) == original
                and not (watch / "_CodeSignature").exists() and not (watch / "embedded.mobileprovision").exists())
        # Fresh private sidecars only. The existing paired signer owns the
        # only code signature and consumes this plan exclusively for the host.
        args.output.mkdir(mode=0o700)
        for name, data in [("watch-info.plist", plistlib.dumps(info)),
                           ("watch-entitlements.plist", plistlib.dumps(grants)),
                           ("watch-profile-sha256.txt", (profile_sha + "\n").encode()),
                           ("watch-profile-path.txt", (str(profile_path) + "\n").encode())]:
            with (args.output / name).open("xb") as file:
                file.write(data)
    else:
        require(args.output.name == f'ordinary-watch-moment-signed-distribution-{facts["run_id"]}-{facts["run_attempt"]}.json')
        receipt = post_verify(args.phone_app, watch, widgets, profile_sha, info, grants, facts, leaf)
        with args.output.open("xb") as file:
            file.write(canonical(receipt) + b"\n")


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError, TypeError, AttributeError, ValueError, RuntimeError, BadZipFile, subprocess.SubprocessError):
        raise SystemExit("Protected paired Watch signing qualification is unavailable") from None
