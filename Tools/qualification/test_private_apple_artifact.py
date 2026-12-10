import hashlib
import io
import json
import os
import re
import subprocess
import tempfile
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
from private_apple_artifact import (MAC_MINI_40589_ARCHIVE, MAC_MINI_40589_MANIFEST,
                                    MAC_MINI_40589_SOURCE, download, verified_asset, verify_binding)


class PrivateAppleArtifactTests(unittest.TestCase):
    def fixture(self, device):
        archive = f"{device} fixture".encode()
        digest = hashlib.sha256(archive).hexdigest()
        binding = {
            "target": "apple_private_device",
            "target_device": device,
            "github_repository_id": 123,
            "github_release_asset_id": 456,
            "artifact_id": "456",
            "artifact_sha256": digest,
            "signing": "local_developer_provisioning_required",
        }
        if device not in {"ipad", "ipad-mini"}:
            binding["paired_watch_validation"] = "required" if device == "iphone" else "disabled"
        return {
            "manifest": {
                "manifest_id": "fixture",
                "status": "APPROVED_DEPLOYMENT_DISPATCH_PENDING",
                "approval": {"state": "APPROVED"},
                "release_profile": "INTERNAL_RELEASE",
                "repositories": [{"repository": "pcvantol/djconnect-app", "source_sha": "a" * 40}],
                "artifact_bindings": [binding],
            },
            "manifest_id": "fixture",
            "source_sha": "a" * 40,
            "source_repository": "pcvantol/djconnect-app",
            "device": device,
            "repository_id": 123,
            "asset_id": 456,
            "checksum": digest,
            "repository": {"id": 123, "private": True},
            "asset": {"id": 456, "state": "uploaded", "digest": f"sha256:{digest}"},
            "archive": io.BytesIO(archive),
        }

    def mini_40589(self, operation):
        v = self.fixture("macmini")
        src = "djconnect-music-dj/djconnect-app"
        v.update(source_repository=src, source_sha=MAC_MINI_40589_SOURCE,
                 manifest_id=MAC_MINI_40589_MANIFEST, checksum=MAC_MINI_40589_ARCHIVE,
                 operation=operation)
        v["manifest"].update(manifest_id=MAC_MINI_40589_MANIFEST, platform_version="4.1",
            repositories=[{"repository":src, "source_sha":MAC_MINI_40589_SOURCE,
                           "version":"4.1.21", "build_number":"40589"}],
            deployment_constraints={"dispatch_now":["macmini"] if operation=="deploy" else [],
                                    "signing_receipt_only":["macmini"] if operation=="signed_host_receipt_only" else [],
                                    "macmini_action":operation, "watch_action":"none"})
        v["manifest"]["artifact_bindings"][0]["artifact_sha256"] = MAC_MINI_40589_ARCHIVE
        return {key: value for key,value in v.items() if key not in {"repository","asset","archive"}}

    def test_40589_mac_mini_immutable_and_required_operation_is_exclusive(self):
        for operation, wrong in (("deploy","signed_host_receipt_only"),("signed_host_receipt_only","deploy")):
            fixture = self.mini_40589(operation)
            verify_binding(**fixture)
            with self.assertRaises(ValueError):
                verify_binding(**(fixture | {"operation":wrong}))
            for key, value in (("source_sha","a"*40),("checksum","b"*64),("asset_id",457)):
                with self.assertRaises(ValueError):
                    verify_binding(**(fixture | {key:value}))
            for device in ("macbook","iphone","ipad-mini"):
                with self.assertRaises(ValueError):
                    cross = self.mini_40589(operation)
                    cross["manifest"]["artifact_bindings"][0]["target_device"] = device
                    verify_binding(**(cross | {"device":device}))
            fixture["manifest"]["artifact_bindings"].append(dict(fixture["manifest"]["artifact_bindings"][0]))
            with self.assertRaises(ValueError):
                verify_binding(**fixture)

    def test_40589_mac_mini_rejects_mixed_authority_and_wrong_build(self):
        for change in ({"watch_action":"install"},{"dispatch_now":["macmini","macbook"]},
                       {"signing_receipt_only":["macmini"]},{"macmini_action":"signed_host_receipt_only"}):
            fixture = self.mini_40589("deploy")
            fixture["manifest"]["deployment_constraints"].update(change)
            with self.assertRaises(ValueError):
                verify_binding(**fixture)
        for key, value in (("build_number","40590"),("version","4.1.22")):
            fixture = self.mini_40589("deploy")
            fixture["manifest"]["repositories"][0][key] = value
            with self.assertRaises(ValueError):
                verify_binding(**fixture)

    def performance_40590(self, device):
        approval = {
            "ipad-mini": (862721958, "94eeef8f319af54941822cb767acdaf3e5aa0d843954b10bc0a0d198babde143"),
            "macmini": (862721964, "06a6b42409d6db4ef115b62c0db5e73d9ecd7f604fabd563d52555d47b044f4f"),
        }
        manifest_id = "release-apple-internal-4.1.22-40590-performance-ipad-mini-mac-mini"
        source_repository = "djconnect-music-dj/djconnect-app"
        source_sha = "cb2073fbc665534323c3835ae778d132acd74adc"
        repository_id = 1444773078
        asset_id, checksum = approval[device]
        return dict(manifest_id=manifest_id, source_repository=source_repository, source_sha=source_sha,
                    device=device, repository_id=repository_id, asset_id=asset_id, checksum=checksum,
                    manifest={
                        "manifest_id": manifest_id,
                        "status": "APPROVED_DEPLOYMENT_DISPATCH_PENDING",
                        "approval": {"state": "APPROVED"},
                        "platform_version": "4.1",
                        "release_version": "4.1.22",
                        "release_profile": "INTERNAL_RELEASE",
                        "repositories": [{"repository": source_repository, "source_sha": source_sha,
                                          "version": "4.1.22", "build_number": "40590"}],
                        "deployment_constraints": {"dispatch_now": ["ipad-mini", "macmini"],
                                                   "signing_receipt_only": [], "watch_action": "none",
                                                   "macmini_action": "deploy"},
                        "artifact_bindings": [
                            {"target": "apple_private_device", "target_device": target,
                             "signing": "local_developer_provisioning_required",
                             "github_repository_id": repository_id, "github_release_asset_id": asset,
                             "artifact_id": str(asset), "artifact_sha256": digest,
                             **({"paired_watch_validation": "disabled"} if target == "macmini" else {})}
                            for target, (asset, digest) in approval.items()
                        ],
                    })

    def test_40590_performance_deploy_accepts_both_exact_private_bindings(self):
        for device in ("ipad-mini", "macmini"):
            with self.subTest(device=device):
                fixture = self.performance_40590(device)
                verify_binding(**fixture)
                fixture["manifest"]["artifact_bindings"].reverse()
                verify_binding(**fixture)

    def test_40590_performance_rejects_bad_release_source_and_actions(self):
        for field, value in (("device", "iphone"), ("device", "ipad"), ("device", "macbook"),
                             ("device", "watch"), ("operation", "signed_host_receipt_only"),
                             ("operation", "watch_install"), ("repository_id", 1),
                             ("source_repository", "pcvantol/djconnect-app"),
                             ("source_sha", "b" * 40), ("asset_id", 862721964),
                             ("checksum", "6" * 64)):
            with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                verify_binding(**(self.performance_40590("ipad-mini") | {field: value}))
        for mapping, field, value in (
            ("manifest", "platform_version", "4.0"), ("manifest", "release_version", "4.1.23"),
            ("manifest", "release_profile", "PUBLIC_RELEASE"),
            ("source", "version", "4.1.21"), ("source", "build_number", "40591"),
            ("constraints", "dispatch_now", ["ipad-mini"]),
            ("constraints", "dispatch_now", ["ipad-mini", "ipad-mini"]),
            ("constraints", "dispatch_now", ["ipad-mini", "macmini", "iphone"]),
            ("constraints", "signing_receipt_only", ["macmini"]),
            ("constraints", "watch_action", "install"),
            ("constraints", "macmini_action", "signed_host_receipt_only"),
            ("constraints", "unexpected_action", "deploy"),
        ):
            fixture = self.performance_40590("ipad-mini")
            manifest = fixture["manifest"]
            where = {"manifest": manifest, "source": manifest["repositories"][0],
                     "constraints": manifest["deployment_constraints"]}[mapping]
            where[field] = value
            with self.subTest(mapping=mapping, field=field, value=value), self.assertRaises(ValueError):
                verify_binding(**fixture)

    def test_40590_performance_requires_valid_nonselected_binding_too(self):
        for field, value in (
            ("target", "apple_watch_device"), ("target_device", "ipad-mini"),
            ("github_repository_id", 123), ("github_release_asset_id", 862721958),
            ("artifact_id", "862721958"), ("artifact_sha256", "9" * 64),
            ("signing", "other"), ("paired_watch_validation", "required"),
        ):
            fixture = self.performance_40590("ipad-mini")
            fixture["manifest"]["artifact_bindings"][1][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                verify_binding(**fixture)
        for extra in ("row", "source", "watch"):
            fixture = self.performance_40590("macmini")
            manifest = fixture["manifest"]
            if extra == "row":
                manifest["artifact_bindings"].append({"target": "not-apple-private-device"})
            elif extra == "source":
                manifest["repositories"].append({"repository": "other/repo", "source_sha": "a" * 40})
            else:
                manifest["artifact_bindings"][0]["paired_watch_validation"] = None
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                verify_binding(**fixture)

    def push_40587_fixture(self, device):
        fixture = self.fixture(device)
        repo = "djconnect-music-dj/djconnect-app"
        identity = "release-apple-internal-4.1.19-40587-push-devices"
        fixture["source_repository"] = repo
        fixture["manifest_id"] = identity
        fixture["manifest"].update(
            manifest_id=identity,
            repositories=[{"repository": repo, "source_sha": fixture["source_sha"],
                           "version": "4.1.19", "build_number": "40587"}],
            deployment_constraints={"dispatch_now": [device]},
        )
        return fixture

    def test_40587_requires_approved_source_and_separately_bound_device_artifact(self):
        for device in ("macmini", "macbook", "iphone", "ipad", "ipad-mini"):
            with self.subTest(device=device):
                self.assertEqual(verified_asset(**self.push_40587_fixture(device)), 456)

        for field, value in (("device", "macmini"), ("source_sha", "b" * 40), ("asset_id", 457),
                             ("checksum", "0" * 64), ("archive", io.BytesIO(b"wrong bytes"))):
            with self.subTest(field=field), self.assertRaises(ValueError):
                verified_asset(**(self.push_40587_fixture("macbook") | {field: value}))

        for key, wrong in (("version", "4.1.18"), ("build_number", "40586")):
            fixture = self.push_40587_fixture("macbook")
            fixture["manifest"]["repositories"][0][key] = wrong
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, "4.1.19/40587"):
                verified_asset(**fixture)

        fixture = self.push_40587_fixture("macbook")
        fixture["manifest"]["repositories"].append(dict(fixture["manifest"]["repositories"][0]))
        with self.assertRaisesRegex(ValueError, "unique approved"):
            verified_asset(**fixture)

    def test_40587_fails_closed_for_wrong_operation_and_paired_watch_role(self):
        fixture = self.push_40587_fixture("iphone")
        fixture["manifest"]["deployment_constraints"]["dispatch_now"] = ["macmini"]
        with self.assertRaisesRegex(ValueError, "does not approve dispatch"):
            verified_asset(**fixture)
        with self.assertRaisesRegex(ValueError, "does not approve signing evidence"):
            verified_asset(**(fixture | {"operation": "signed_host_receipt_only"}))
        fixture["manifest"]["deployment_constraints"]["signing_receipt_only"] = ["iphone"]
        self.assertEqual(verified_asset(**(fixture | {"operation": "signed_host_receipt_only"})), 456)

        fixture = self.push_40587_fixture("iphone")
        fixture["manifest"]["artifact_bindings"][0]["paired_watch_validation"] = "disabled"
        with self.assertRaisesRegex(ValueError, "Watch validation"):
            verified_asset(**fixture)

    def test_40587_protected_relay_and_smoke_recognize_only_exact_main_manifest(self):
        manifest_id = "release-apple-internal-4.1.19-40587-push-devices"
        filename = "PLATFORM_4_1_APPLE_40587_PUSH_DEVICES_OPERATIONAL_MANIFEST.json"
        workflows = Path(__file__).resolve().parents[2] / ".github" / "workflows"
        targets = {
            "apple-secure-distribution-relay.yml": ("macmini", "macbook"),
            "apple-post-deployment-smoke.yml": ("macmini", "macbook"),
            "apple-iphone-secure-distribution-relay.yml": ("iphone",),
            "apple-iphone-post-deployment-smoke.yml": ("iphone",),
            "apple-ipad-secure-distribution-relay.yml": ("ipad", "ipad-mini"),
            "apple-ipad-post-deployment-smoke.yml": ("ipad", "ipad-mini"),
        }
        for workflow, devices in targets.items():
            body = (workflows / workflow).read_text()
            selector = re.search(r'^          case "\$MANIFEST_ID" in\n.*?^          esac$', body, re.M | re.S)
            self.assertIsNotNone(selector)
            script = "set -eu\n" + selector.group() + '\nprintf "%s\n" "$manifest_file" "$manifest_version"'
            env = dict(os.environ, GITHUB_REF="refs/heads/main", MANIFEST_ID=manifest_id,
                       watch_validation="required", OPERATION="deploy")
            for device in devices:
                with self.subTest(workflow=workflow, device=device):
                    match = subprocess.run(["bash", "-c", script], env=env | {"TARGET_DEVICE": device},
                                           capture_output=True, text=True, check=True)
                    self.assertEqual(match.stdout.splitlines(), [filename, "4.1.19"])
            for edit in ({"GITHUB_REF": "refs/heads/unapproved"}, {"MANIFEST_ID": manifest_id + "-unknown"}):
                result = subprocess.run(["bash", "-c", script], env=env | {"TARGET_DEVICE": devices[0]} | edit,
                                        capture_output=True)
                self.assertNotEqual(result.returncode, 0)
            if workflow == "apple-iphone-post-deployment-smoke.yml":
                result = subprocess.run(["bash", "-c", script], env=env | {"watch_validation": "disabled"},
                                        capture_output=True)
                self.assertNotEqual(result.returncode, 0)
            elif not workflow.startswith("apple-iphone"):
                result = subprocess.run(["bash", "-c", script], env=env | {"TARGET_DEVICE": "iphone"},
                                        capture_output=True)
                self.assertNotEqual(result.returncode, 0)
            if workflow in ("apple-secure-distribution-relay.yml", "apple-post-deployment-smoke.yml"):
                guard = next(line.strip() for line in body.splitlines() if
                             '{ [ "$MANIFEST_ID" != ' + manifest_id in line)
                scope = guard + ' printf mini; fi'
                for device, expected in (("macmini", "mini"), ("macbook", "")):
                    result = subprocess.run(["bash", "-c", scope], env=env | {"TARGET_DEVICE": device},
                                            capture_output=True, check=True, text=True)
                    self.assertEqual(result.stdout, expected)

    def test_routes_accept_only_verified_bytes(self):
        for device in ("macbook", "iphone", "ipad", "ipad-mini"):
            with self.subTest(device=device):
                self.assertEqual(verified_asset(**self.fixture(device)), 456)

    def test_ipad_and_ipad_mini_bindings_cannot_be_interchanged(self):
        for device, wrong_target in [("ipad", "ipad-mini"), ("ipad-mini", "ipad")]:
            fixture = self.fixture(device)
            with self.subTest(device=device), self.assertRaisesRegex(ValueError, "requested device"):
                verified_asset(**(fixture | {"device": wrong_target}))

    def test_signing_only_binding_cannot_authorize_installation(self):
        for device, other in (("ipad-mini", "ipad"), ("macmini", "macbook")):
            with self.subTest(device=device):
                fixture = self.fixture(device)
                signing = fixture | {"operation": "signed_host_receipt_only"}
                with self.assertRaisesRegex(ValueError, "signing evidence"):
                    verified_asset(**signing)
                constraints = fixture["manifest"]["deployment_constraints"] = {"signing_receipt_only": [other]}
                with self.assertRaisesRegex(ValueError, "signing evidence"):
                    verified_asset(**signing)
                constraints["signing_receipt_only"] = [device]
                with self.assertRaisesRegex(ValueError, "installing"):
                    verified_asset(**fixture)
                self.assertEqual(verified_asset(**signing), 456)
                constraints["dispatch_now"] = [device]
                fixture["archive"].seek(0)
                self.assertEqual(verified_asset(**fixture), 456)

    def test_standalone_iphone_requires_exact_manifest_and_watch_scope(self):
        for manifest_id in (
            "release-apple-internal-4.1.0-40546-iphone-only",
            "release-apple-internal-4.1.0-40555-iphone-ipads",
            "release-apple-internal-4.1.0-40558-iphone-only",
            "release-apple-internal-4.1.0-40559-iphone-only",
            "release-apple-internal-4.1.0-40560-iphone-only",
            "release-apple-internal-4.1.0-40566-iphone-only",
            "release-apple-internal-4.1.2-40570-iphone-only",
            "release-apple-internal-4.1.4-40572-iphone-only",
        ):
            with self.subTest(manifest_id=manifest_id):
                fixture = self.fixture("iphone")
                manifest = fixture["manifest"]
                binding = manifest["artifact_bindings"][0]
                binding["paired_watch_validation"] = "disabled"
                with self.assertRaisesRegex(ValueError, "Watch validation"):
                    verified_asset(**fixture)
                manifest["manifest_id"] = fixture["manifest_id"] = manifest_id
                with self.assertRaisesRegex(ValueError, "Standalone iPhone"):
                    verified_asset(**fixture)
                manifest["deployment_constraints"] = {"iphone_only_route": "APPROVED"}
                self.assertEqual(verified_asset(**fixture), 456)
                binding["paired_watch_validation"] = "required"
                with self.assertRaisesRegex(ValueError, "Watch validation"):
                    verified_asset(**fixture)

    def test_40547_iphone_requires_paired_watch(self):
        fixture = self.fixture("iphone")
        manifest = fixture["manifest"]
        manifest["manifest_id"] = fixture["manifest_id"] = "release-apple-internal-4.1.0-40547-private-devices"
        self.assertEqual(verified_asset(**fixture), 456)
        manifest["artifact_bindings"][0]["paired_watch_validation"] = "disabled"
        with self.assertRaisesRegex(ValueError, "Watch validation"):
            verified_asset(**fixture)

    def test_source_owner_must_match_manifest_and_allowlist(self):
        fixture = self.fixture("ipad")
        fixture["source_repository"] = "djconnect-music-dj/djconnect-app"
        with self.assertRaises(ValueError):
            verified_asset(**fixture)
        fixture["manifest"]["repositories"][0]["repository"] = fixture["source_repository"]
        self.assertEqual(verified_asset(**fixture), 456)
        fixture["source_repository"] = "other/djconnect-app"
        fixture["manifest"]["repositories"][0]["repository"] = fixture["source_repository"]
        with self.assertRaises(ValueError):
            verified_asset(**fixture)

    def test_rejects_wrong_repository_asset_and_bytes(self):
        for field, value in (
            ("repository", {"id": 123, "private": False}),
            ("repository_id", 124),
            ("asset_id", 457),
            ("checksum", "0" * 64),
            ("asset", {"id": 999, "state": "uploaded"}),
            ("source_sha", "b" * 40),
            ("archive", io.BytesIO(b"tampered")),
        ):
            with self.subTest(field=field), self.assertRaises(ValueError):
                verified_asset(**(self.fixture("iphone") | {field: value}))

    def test_rejects_wrong_approval_route_and_reused_asset(self):
        for case in ("approval", "watch", "reused", "duplicate_route"):
            fixture = self.fixture("ipad")
            manifest = fixture["manifest"]
            binding = manifest["artifact_bindings"][0]
            if case == "approval":
                manifest["approval"]["state"] = "PENDING"
            elif case == "watch":
                binding["paired_watch_validation"] = "disabled"
            elif case == "reused":
                manifest["artifact_bindings"].append(binding | {"target_device": "iphone"})
            else:
                manifest["artifact_bindings"].append(binding | {"github_release_asset_id": 457})
            with self.subTest(case=case), self.assertRaises(ValueError):
                verified_asset(**fixture)


    def test_missing_credential_stops_before_api_access(self):
        with patch.dict(os.environ, {}, clear=True), patch("subprocess.check_output") as api:
            with self.assertRaisesRegex(ValueError, "read credential"):
                download("unused.json", "ipad")
            api.assert_not_called()

    def test_wrong_source_repository_id_stops_before_api_access(self):
        env = {"DJCONNECT_ARTIFACT_READ_TOKEN": "fixture-token", "GITHUB_REPOSITORY_ID": "1"}
        with patch.dict(os.environ, env, clear=True), patch("subprocess.check_output") as api:
            with self.assertRaisesRegex(ValueError, "source repository ID"):
                download("unused.json", "ipad")
            api.assert_not_called()

    def test_download_uses_fixed_locator_and_rejects_tampering(self):
        fixture = self.fixture("ipad")
        env = {
            "DJCONNECT_ARTIFACT_READ_TOKEN": "fixture-token",
            "ARTIFACT_REPOSITORY_ID": "123",
            "ARTIFACT_ID": "456",
            "ARTIFACT_SHA256": fixture["checksum"],
            "MANIFEST_ID": fixture["manifest_id"],
            "CANDIDATE_SHA": fixture["source_sha"],
            "GITHUB_REPOSITORY": fixture["source_repository"],
            "GITHUB_REPOSITORY_ID": "1264041589",
        }
        with tempfile.TemporaryDirectory() as root:
            manifest = Path(root) / "manifest.json"
            manifest.write_text(json.dumps(fixture["manifest"]))
            original = Path.cwd()
            try:
                os.chdir(root)
                for payload in (b"tampered", fixture["archive"].getvalue()):
                    with patch.dict(os.environ, env, clear=True), patch(
                        "subprocess.check_output",
                        side_effect=[json.dumps(fixture["repository"]), json.dumps(fixture["asset"])],
                    ) as metadata_api, patch("subprocess.run") as api:
                        api.side_effect = lambda *args, **kwargs: kwargs["stdout"].write(payload)
                        if payload == b"tampered":
                            with self.assertRaisesRegex(ValueError, "Downloaded bytes"):
                                download(manifest, "ipad")
                            self.assertFalse(Path("artifact.zip").exists())
                        else:
                            download(manifest, "ipad")
                            self.assertEqual(Path("artifact.zip").read_bytes(), payload)
                        self.assertEqual(metadata_api.call_args_list[0].args[0][-1], "repositories/123")
                        self.assertEqual(metadata_api.call_args_list[1].args[0][-1], "repositories/123/releases/assets/456")
                        self.assertEqual(api.call_args.args[0][-3:], [
                            "repositories/123/releases/assets/456",
                            "-H", "Accept: application/octet-stream",
                        ])
            finally:
                os.chdir(original)

