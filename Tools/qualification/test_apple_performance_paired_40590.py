import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT/"Tools/release"))
import apple_performance_paired_40590 as pair

WORKFLOW_SHA = "1" * 40


def env(operation):
    return dict(GITHUB_ACTIONS="true", GITHUB_EVENT_NAME="workflow_dispatch", GITHUB_REPOSITORY=pair.REPOSITORY,
                GITHUB_REPOSITORY_ID="1264041589", GITHUB_REF="refs/heads/main", GITHUB_SHA=WORKFLOW_SHA,
                GITHUB_WORKFLOW_REF=f"{pair.REPOSITORY}/{pair.WORKFLOW}@refs/heads/main",
                GITHUB_WORKFLOW_SHA=WORKFLOW_SHA, GITHUB_RUN_ATTEMPT="1", GITHUB_RUN_ID="100",
                OPERATION=operation, MANIFEST_ID=pair.SIGN_ID if operation=="signed_host_receipt_only" else pair.INSTALL_ID,
                RUNNER_NAME="djconnect-apple-macos-macmini", CANDIDATE_SHA=pair.SOURCE, ARTIFACT_ID=str(pair.ASSET),
                ARTIFACT_SHA256=pair.DIGEST, ARTIFACT_REPOSITORY_ID=str(pair.ARTIFACT_REPO),
                IPHONE_UDID="a"*20, WATCH_UDID="b"*20)


def manifest(lane):
    mid = env(lane)["MANIFEST_ID"]
    limits = {"dispatch_now": [], "signing_receipt_only": ["iphone"], "watch_action": "seal_ordinary_pair"}
    if lane == "deploy":
        limits = {"dispatch_now": ["iphone"], "watch_action": "install_previously_sealed_ordinary_pair",
                  "performance_pair_qualification": {"run_id":"99", "artifact_id":"55",
                                                    "receipt_sha256":"a"*64, "manifest_sha256":"b"*64}}
    return {"manifest_id":mid, "status":"APPROVED_DEPLOYMENT_DISPATCH_PENDING",
            "approval":{"state":"APPROVED"}, "release_profile":"INTERNAL_RELEASE",
            "platform_version":"4.1", "release_version":"4.1.22", "performance_pair_workflow_sha":WORKFLOW_SHA,
            "deployment_constraints":limits,
            "repositories":[dict(repository=pair.REPOSITORY,source_sha=pair.SOURCE,version="4.1.22",build_number="40590")],
            "artifact_bindings":[dict(target="apple_private_device",target_device="iphone",artifact_id=str(pair.ASSET),
                github_release_asset_id=pair.ASSET,github_repository_id=pair.ARTIFACT_REPO,artifact_sha256=pair.DIGEST,
                paired_watch_validation="required",signing="local_developer_provisioning_required")],
            "private_release_evidence":{"packaging_run":"48658216530", "packaging_attempt":"1",
                "packaging_evidence_artifact_id":"16462099434", "release_id":477435227}}


def device(identifier, kind, tunnel="connected", transport="localNetwork"):
    return {"hardwareProperties":{"udid":identifier,"deviceType":kind,"reality":"physical"},
            "deviceProperties":{"developerModeStatus":"enabled"},
            "connectionProperties":{"pairingState":"paired","tunnelState":tunnel,"transportType":transport}}


def app_info(identifier, build="40590"):
    return {"result":{"apps":[dict(bundleIdentifier=identifier,version="4.1.22",bundleVersion=build)]}}


