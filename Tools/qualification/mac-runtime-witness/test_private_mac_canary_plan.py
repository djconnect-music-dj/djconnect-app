import copy
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "release"))
import private_mac_canary_plan as plan


class PrivateMacCanaryPlan(unittest.TestCase):
    def setUp(self):
        self.target = {"target_device": "macmini", "ha_environment": "ha-dev", "ha_install_id": "fixture-ha"}
        self.broker = {"role": plan.ROLE, "team_id": "ZEML4LPXH4", "architecture": "arm64", "distribution": "development",
                       "group": "group.dev.djconnect", "leaf_sha1": "b" * 40, "cdhash": "c" * 40, "signed_executable_sha256": "f" * 64}
        self.run = {"workflow_ref": plan.WORKFLOW_REF, "workflow_sha": "1" * 40, "environment": plan.ENVIRONMENT,
                    "repository_id": plan.REPOSITORY_ID, "ref": "refs/heads/main", "run_id": "20002", "run_attempt": "1",
                    "runner_environment": "self-hosted", "event_name": "workflow_dispatch", "check_run_id": "312",
                    "approved_host_binding": "8" * 64}
        self.catalog = {"repository": plan.REPOSITORY, "conclusion": "success", "run_id": "20001", "run_attempt": "1",
                        "target_device": "macmini", "candidate_sha": "5" * 40, "signed_build": "40588",
                        "distribution_receipt_sha256": "a" * 64, "core_manifest_sha256": "d" * 64,
                        "signed_executable_sha256": "e" * 64, "installed_cdhash": "2" * 40}
        self.approval = {"mode": "macmini-ha-dev-protected-canary-v1", **self.target, "architecture": "arm64",
                         "apns_environment": "sandbox", "attestation_profile": plan.PROFILE, "broker_scope": dict(self.run),
                         "catalog_run_id": self.catalog["run_id"], "catalog_run_attempt": self.catalog["run_attempt"],
                         **{k: self.catalog[k] for k in ("candidate_sha", "signed_build", "distribution_receipt_sha256",
                              "core_manifest_sha256", "signed_executable_sha256", "installed_cdhash")},
                         "witness_key_thumbprint_sha256": "e" * 64, "pair_binding": "d" * 64, "core_key_thumbprint": "c" * 64,
                         "approval_id": "approval-exact", "credential_id": "credential-exact", "operation_id": "exact-first",
                         "pairing_generation": "fixture-pair", "starts_at_ms": 1000, "expires_at_ms": 2000}

    def test_static_pin_precedes_and_does_not_name_future_authority(self):
        pin = plan.sealed_pin_plan(self.target, self.broker)
        self.assertEqual(set(pin[plan.MARKER]), {"version", "scope", "installationSHA256",
                         "brokerCertificateSHA1", "brokerCDHash"})
        self.assertNotIn("fixture-ha", repr(pin))
        scope = plan.live_scope_plan(pin, self.approval, self.catalog, self.run, 1100)
        self.assertEqual(scope["operationID"], "exact-first")
        self.assertEqual(scope["runID"], "20002")
        self.assertEqual(scope["brokerCDHash"], "c" * 40)
        self.assertEqual(scope["expiresAtMS"], 2000)

    def test_rejects_wrong_private_role_target_run_or_unapproved_catalog(self):
        for key, value in (("architecture", "x86_64"), ("group", "group.other"), ("role", "dev.djconnect.mac")):
            with self.subTest(key=key), self.assertRaises(ValueError):
                plan.sealed_pin_plan(self.target, self.broker | {key: value})
        with self.assertRaises(ValueError):
            plan.sealed_pin_plan(self.target | {"target_device": "macbook"}, self.broker)
        pin = plan.sealed_pin_plan(self.target, self.broker)
        for key, value in (("environment", "unprotected"), ("run_id", "20001"), ("approved_host_binding", "7" * 64)):
            with self.subTest(key=key), self.assertRaises(ValueError):
                plan.live_scope_plan(pin, self.approval, self.catalog, self.run | {key: value}, 1100)
        with self.assertRaises(ValueError):
            plan.live_scope_plan(pin, self.approval, self.catalog | {"conclusion": "in_progress"}, self.run, 1100)
        with self.assertRaises(ValueError):
            plan.live_scope_plan(pin, self.approval | {"ha_install_id": "other-ha"}, self.catalog, self.run, 1100)
        with self.assertRaises(ValueError):
            plan.live_scope_plan(pin, self.approval, self.catalog, self.run, 2000)
        circular = copy.deepcopy(self.approval)
        circular["catalog_run_id"] = "20002"
        with self.assertRaises(ValueError):
            plan.live_scope_plan(pin, circular, self.catalog | {"run_id": "20002"}, self.run, 1100)


if __name__ == "__main__":
    unittest.main()
