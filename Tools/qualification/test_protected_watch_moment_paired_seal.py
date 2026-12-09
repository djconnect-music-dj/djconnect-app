"""Offline storage/attestation and route checks; no device/shell signing or GitHub side effects."""
import hashlib
import io
import json
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile, ZipInfo

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/"release"))
import protected_watch_moment_paired_seal as seal  # noqa: E402
from signed_iphone_host_receipt import InvalidReceipt, canonical, signed_tree_sha256  # noqa: E402
from Tools.qualification import test_protected_watch_moment_relay as relay_fixture  # noqa: E402
from Tools.qualification import test_protected_watch_moment_signing_plan as plan_fixture  # noqa: E402

ROOT=Path(__file__).resolve().parents[2]


class PairedSealTests(unittest.TestCase):
    def fixtures(self):
        env=relay_fixture.ProtectedWatchMomentRelayTests().env()
        env.update(MANIFEST_ID=seal.INSTALL_ID,OPERATION="deploy",GITHUB_RUN_ID="51",
                   IPHONE_UDID="0ab111111111111111",WATCH_UDID="0ab222222222222222",SIGNING_IDENTITY="4"*40)
        unsigned=b"sealed archive sample only"
        receipt=b"sealed receipt sample only"
        # Contract fixture must use the exact same original unsigned asset coordinates.
        qualified=seal.metadata(dict(env,MANIFEST_ID=seal.MANIFEST_ID,OPERATION="signed_host_receipt_only",GITHUB_RUN_ID="31"))
        public=seal.make_seal(qualified,"5"*64,len(unsigned),hashlib.sha256(unsigned).hexdigest(),
                            "6"*64,"7"*64,"8"*64,"4"*40,hashlib.sha256(receipt).hexdigest(),3000)
        blob=canonical(public)+b"\n"
        grant={"qualification_run_id":"31","qualification_run_attempt":"1","qualification_seal_artifact_id":"9",
               "qualification_seal_sha256":hashlib.sha256(blob).hexdigest()}
        manifest,_=plan_fixture.ProtectedWatchMomentPlanTests().fixtures()
        manifest.update(manifest_id=seal.INSTALL_ID,deployment_constraints={"dispatch_now":["iphone"],seal.INSTALL_ROLE:grant})
        return env,manifest,grant,blob,receipt,unsigned

    def facts(self, env, manifest):
        raw=canonical(manifest)
        return seal.install_manifest(raw,hashlib.sha256(raw).hexdigest(),env)[0]

    def test_exact_approved_deploy_manifest_is_separate_and_fenced(self):
        env,m,grant,*_=self.fixtures()
        self.assertEqual(self.facts(env,m)["candidate_sha"],env["CANDIDATE_SHA"])
        for ch,value in [("qualification_run_id","51"),("qualification_seal_sha256","invalid"),
                        ("qualification_seal_artifact_id","01"),("extra","badge")]:
            with self.subTest(ch=ch):
                newer=dict(m,deployment_constraints={"dispatch_now":["iphone"],seal.INSTALL_ROLE:dict(grant,**{ch:value})})
                with self.assertRaises((InvalidReceipt,ValueError)):
                    self.facts(env,newer)
        for override in [{"OPERATION":"signed_host_receipt_only"},{"MANIFEST_ID":seal.MANIFEST_ID},
                         {"RUNNER_NAME":"untrusted"},{"GITHUB_SHA":"f"*40}]:
            with self.assertRaises(InvalidReceipt):
                self.facts(dict(env,**override),m)
        with self.assertRaises(InvalidReceipt):
            self.facts(env,dict(m,deployment_constraints={"dispatch_now":["iphone"],"signing_receipt_only":["iphone"],seal.INSTALL_ROLE:grant}))

    def test_successor_rejects_legacy_and_nearby_manifest_build(self):
        env, m, grant, *_ = self.fixtures()
        successor = dict(env, MANIFEST_ID=seal.SUCCESSOR_INSTALL_ID)
        with self.assertRaises(ValueError):
            self.facts(successor, m)
        versioned = dict(m, manifest_id=seal.SUCCESSOR_INSTALL_ID)
        versioned["repositories"] = [dict(x, version="4.1.22", build_number="40590")
                                    if x["repository"] == seal.REPOSITORY else x for x in m["repositories"]]
        self.assertEqual(self.facts(successor, versioned)["manifest_id"], seal.SUCCESSOR_MANIFEST_ID)
        for build in ("40588", "40589", "40591"):
            wrong = dict(versioned, repositories=[dict(x, build_number=build)
                         if x["repository"] == seal.REPOSITORY else x for x in versioned["repositories"]])
            with self.assertRaises(InvalidReceipt):
                self.facts(successor, wrong)
        with self.assertRaises(InvalidReceipt):
            self.facts(dict(successor, GITHUB_SHA="f"*40), versioned)

    def test_verified_prior_run_artifact_content_and_attestation(self):
        env,m,grant,blob,*_=self.fixtures()
        facts=self.facts(env,m)
        run={"id":31,"run_attempt":1,"head_sha":env["CANDIDATE_SHA"],"head_branch":"main",
             "event":"workflow_dispatch","path":".github/workflows/apple-iphone-secure-distribution-relay.yml",
             "head_repository":{"id":1264041589},"status":"completed","conclusion":"success"}
        job={"run_id":31,"run_attempt":1,"runner_name":"djconnect-apple-macos-macmini","conclusion":"success",
             "steps":[{"name":"Retain redacted sealed Watch pair evidence","conclusion":"success"}]}
        data=io.BytesIO()
        with ZipFile(data,"w") as z:
            z.writestr("ordinary-watch-paired-seal-31-1.json",blob)
        zipped=data.getvalue()
        artifact={"id":9,"name":seal.SEAL_ARTIFACT,"expired":False,"workflow_run":{"id":31,"head_sha":facts["candidate_sha"]},
                  "digest":"sha256:"+hashlib.sha256(zipped).hexdigest()}
        self.assertEqual(seal.prior_seal_output(grant,facts,run,{"jobs":[job]},artifact,zipped),blob)
        for bad in [{"runner_name":"external"},{"steps":[{"name":"Retain redacted sealed Watch pair evidence","conclusion":"skipped"}]},
                    {"run_attempt":2},{"conclusion":"failure"}]:
            with self.assertRaises(InvalidReceipt):
                seal.prior_seal_output(grant,facts,run,{"jobs":[dict(job,**bad)]},artifact,zipped)
        for artifact_error in [{"expired":True},{"id":11},{"name":"native-widget-signed-distribution"},{"digest":"wrong"}]:
            with self.assertRaises(InvalidReceipt):
                seal.prior_seal_output(grant,facts,run,{"jobs":[job]},dict(artifact,**artifact_error),zipped)
        with self.assertRaises(InvalidReceipt):
            seal.prior_seal_output(grant,facts,dict(run,conclusion="failure"),{"jobs":[job]},artifact,zipped)

    def test_private_artifact_required_and_rejects_tamper_expiry_pair_leaf_and_profile_receipt(self):
        env,m,grant,blob,proof,archive=self.fixtures()
        facts=self.facts(env,m)
        with tempfile.TemporaryDirectory() as work:
            home=Path(work)
            with self.assertRaises(FileNotFoundError):
                seal.local_slot(home,"31","1")
            p=seal.local_slot(home,"31","1",True)
            seal.put(p/"seal.json",canonical({"public":json.loads(blob),"paired_device_binding_sha256":seal.binding(env)})+b"\n")
            seal.put(p/"signed-pair.zip",archive)
            seal.put(p/"watch-receipt.json",proof)
            with self.assertRaises(FileExistsError):
                seal.local_slot(home,"31","1",True)
            self.assertEqual(seal.verify_local_seal(p,blob,grant,facts,env,3000)[2],proof)
            for changed in [{"WATCH_UDID":"0ab999999999999999"},{"SIGNING_IDENTITY":"9"*40}]:
                with self.assertRaises(InvalidReceipt):
                    seal.verify_local_seal(p,blob,grant,facts,dict(env,**changed),3000)
            with self.assertRaises(InvalidReceipt):
                seal.verify_local_seal(p,blob,grant,facts,env,seal.DAY_MS+3000)
            with self.assertRaises(InvalidReceipt):
                foreign=canonical(dict(json.loads(blob),watch_profile_sha256="0"*64))+b"\n"
                seal.verify_local_seal(p,foreign,grant,facts,env,3000)
            (p/"watch-receipt.json").write_bytes(proof+b"unexpected")
            with self.assertRaises(InvalidReceipt):
                seal.verify_local_seal(p,blob,grant,facts,env,3000)
            (p/"watch-receipt.json").write_bytes(proof)
            (p/"signed-pair.zip").write_bytes(archive+b"tampered")
            with self.assertRaises(InvalidReceipt):
                seal.verify_local_seal(p,blob,grant,facts,env,3000)

    def test_zip_entry_validation_prevents_traversal_and_write_through_link(self):
        with tempfile.TemporaryDirectory() as work:
            path=Path(work)/"input.zip"
            required=("DJConnect.app/Info.plist","DJConnect.app/Watch/DJConnect.app/Info.plist")
            def make(other=None):
                with ZipFile(path,"w") as z:
                    for part in required:
                        z.writestr(part,b"sample")
                    if other:
                        other(z)
            make()
            seal.check_archive_members(path)
            make(lambda z:z.writestr("DJConnect.app/../escape",b"sample"))
            with self.assertRaises(InvalidReceipt):
                seal.check_archive_members(path)
            def in_link(z):
                link=ZipInfo("DJConnect.app/Linked")
                link.create_system=3
                link.external_attr=(stat.S_IFLNK|0o777)<<16
                z.writestr(link,"Watch")
                z.writestr("DJConnect.app/Linked/escape",b"sample")
            make(in_link)
            with self.assertRaises(InvalidReceipt):
                seal.check_archive_members(path)

    @unittest.skipUnless(sys.platform=="darwin","requires local ditto only, no Apple SDK/signing")
    def test_ditto_roundtrip_preserves_stable_pair_tree(self):
        with tempfile.TemporaryDirectory() as work:
            root=Path(work)
            source=root/"DJConnect.app"
            watch=source/"Watch/DJConnect.app"
            out=root/"verify"
            watch.mkdir(parents=True)
            out.mkdir()
            (source/"Info.plist").write_bytes(b"sample phone")
            (watch/"Info.plist").write_bytes(b"sample watch")
            (watch/"Link").symlink_to("Info.plist")
            z=root/"sample.zip"
            subprocess.run(["/usr/bin/ditto","-c","-k","--norsrc","--keepParent",source,z],check=True)
            seal.check_archive_members(z)
            subprocess.run(["/usr/bin/ditto","-x","-k","--norsrc",z,out],check=True)
            self.assertEqual(signed_tree_sha256(source),signed_tree_sha256(out/source.name))

    @unittest.skipUnless(sys.platform=="darwin","requires local ditto only, no Apple SDK/signing")
    def test_verified_pair_is_claimed_once_before_any_device_command(self):
        env,manifest,grant,blob,receipt,_=self.fixtures()
        with tempfile.TemporaryDirectory() as work:
            root=Path(work)
            fixture=root/"fixture/DJConnect.app"
            watch=fixture/"Watch/DJConnect.app"
            watch.mkdir(parents=True)
            (fixture/"Info.plist").write_bytes(b"fixture phone")
            (watch/"Info.plist").write_bytes(b"fixture watch")
            qfacts=seal.metadata(dict(env,MANIFEST_ID=seal.MANIFEST_ID,
                                      OPERATION="signed_host_receipt_only",GITHUB_RUN_ID="31"))
            p=seal.local_slot(root,"31","1",True)
            z=p/"signed-pair.zip"
            subprocess.run(["/usr/bin/ditto","-c","-k","--norsrc","--keepParent",fixture,z],check=True)
            z.chmod(0o600)
            stable=(signed_tree_sha256(fixture),signed_tree_sha256(watch))
            fresh=seal.make_seal(qfacts,"5"*64,z.stat().st_size,hashlib.sha256(z.read_bytes()).hexdigest(),
                                 *stable,"8"*64,"4"*40,hashlib.sha256(receipt).hexdigest(),3000)
            blob=canonical(fresh)+b"\n"
            grant["qualification_seal_sha256"]=hashlib.sha256(blob).hexdigest()
            seal.put(p/"seal.json",canonical({"public":fresh,"paired_device_binding_sha256":seal.binding(env)})+b"\n")
            seal.put(p/"watch-receipt.json",receipt)
            source=root/"manifest.json"
            source.write_bytes(canonical(manifest))
            env["WATCH_CORE_MANIFEST_SHA256"]=hashlib.sha256(source.read_bytes()).hexdigest()
            for f in ("run.json","jobs.json","artifact.json","seal.zip"):
                (root/f).write_bytes(b"{}")
            with patch.object(seal,"now_ms",return_value=3000),patch.object(seal,"prior_seal_output",return_value=blob), \
                    patch.object(seal,"verify_signed_pair",return_value=stable) as verify:
                output=root/"approved"
                seal.prepare_install(source,root,output,env,root)
                self.assertEqual(signed_tree_sha256(output/"DJConnect.app"),stable[0])
                self.assertEqual(bytes((p/"install.claim").read_bytes()),canonical({
                    "version":1,"deploy_run_id":"51","deploy_run_attempt":"1",
                    "seal_sha256":grant["qualification_seal_sha256"]})+b"\n")
                with self.assertRaisesRegex(seal.InstallStageFailure,r"\(stage: claim\)$"):
                    seal.prepare_install(source,root,root/"late",env,root)
                verify.assert_called_once()

    def test_install_stage_codes_never_echo_failure_details(self):
        marker="PRIVATE input path or credential"
        for stage, failure in (
            ("manifest", KeyError(marker)),
            ("hosted-evidence", ValueError(marker)),
            ("local-binding-archive", FileNotFoundError(marker)),
            ("snapshot", OSError(marker)),
            ("extract", subprocess.CalledProcessError(1,[marker],stderr=marker)),
            ("apple-trust-signed-match", InvalidReceipt(marker)),
            ("claim", FileExistsError(marker)),
            (marker, ValueError(marker)),
        ):
            with self.subTest(stage=stage):
                expected=stage if stage in seal._INSTALL_STAGES else "unknown"
                with self.assertRaises(InvalidReceipt) as caught:
                    with seal.install_stage(stage):
                        raise failure
                self.assertEqual(str(caught.exception),f"Protected paired Watch seal unavailable (stage: {expected})")
                self.assertTrue(caught.exception.__suppress_context__)
                self.assertNotIn(marker,str(caught.exception))

    def test_prepare_install_routes_local_failure_to_redacted_code(self):
        env,manifest,_,blob,_,_=self.fixtures()
        with tempfile.TemporaryDirectory() as work:
            root=Path(work)
            source=root/"manifest.json"
            source.write_bytes(canonical(manifest))
            env["WATCH_CORE_MANIFEST_SHA256"]=hashlib.sha256(source.read_bytes()).hexdigest()
            for f in ("run.json","jobs.json","artifact.json","seal.zip"):
                (root/f).write_bytes(b"{}")
            output=root/"approved"
            with patch.object(seal,"prior_seal_output",return_value=blob), \
                    patch.object(seal,"local_slot",side_effect=FileNotFoundError("PRIVATE slot path")), \
                    patch.object(seal,"verify_signed_pair") as verify, patch.object(seal,"put") as put:
                with self.assertRaisesRegex(seal.InstallStageFailure,r"\(stage: local-binding-archive\)$"):
                    seal.prepare_install(source,root,output,env,root)
                self.assertFalse(output.exists())
                verify.assert_not_called()
                put.assert_not_called()

    def test_deploy_step_never_resigns_and_smoke_checks_both_exact_builds(self):
        relay=(ROOT/".github/workflows/apple-iphone-secure-distribution-relay.yml").read_text()
        i=relay.index("      - id: sealed_install")
        j=relay.index("      - name: Publish redacted iPhone deployment evidence",i)
        step=relay[i:j]
        self.assertIn("inputs.operation == 'deploy'",step)
        self.assertNotIn("resign",step)
        self.assertNotIn("codesign",step)
        self.assertLess(step.index("prepare-install"),step.index('install app --device "$IPHONE_UDID"'))
        self.assertLess(step.index("prepare-install"),step.index('install app --device "$WATCH_UDID"'))
        self.assertNotIn("signed-pair.zip",relay.split("Retain redacted sealed Watch pair evidence")[-1])
        smoke=(ROOT/".github/workflows/apple-iphone-post-deployment-smoke.yml").read_text()
        self.assertIn(seal.INSTALL_ID,smoke)
        self.assertIn("evidence_scope:\"installation_and_build_readback_only\"",smoke)
        self.assertIn("Install only the previously sealed protected iPhone and Watch",smoke)
        self.assertEqual(smoke.count('(.bundleVersion | tostring) == "40588")'),2)
        self.assertEqual(smoke.count('(.bundleVersion | tostring) == "40590")'),2)
        self.assertIn(seal.SUCCESSOR_INSTALL_ID, smoke)
        self.assertIn(seal.SUCCESSOR_INSTALL_ID, step)
        self.assertIn('.bundleIdentifier == "dev.djconnect.ios" and .version == "4.1.20"',smoke)
        self.assertIn('.bundleIdentifier == "dev.djconnect.ios.watch" and .version == "4.1.20"',smoke)


if __name__=="__main__":
    unittest.main()