class Selective40589ArtifactTests(unittest.TestCase):
    fixture = PrivateAppleArtifactTests.fixture

    def selective(self, device):
        from private_apple_artifact import SELECTIVE_40589_MANIFEST

        data = self.fixture(device)
        repo = "djconnect-music-dj/djconnect-app"
        data.update(manifest_id=SELECTIVE_40589_MANIFEST, source_repository=repo)
        targets = ["iphone", "ipad-mini", "macbook"]
        matches = []
        for i, target in enumerate(targets):
            binding = dict(self.fixture(target)["manifest"]["artifact_bindings"][0])
            if target == "iphone":
                binding["paired_watch_validation"] = "disabled"
            if target != device:
                binding.update(github_release_asset_id=500+i, artifact_id=str(500+i))
            matches.append(binding)
        data["manifest"].update(
            manifest_id=SELECTIVE_40589_MANIFEST,
            repositories=[dict(repository=repo,source_sha=data["source_sha"],version="4.1.21",build_number="40589")],
            artifact_bindings=matches,
            deployment_constraints=dict(dispatch_now=[],signing_receipt_only=targets,
                                        watch_action="none",macmini_action="none"),
        )
        return data

    def test_selective_receipts_each_use_their_own_binding(self):
        for device in ["iphone", "ipad-mini", "macbook"]:
            with self.subTest(device=device):
                data = self.selective(device)
                self.assertEqual(verified_asset(**data, operation="signed_host_receipt_only"),456)
                with self.assertRaises(ValueError):
                    verified_asset(**self.selective(device))

    def test_new_standalone_phone_requires_watch_preservation_before_deploy(self):
        data = self.selective("iphone")
        scope = data["manifest"]["deployment_constraints"]
        scope.update(dispatch_now=["iphone"], signing_receipt_only=[])
        with self.assertRaises(ValueError):
            verified_asset(**data)
        scope.update(standalone_iphone_watch_compatibility="VERIFIED_SAME_PAIRED_WATCH_PRESERVED",
                     standalone_iphone_watch_evidence_sha256="b"*64)
        self.assertEqual(verified_asset(**data),456)

    def test_other_or_alias_targets_and_old_build_cannot_use_40589(self):
        for mutation in ["mini", "watch", "ipad-alias", "duplicate", "old-build", "paired"]:
            with self.subTest(mutation=mutation):
                data = self.selective("macbook")
                manifest = data["manifest"]
                scope = manifest["deployment_constraints"]
                scope.update(dispatch_now=["macbook"], signing_receipt_only=[])
                if mutation == "mini":
                    scope["dispatch_now"].append("macmini")
                elif mutation == "watch":
                    scope["watch_action"] = "install"
                elif mutation == "ipad-alias":
                    manifest["artifact_bindings"][1]["target_device"] = "ipad"
                elif mutation == "duplicate":
                    scope["dispatch_now"].append("macbook")
                elif mutation == "old-build":
                    manifest["repositories"][0]["build_number"] = "40588"
                elif mutation == "paired":
                    manifest["artifact_bindings"][0]["paired_watch_validation"] = "required"
                with self.assertRaises(ValueError):
                    verified_asset(**data)
        data = self.selective("macbook")
        data["manifest"]["deployment_constraints"].update(dispatch_now=["macbook"], signing_receipt_only=[])
        self.assertEqual(verified_asset(**data),456)
