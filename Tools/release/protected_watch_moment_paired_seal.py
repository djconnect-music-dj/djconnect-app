"""One exact protected Watch install: seal private bytes, later verify and claim. No signing or device commands."""
import argparse
from contextlib import contextmanager
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import posixpath
import stat
import subprocess
import time
from zipfile import BadZipFile, ZipFile

from private_apple_artifact import verify_binding
from protected_watch_moment_evidence import read_candidate, signing_requirement, PHONE
from protected_watch_moment_relay import (MANIFEST_ID, SUCCESSOR_MANIFEST_ID, WORKFLOW_REF,
                                           app_targets, metadata, paired_release, unchanged_phone,
                                           CONSOLIDATED_MANIFEST_ID, WORKFLOW_REF)
from protected_watch_moment_signing_plan import PRIVATE_REPOSITORY_ID, _read_regular, _unique_pairs
from signed_iphone_host_receipt import (
    InvalidReceipt, REPOSITORY, bounded_file_sha256, canonical, read_signed_host, require, signed_tree_sha256, valid,
)

INSTALL_ID = "release-apple-internal-4.1.20-40588-iphone-watch-moment-protected-install"
SUCCESSOR_INSTALL_ID = "release-apple-internal-4.1.22-40590-iphone-watch-moment-protected-install"
CONSOLIDATED_INSTALL_ID = "release-apple-internal-4.1.23-40591-iphone-watch-moment-protected-install"
CONSOLIDATED_PRIOR_SIGNING_SHA = "37b7b20b7beaa04544dad9195bf16d46a8e56188"
WATCH_RESUME_PARTIAL_RUN = "48782987188"
WATCH_RESUME_PARTIAL_SHA = "912a751f43587cebb049e4f61ff9e16d082efef9"
WATCH_RESUME_WORKFLOW = "apple-40591-private-watch-resume.yml"
INSTALL_RELEASES = {INSTALL_ID: MANIFEST_ID, SUCCESSOR_INSTALL_ID: SUCCESSOR_MANIFEST_ID,
                    CONSOLIDATED_INSTALL_ID: CONSOLIDATED_MANIFEST_ID}
INSTALL_ROLE = "watch_moment_paired_install_v1"
SEAL_KIND = "ordinary_watch_moment_paired_seal_v1"
SEAL_STORAGE = ".djc-watch-paired-seals-v1"
SEAL_ARTIFACT = "ordinary-watch-moment-paired-seal"
DAY_MS = 86_400_000
MAX_ARCHIVE = 640 * 1024 * 1024
NUMBER = r"[1-9][0-9]{0,15}"
HEX = r"[0-9a-f]{64}"
QUALIFICATION_FIELDS = {"qualification_run_id", "qualification_run_attempt", "qualification_seal_artifact_id",
                        "qualification_seal_sha256"}
SEAL_FIELDS = {"version","kind","repository","candidate_sha","qualification_manifest_sha256","qualification_run_id",
               "qualification_run_attempt","original_asset_id","original_asset_sha256","archive_sha256",
               "archive_bytes","phone_tree_sha256","watch_tree_sha256","watch_profile_sha256","signing_leaf_sha1",
               "watch_receipt_sha256","issued_at_ms","expires_at_ms"}


_EXPECTED_FAILURES = (OSError, ValueError, TypeError, KeyError, AttributeError,
                      RuntimeError, BadZipFile, subprocess.SubprocessError)
_INSTALL_STAGES = frozenset({"manifest", "hosted-evidence", "local-binding-archive",
                             "snapshot", "extract", "apple-trust-signed-match", "claim"})


class InstallStageFailure(InvalidReceipt):
    def __init__(self, stage):
        # Log only an allowlisted constant. Never carry the caught exception,
        # since it may contain a private path, certificate, or device value.
        code = stage if isinstance(stage, str) and stage in _INSTALL_STAGES else "unknown"
        super().__init__(f"Protected paired Watch seal unavailable (stage: {code})")


@contextmanager
def install_stage(stage):
    try:
        yield
    except _EXPECTED_FAILURES:
        raise InstallStageFailure(stage) from None


def read_json(raw):
    return json.loads(raw, object_pairs_hook=_unique_pairs)


def now_ms():
    return time.time_ns() // 1_000_000