class PerformancePairTests(unittest.TestCase):
    def cli(self, phase, workflow_env, *data):
        with tempfile.TemporaryDirectory() as root:
            paths = []
            for n, value in enumerate(data):
                out = Path(root)/str(n)
                out.write_text(json.dumps(value))
                paths.append(out)
            return subprocess.run([sys.executable, ROOT/"Tools/release/apple_performance_paired_40590.py", phase, *paths],
                                  env=os.environ | workflow_env, capture_output=True, text=True, timeout=10)

    def test_exact_cli_accepts_read_only_qualification_and_install_manifests(self):
        for lane in ["signed_host_receipt_only","deploy"]:
            with self.subTest(lane=lane):
                self.assertEqual(self.cli("manifest",env(lane),manifest(lane)).returncode,0)

    def test_old_40590_wrong_commit_witness_source_operation_and_retries_rejected(self):
        x="signed_host_receipt_only"
        for field,value in (
            ("MANIFEST_ID","release-apple-internal-4.1.22-40590-iphone-watch-moment-attest"),
            ("CANDIDATE_SHA","28fa901"+"a"*33), ("ARTIFACT_ID","1"), ("ARTIFACT_SHA256","e"*64),
            ("ARTIFACT_REPOSITORY_ID","123"), ("GITHUB_RUN_ATTEMPT","2"), ("OPERATION","deploy"),
            ("RUNNER_NAME","djconnect-apple-macos-macbook"), ("GITHUB_REF","refs/heads/codex"),
            ("GITHUB_WORKFLOW_REF",f"{pair.REPOSITORY}/abc@refs/heads/main")):
            with self.subTest(field=field):
                self.assertNotEqual(self.cli("manifest",env(x)|{field:value},manifest(x)).returncode,0)

    def test_scope_and_cross_operation_witness_require_exact_app_and_signed_run(self):
        for lane,key,value in (
            ("deploy","watch_action","skip"), ("deploy","dispatch_now",["iphone","ipad-mini"]),
            ("signed_host_receipt_only","signing_receipt_only",["iphone","watch"]),
            ("signed_host_receipt_only","dispatch_now",["iphone"])):
            m=manifest(lane)
            m["deployment_constraints"][key]=value
            with self.subTest(lane=lane,key=key):
                self.assertNotEqual(self.cli("manifest",env(lane),m).returncode,0)
        m=manifest("deploy")
        m["deployment_constraints"]["performance_pair_qualification"]["run_id"]="100"
        self.assertNotEqual(self.cli("manifest",env("deploy"),m).returncode,0)
        m=manifest("deploy")
        m["performance_pair_workflow_sha"]=pair.SOURCE
        self.assertNotEqual(self.cli("manifest",env("deploy"),m).returncode,0)

    def test_device_preflight_rejects_unavailable_pair_before_claim(self):
        x=env("deploy")
        phone=device(x["IPHONE_UDID"],"iPhone","disconnected")
        watch=device(x["WATCH_UDID"],"appleWatch")
        result={"result":{"devices":[phone,watch]}}
        self.assertEqual(self.cli("device-preflight",x,result).returncode,0)
        watch["connectionProperties"]={"pairingState":"paired","tunnelState":"unavailable"}
        self.assertNotEqual(self.cli("device-preflight",x,result).returncode,0)

    def test_readback_requires_both_exact_apps_and_never_promises_push(self):
        x=env("deploy")
        good=self.cli("installed",x,app_info(pair.PHONE),app_info(pair.WATCH))
        self.assertEqual(good.returncode,0)
        self.assertEqual(json.loads(good.stdout)["evidence_scope"],"installation_and_build_readback_only")
        self.assertNotEqual(self.cli("installed",x,app_info(pair.PHONE),app_info(pair.WATCH,"40589")).returncode,0)
        self.assertNotEqual(self.cli("installed",x,app_info(pair.WATCH),app_info(pair.PHONE)).returncode,0)
        self.assertNotEqual(self.cli("installed",env("signed_host_receipt_only"),app_info(pair.PHONE),app_info(pair.WATCH)).returncode,0)

    def test_consumption_is_one_use_and_bound_to_both_devices(self):
        x=env("deploy")
        m=manifest("deploy")
        grant=m["deployment_constraints"]["performance_pair_qualification"]
        with tempfile.TemporaryDirectory() as root:
            home=Path(root)
            directory=pair.slot(home,grant["run_id"],True)
            archive=directory/"signed-pair.zip"
            with ZipFile(archive,"w") as z:
                z.writestr("DJConnect.app/Info.plist", b"fixture phone")
                z.writestr("DJConnect.app/Watch/DJConnect.app/Info.plist", b"fixture watch")
            archive.chmod(0o600)
            proof={k:"c"*64 for k in pair.EXE}
            now=pair.now_ms()
            seal=dict(kind=pair.HOSTED_ARTIFACT, source_sha=pair.SOURCE, workflow_sha=WORKFLOW_SHA,
                      run_id=grant["run_id"],run_attempt="1",asset_id=pair.ASSET,asset_sha256=pair.DIGEST,
                      manifest_sha256=grant["manifest_sha256"],archive_bytes=archive.stat().st_size,
                      signed_archive_sha256=pair.sha(archive.read_bytes()),signed_trees=proof,
                      issued_ms=now,expires_ms=now+pair.DAY_MS)
            hosted=pair.canonical(seal)+b"\n"
            grant["receipt_sha256"]=pair.sha(hosted)
            pair.put(directory/"seal.json",pair.canonical({"public":seal,"paired_device_binding_sha256":pair.binding(x)})+b"\n")
            evidence=home/"evidence"
            evidence.mkdir()
            for f in ("run.json","jobs.json","artifact.json","seal.zip"):
                (evidence/f).write_text("{}")
            def fake_extract(command, **_):
                self.assertEqual(command[:4],["/usr/bin/ditto","-x","-k","--norsrc"])
            data=pair.canonical(m)
            with patch.object(pair,"hosted_receipt",return_value=hosted), patch.object(pair,"signed_pair",return_value=proof), patch.object(pair.subprocess,"run",side_effect=fake_extract):
                with self.assertRaises(ValueError):
                    pair.prepare_install(data,evidence,home/"wrong-pair",x|{"WATCH_UDID":"d"*20},home)
                self.assertFalse((directory/"install.claim").exists())
                pair.prepare_install(data,evidence,home/"approved",x,home)
                self.assertEqual(pair.read_json((directory/"install.claim").read_bytes())["run_id"],"100")
                with self.assertRaises(ValueError):
                    pair.prepare_install(data,evidence,home/"replay",x,home)

    def test_hosted_seal_checks_workflow_commit_not_app_commit(self):
        raw=b"fixture redacted seal\n"
        output=io.BytesIO()
        with ZipFile(output,"w") as archive:
            archive.writestr("performance-pair-seal.json",raw)
        zip_bytes=output.getvalue()
        grant={"run_id":"99","artifact_id":"55","receipt_sha256":hashlib.sha256(raw).hexdigest()}
        run=dict(id=99,run_attempt=1,head_sha=WORKFLOW_SHA,head_branch="main",event="workflow_dispatch",
                 path=pair.WORKFLOW,head_repository={"id":1264041589},status="completed",conclusion="success")
        jobs={"jobs":[dict(run_id=99,run_attempt=1,runner_name="djconnect-apple-macos-macmini",conclusion="success",
                           steps=[dict(name="Publish redacted performance seal",conclusion="success")])]}
        artifact=dict(id=55,name=pair.HOSTED_ARTIFACT,expired=False,workflow_run={"id":99,"head_sha":WORKFLOW_SHA},
                      digest="sha256:"+hashlib.sha256(zip_bytes).hexdigest())
        self.assertEqual(pair.hosted_receipt(grant,WORKFLOW_SHA,run,jobs,artifact,zip_bytes),raw)
        for obj,key,value in [(run,"head_sha",pair.SOURCE),(run,"run_attempt",2),(run,"conclusion","failure"),
                             (jobs["jobs"][0],"runner_name","other"),(artifact,"expired",True)]:
            old=obj[key]
            obj[key]=value
            with self.subTest(key=key), self.assertRaises(ValueError):
                pair.hosted_receipt(grant,WORKFLOW_SHA,run,jobs,artifact,zip_bytes)
            obj[key]=old