def private(path, mode, directory=False):
    s = path.lstat()
    require(s.st_uid == os.getuid() and stat.S_IMODE(s.st_mode) == mode
            and (stat.S_ISDIR(s.st_mode) if directory else stat.S_ISREG(s.st_mode)))


def store(home, create=False):
    p = home / SEAL_STORAGE
    if create:
        p.mkdir(mode=0o700, exist_ok=True)
    private(p, 0o700, True)
    return p


def local_slot(home, run, attempt, create=False):
    require(valid(NUMBER, run) and valid(NUMBER, attempt))
    p = store(home, create) / (run + "-" + attempt)
    if create:
        p.mkdir(mode=0o700)
    private(p, 0o700, True)
    return p


def put(path, data):
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())


def sync_directory(path):
    fd=os.open(path,os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def binding(env):
    phone, watch = env["IPHONE_UDID"].lower(), env["WATCH_UDID"].lower()
    require(phone != watch and all(valid(r"[a-f0-9-]{18,54}", v) for v in (phone, watch)))
    # Never in the public evidence or GitHub outputs.
    return hashlib.sha256(canonical(["DJC-WATCH-PAIR-INSTALL-LOCAL-V1",phone,watch])).hexdigest()


def make_seal(facts, manifest_sha, size, archive_sha, phone_sha, watch_sha, profile_sha, leaf, receipt_sha, issued):
    public = {"version":1,"kind":SEAL_KIND,"repository":REPOSITORY,"candidate_sha":facts["candidate_sha"],
              "qualification_manifest_sha256":manifest_sha,"qualification_run_id":facts["run_id"],
              "qualification_run_attempt":facts["run_attempt"],"original_asset_id":facts["artifact_id"],
              "original_asset_sha256":facts["artifact_sha256"],"archive_sha256":archive_sha,"archive_bytes":size,
              "phone_tree_sha256":phone_sha,"watch_tree_sha256":watch_sha,"watch_profile_sha256":profile_sha,
              "signing_leaf_sha1":leaf,"watch_receipt_sha256":receipt_sha,"issued_at_ms":issued,
              "expires_at_ms":issued+DAY_MS}
    check_seal(public, issued)
    return public


def check_seal(seal, now):
    require(isinstance(seal,dict) and set(seal)==SEAL_FIELDS and seal["version"]==1 and seal["kind"]==SEAL_KIND
            and seal["repository"]==REPOSITORY and valid(r"[0-9a-f]{40}",seal["candidate_sha"])
            and valid(r"[0-9a-f]{40}",seal["signing_leaf_sha1"])
            and all(valid(NUMBER, seal[k]) for k in ("qualification_run_id","qualification_run_attempt","original_asset_id"))
            and all(valid(HEX,seal[k]) for k in ("qualification_manifest_sha256","original_asset_sha256","archive_sha256",
                                              "phone_tree_sha256","watch_tree_sha256","watch_profile_sha256","watch_receipt_sha256"))
            and type(seal["archive_bytes"]) is int and 0<seal["archive_bytes"]<=MAX_ARCHIVE
            and type(seal["issued_at_ms"]) is int and type(seal["expires_at_ms"]) is int
            and 0<seal["issued_at_ms"]<=now<seal["expires_at_ms"]<=9_007_199_254_740_991
            and seal["expires_at_ms"]-seal["issued_at_ms"]==DAY_MS)


def verify_signed_pair(phone, facts, profile, leaf, receipt_bytes):
    watch, _ = app_targets(phone)
    iphone_info, _ = read_signed_host(phone, signing_requirement=signing_requirement(PHONE, leaf))
    require(unchanged_phone(iphone_info, facts["manifest_id"]))
    result = read_candidate(phone, watch, facts, expected_profile_sha256=profile, signing_leaf_sha1=leaf)
    require(canonical(result)+b"\n"==receipt_bytes)
    return signed_tree_sha256(phone), signed_tree_sha256(watch)


def seal_pair(phone, receipt, qualification_manifest_sha, output, env, home):
    facts = metadata(env)
    require(valid(HEX, qualification_manifest_sha) and
            output.name == f'ordinary-watch-paired-seal-{facts["run_id"]}-{facts["run_attempt"]}.json')
    receipt_bytes = _read_regular(receipt,16*1024)
    profile = read_json(receipt_bytes)["candidate_evidence"]["signed_provisioning_profile_sha256"]
    leaf = env["SIGNING_IDENTITY"].lower()
    phone_sha,watch_sha=verify_signed_pair(phone,facts,profile,leaf,receipt_bytes)
    p=local_slot(home,facts["run_id"],facts["run_attempt"],True)
    zip_path=p/"signed-pair.zip"
    subprocess.run(["/usr/bin/ditto","-c","-k","--norsrc","--keepParent",str(phone),str(zip_path)],
                   check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=300)
    zip_path.chmod(0o600)
    private(zip_path,0o600)
    check_archive_members(zip_path)
    public=make_seal(facts,qualification_manifest_sha,zip_path.stat().st_size,
                     bounded_file_sha256(zip_path,MAX_ARCHIVE),phone_sha,watch_sha,profile,leaf,
                     hashlib.sha256(receipt_bytes).hexdigest(),now_ms())
    put(p/"watch-receipt.json",receipt_bytes)
    put(p/"seal.json",canonical({"public":public,"paired_device_binding_sha256":binding(env)})+b"\n")
    sync_directory(p)
    put(output,canonical(public)+b"\n")


def install_manifest(raw, digest, env, *, watch_resume=False):
    require(valid(HEX,digest) and hashlib.sha256(raw).hexdigest()==digest)
    # Share all exact hosted-run guards. Only the explicit operation and
    # manifest ID differ; the original artifact/main SHA are still identical.
    install_id=env.get("MANIFEST_ID")
    require(env.get("OPERATION")=="deploy" and install_id in INSTALL_RELEASES)
    qualification_id=INSTALL_RELEASES[install_id]
    version,build=paired_release(qualification_id)
    checked=dict(env,OPERATION="signed_host_receipt_only",MANIFEST_ID=qualification_id)
    if watch_resume:
        require(install_id == CONSOLIDATED_INSTALL_ID)
        workflow_ref = f"{REPOSITORY}/.github/workflows/{WATCH_RESUME_WORKFLOW}@refs/heads/main"
    else:
        workflow_ref = (f"{REPOSITORY}/.github/workflows/apple-40591-private-paired-install.yml@refs/heads/main"
                        if install_id == CONSOLIDATED_INSTALL_ID else WORKFLOW_REF)
    facts=metadata(checked,workflow_ref=workflow_ref)
    m=read_json(raw)
    verify_binding(m,manifest_id=install_id,source_sha=facts["candidate_sha"],source_repository=REPOSITORY,
                   device="iphone",repository_id=PRIVATE_REPOSITORY_ID,asset_id=int(facts["artifact_id"]),
                   checksum=facts["artifact_sha256"],operation="deploy")
    limits=m["deployment_constraints"]
    require(limits.get("dispatch_now")==["iphone"] and "signing_receipt_only" not in limits)
    apple=[x for x in m["repositories"] if x.get("repository")==REPOSITORY]
    require(len(apple)==1 and apple[0].get("version")==version and str(apple[0].get("build_number"))==build)
    grant=limits[INSTALL_ROLE]
    require(isinstance(grant,dict) and set(grant)==QUALIFICATION_FIELDS
            and all(valid(NUMBER,grant[k]) for k in QUALIFICATION_FIELDS-{"qualification_seal_sha256"})
            and valid(HEX,grant["qualification_seal_sha256"]) and grant["qualification_run_id"]!=facts["run_id"])
    return facts,grant


def prior_seal_output(grant, facts, run, jobs, artifact, zip_bytes):
    r,a=grant["qualification_run_id"],grant["qualification_run_attempt"]
    signing_sha = (CONSOLIDATED_PRIOR_SIGNING_SHA
                   if facts.get("manifest_id") == CONSOLIDATED_MANIFEST_ID else facts["candidate_sha"])
    require(str(run.get("id"))==r and str(run.get("run_attempt"))==a and run.get("head_sha")==signing_sha
            and run.get("head_branch")=="main" and run.get("event")=="workflow_dispatch"
            and run.get("path")==".github/workflows/apple-iphone-secure-distribution-relay.yml"
            and run.get("head_repository",{}).get("id")==1264041589
            and run.get("status")=="completed" and run.get("conclusion")=="success")
    ok=[j for j in jobs.get("jobs",[]) if str(j.get("run_id"))==r and str(j.get("run_attempt"))==a
        and j.get("runner_name")=="djconnect-apple-macos-macmini" and j.get("conclusion")=="success"
        and any(s.get("name")=="Retain redacted sealed Watch pair evidence" and s.get("conclusion")=="success"
                for s in j.get("steps",[]))]
    require(len(ok)==1 and str(artifact.get("id"))==grant["qualification_seal_artifact_id"]
            and artifact.get("name")==SEAL_ARTIFACT and artifact.get("expired") is False
            and str(artifact.get("workflow_run",{}).get("id"))==r
            and artifact.get("workflow_run",{}).get("head_sha")==signing_sha
            and artifact.get("digest")=="sha256:"+hashlib.sha256(zip_bytes).hexdigest())
    with ZipFile(io.BytesIO(zip_bytes)) as exported:
        expected=f"ordinary-watch-paired-seal-{r}-{a}.json"
        require(exported.namelist()==[expected] and 0<exported.getinfo(expected).file_size<=8*1024)
        blob=exported.read(expected)
    require(hashlib.sha256(blob).hexdigest()==grant["qualification_seal_sha256"])
    return blob


def check_archive_members(archive_path):
    with ZipFile(archive_path) as z:
        entries=z.infolist()
        require(0<len(entries)<=12_000 and 0<sum(i.file_size for i in entries)<=2*1024**3)
        seen=set()
        symlinks=set()
        for item in entries:
            raw=item.filename.rstrip("/")
            parts=PurePosixPath(raw).parts
            require(parts and parts[0]=="DJConnect.app" and raw=="/".join(parts)
                    and all(p not in {".",".."} for p in parts)
                    and "\\" not in raw and raw.casefold() not in seen)
            seen.add(raw.casefold())
            mode=stat.S_IFMT(item.external_attr >> 16)
            require(mode in (0,stat.S_IFDIR,stat.S_IFREG,stat.S_IFLNK))
            if mode==stat.S_IFLNK:
                symlinks.add(raw.casefold())
                require(0<item.file_size<=512)
                dest=z.read(item).decode("utf-8")
                normalized=posixpath.normpath(posixpath.join(posixpath.dirname(raw),dest))
                require(not posixpath.isabs(dest) and "\\" not in dest and ".." not in PurePosixPath(dest).parts and
                        (normalized=="DJConnect.app" or normalized.startswith("DJConnect.app/")))
        require(not any(parent.as_posix() in symlinks for n in seen for parent in PurePosixPath(n).parents))
        require("djconnect.app/info.plist" in seen and "djconnect.app/watch/djconnect.app/info.plist" in seen)


def verify_local_seal(p, remote_bytes, grant, facts, env, now):
    private(p/"seal.json",0o600)
    private(p/"watch-receipt.json",0o600)
    archive=p/"signed-pair.zip"
    private(archive,0o600)
    local=read_json(_read_regular(p/"seal.json",16*1024))
    require(set(local)=={"public","paired_device_binding_sha256"} and local["paired_device_binding_sha256"]==binding(env))
    s=local["public"]
    check_seal(s,now)
    require(canonical(s)+b"\n"==remote_bytes
            and s["qualification_run_id"]==grant["qualification_run_id"]
            and s["qualification_run_attempt"]==grant["qualification_run_attempt"]
            and s["candidate_sha"]==facts["candidate_sha"] and s["original_asset_id"]==facts["artifact_id"]
            and s["original_asset_sha256"]==facts["artifact_sha256"]
            and s["signing_leaf_sha1"]==env["SIGNING_IDENTITY"].lower()
            and s["archive_bytes"]==archive.stat().st_size
            and s["archive_sha256"]==bounded_file_sha256(archive,MAX_ARCHIVE))
    receipt=_read_regular(p/"watch-receipt.json",16*1024)
    require(hashlib.sha256(receipt).hexdigest()==s["watch_receipt_sha256"])
    return s,archive,receipt


def validate_watch_resume(slot, evidence, grant):
    prior_run=read_json(_read_regular(evidence/"partial-run.json",128*1024))
    require(str(prior_run["id"])==WATCH_RESUME_PARTIAL_RUN and str(prior_run["run_attempt"])=="1"
            and prior_run["head_sha"]==WATCH_RESUME_PARTIAL_SHA and prior_run["head_branch"]=="main"
            and prior_run["status"]=="completed" and prior_run["conclusion"]=="failure"
            and prior_run["event"]=="workflow_dispatch"
            and prior_run["path"]==".github/workflows/apple-40591-private-paired-install.yml"
            and prior_run["head_repository"]["id"]==1264041589)
    prior_claim=slot/"install.claim"
    private(prior_claim,0o600)
    require(read_json(_read_regular(prior_claim,4096))=={"version":1,"deploy_run_id":WATCH_RESUME_PARTIAL_RUN,
            "deploy_run_attempt":"1","seal_sha256":grant["qualification_seal_sha256"]})


def prepare_install(p, evidence, output, env, home, *, watch_resume=False):
    with install_stage("manifest"):
        facts,grant=install_manifest(_read_regular(p,64*1024),env["WATCH_CORE_MANIFEST_SHA256"],env,
                                    watch_resume=watch_resume)
    with install_stage("hosted-evidence"):
        read=lambda name,limit: _read_regular(evidence/name,limit)
        remote=prior_seal_output(grant,facts,read_json(read("run.json",128*1024)),read_json(read("jobs.json",512*1024)),
                                read_json(read("artifact.json",32*1024)),read("seal.zip",32*1024))
    with install_stage("local-binding-archive"):
        slot=local_slot(home,grant["qualification_run_id"],grant["qualification_run_attempt"])
        seal,archive,receipt=verify_local_seal(slot,remote,grant,facts,env,now_ms())
    with install_stage("claim"):
        claim=slot/("watch-resume.claim" if watch_resume else "install.claim")
        if watch_resume:
            validate_watch_resume(slot,evidence,grant)
        require(not claim.exists() and not claim.is_symlink())
    with install_stage("snapshot"):
        output.mkdir(mode=0o700)
        # Install only the immutable snapshot that was checked, not a path that
        # could be replaced between inspection and extraction.
        snapshot=output/"signed-pair.zip"
        with os.fdopen(os.open(archive,os.O_RDONLY | os.O_NOFOLLOW),"rb") as src, snapshot.open("xb") as dst:
            size=0
            while chunk:=src.read(1024*1024):
                size+=len(chunk)
                require(size<=seal["archive_bytes"])
                dst.write(chunk)
        require(size==seal["archive_bytes"] and bounded_file_sha256(snapshot,MAX_ARCHIVE)==seal["archive_sha256"])
        check_archive_members(snapshot)
    with install_stage("extract"):
        subprocess.run(["/usr/bin/ditto","-x","-k","--norsrc",str(snapshot),str(output)],
                       check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=300)
    with install_stage("apple-trust-signed-match"):
        receipt_facts=dict(facts,run_id=seal["qualification_run_id"],run_attempt=seal["qualification_run_attempt"])
        if facts["manifest_id"] == CONSOLIDATED_MANIFEST_ID:
            receipt_facts["relay_source_sha"] = CONSOLIDATED_PRIOR_SIGNING_SHA
        phone,watch=verify_signed_pair(output/"DJConnect.app",receipt_facts,
            seal["watch_profile_sha256"],seal["signing_leaf_sha1"],receipt)
        require(phone==seal["phone_tree_sha256"] and watch==seal["watch_tree_sha256"])
        check_seal(seal,now_ms())
    with install_stage("claim"):
        # One claim before any device command; no uncertain/partial automatic retry.
        put(claim,canonical({"version":1,"deploy_run_id":facts["run_id"],
            "deploy_run_attempt":facts["run_attempt"],"seal_sha256":grant["qualification_seal_sha256"]})+b"\n")
        sync_directory(slot)


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument("phase",choices=("seal","prepare-install","prepare-watch-resume"))
    parser.add_argument("--subject",type=Path,required=True)
    parser.add_argument("--evidence",type=Path,required=True)
    parser.add_argument("--output",type=Path,required=True)
    args=parser.parse_args()
    if args.phase=="seal":
        seal_pair(args.subject,args.evidence,os.environ["WATCH_CORE_MANIFEST_SHA256"],args.output,os.environ,Path.home())
    else:
        prepare_install(args.subject,args.evidence,args.output,os.environ,Path.home(),
                        watch_resume=args.phase=="prepare-watch-resume")


if __name__=="__main__":
    try:
        main()
    except InstallStageFailure as error:
        raise SystemExit(str(error)) from None
    except _EXPECTED_FAILURES:
        raise SystemExit("Protected paired Watch seal unavailable") from None
