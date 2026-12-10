"""No-egress checks for the independently sealed post-sign paired-Watch input."""
from contextlib import contextmanager
from copy import deepcopy
from dataclasses import replace
import hashlib
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import test_protected_apple_release_adapters as fixtures
import protected_watch_testflight_ingest as ingest
from apple_redacted_push_evidence import ProtectedRunCoordinates
from project_push_controller_review import ControllerUnavailable
from signed_watch_release import APP_GROUP, TEAM, WATCH, EXTENSION, WIDGETKIT_POINT, WIDGET_KIND, MOMENTS_ROLE


class ProtectedWatchIntake(fixtures.ProtectedAppleReleaseAdapters):
    """Reuse only the synthetic signature fixture keys, not live signing identities."""

    def setUp(self):
        super().setUp()
        self.context = ProtectedRunCoordinates("555", "1", "0" * 40, self.expected["source"], "1" * 40, "666", 3900, 3000)
        self.tree = "a" * 64
        self.bytes = b"synthetic final IPA bytes"
        self.asset = replace(self.expected["asset"], name="DJConnect.ipa", sha256=hashlib.sha256(self.bytes).hexdigest(),
                             size=len(self.bytes))
        self.export_run = replace(self.expected["packaging"], path=ingest.TESTFLIGHT_PATH)
        self.pin = ingest.WatchPromotionPin("e" * 40, "f" * 40, 77)
        self.seal = {
            "schema_version": 1, "kind": "apple_independent_signed_watch_testflight_v1", "policy_id": "isolated-v1",
            "application_repository_id": 1264041589, "source_sha": self.expected["source"], "release_tag": "v4.1.20",
            "qualification_run": "111", "qualification_attempt": "2", "qualification_workflow_blob": "e" * 40,
            "export_run": "222", "export_attempt": "3", "export_workflow_head": "9" * 40, "export_workflow_blob": "f" * 40,
            "registry_repository_id": 77, "asset_id": "333", "asset_name": self.asset.name,
            "signed_ipa_sha256": self.asset.sha256, "signed_ipa_size": self.asset.size,
            "distribution": "testflight", "apns_environment": "production", "app_attest_environment": "production",
            "version": "4.1.20", "build": "40588", "signed_parent_tree_sha256": self.tree,
            "issued_at_ms": 2000, "expires_at_ms": 4000,
        }

    def admission(self, **changes):
        raw, proof = self.signed_bytes(self.seal | changes)
        return dict(pin=self.pin, collector=self.expected["policy"], seal=raw, signature=proof,
                    qualification=self.expected["qualification"], export_run=self.export_run, asset=self.asset,
                    source_sha=self.context.source_sha, release_tag="v4.1.20")

    def facts(self):
        common = {"platform": "watchos", "team_id": TEAM, "signed_build": "40588",
                  "distribution": "testflight", "apns_environment": "production", "aps_environment_entitlement": "production",
                  "candidate_sha": self.context.source_sha, "signed_parent_tree_sha256": self.tree, "app_group": APP_GROUP}
        host = {**common, "role": "watch_widget_host", "bundle_id": WATCH,
                "application_identifier": f"{TEAM}.{WATCH}", "signed_executable_sha256": "b"*64,
                "app_attest_environment_entitlement": "production", "signed_host_tree_sha256": "c"*64}
        ext = {**common, "role": "watch_smart_stack_extension", "bundle_id": EXTENSION,
               "application_identifier": f"{TEAM}.{EXTENSION}", "signed_executable_sha256": "d"*64,
               "host_bundle_id": WATCH, "host_signed_executable_sha256": "b"*64,
               "signed_extension_point": WIDGETKIT_POINT, "policy_widget_kind": WIDGET_KIND}
        moment = {**host, "role": "watch_moment_alert_host", "signed_capability": MOMENTS_ROLE,
                  "signed_app_attest_environment_marker": "production"}
        return {"watch_widget_host": host, "watch_smart_stack_extension": ext, "watch_moment_alert_host": moment}

    def test_promotion_rejects_wrong_source_attempt_export_and_registry_asset(self):
        for changes in ({"source_sha": "e"*40}, {"export_attempt": "4"}, {"asset_id": "444"},
                        {"signed_ipa_sha256": "e"*64}, {"distribution": "development"},
                        {"signed_parent_tree_sha256": None}, {"expires_at_ms": 3899}):
            with self.subTest(changes=changes):
                with self.assertRaises(ControllerUnavailable):
                    ingest._watch_promotion(context=self.context, **self.admission(**changes))
        self.assertEqual(ingest._watch_promotion(context=self.context, **self.admission()),
                         ("4.1.20", "40588", self.tree))

    def test_roles_are_distinct_include_signed_markers_and_cannot_cross_realm(self):
        value = ingest._native_projection(self.facts(), context=self.context, asset=self.asset, build="40588", tree=self.tree)
        record = json.loads(value)
        self.assertEqual((record["profile"], record["roles"]), ("watch_moments_testflight", ["watch_moments"]))
        self.assertEqual((record["signed_artifact_sha256"], record["signed_capability"]), (self.asset.sha256, MOMENTS_ROLE))
        for role, key, value in (
            ("watch_widget_host", "app_attest_environment_entitlement", "development"),
            ("watch_moment_alert_host", "signed_app_attest_environment_marker", "sandbox"),
            ("watch_moment_alert_host", "signed_capability", None),
            ("watch_moment_alert_host", "signed_host_tree_sha256", "f"*64),
            ("watch_smart_stack_extension", "signed_extension_point", "other"),
            ("watch_smart_stack_extension", "host_signed_executable_sha256", "c"*64),
            ("watch_smart_stack_extension", "signed_executable_sha256", "b"*64),
            ("watch_moment_alert_host", "signed_executable_sha256", "d"*64),
        ):
            facts = deepcopy(self.facts())
            facts[role][key] = value
            with self.subTest(role=role, key=key):
                with self.assertRaises(ControllerUnavailable):
                    ingest._native_projection(facts, context=self.context, asset=self.asset, build="40588", tree=self.tree)
        facts = self.facts()
        del facts["watch_moment_alert_host"]
        with self.assertRaises(ControllerUnavailable):
            ingest._native_projection(facts, context=self.context, asset=self.asset, build="40588", tree=self.tree)

    def test_canonical_publisher_cannot_silently_omit_smart_stack_or_mix_native_profile(self):
        stack = {"profile": "watch_widget_testflight", "platform": "watchos", "roles": ["watch_smart_stack"],
                 "source_sha": self.context.source_sha, "signed_artifact_sha256": self.asset.sha256}
        widget = {"profile": "ios_widget_testflight", "roles": ["widgetkit"]}
        native = {"profile": "watch_moments_testflight", "roles": ["watch_moments"]}

        def raw(*rows):
            return ingest.canonical({"kind": "project_push_role_evidence_v1",
                                     "descriptors": [json.dumps(row) for row in rows]})
        ingest._require_ordinary_watch_rows(raw(stack, widget), self.asset, self.context)
        for rows in ((widget,), (stack,), (stack, widget, native),
                     (stack | {"source_sha": "0" * 40}, widget)):
            with self.subTest(rows=rows):
                with self.assertRaises(ControllerUnavailable):
                    ingest._require_ordinary_watch_rows(raw(*rows), self.asset, self.context)

    def test_entrypoint_observes_private_exact_bytes_and_returns_inputs_not_upload(self):
        with tempfile.TemporaryDirectory() as folder:
            ipa = Path(folder) / "private.ipa"
            ipa.write_bytes(self.bytes)
            ipa.chmod(0o600)

            @contextmanager
            def observed(snapshot):
                self.assertNotEqual(snapshot, ipa)
                self.assertEqual(snapshot.read_bytes(), self.bytes)
                self.assertEqual(snapshot.stat().st_mode & 0o777, 0o400)
                yield Path(folder) / "synthetic-extracted", self.asset.sha256

            with (patch.object(ingest, "_opened_verified_ipa", observed),
                  patch.object(ingest, "signed_tree_sha256", return_value=self.tree),
                  patch.object(ingest, "_read_signed", return_value=(
                      {"CFBundleVersion": "40588", "CFBundleShortVersionString": "4.1.20", "UIDeviceFamily": [1, 2]}, {})),
                  patch.object(ingest, "read_signed_watch_release", return_value=self.facts())):
                with ingest.verify_independently_sealed_testflight_watch(private_ipa=ipa, context=self.context,
                                                                         **self.admission()) as proof:
                    self.assertTrue(proof.ipa.is_file())
                    self.assertEqual(proof.smart_stack.signed_ipa_sha256, self.asset.sha256)
                    self.assertEqual(json.loads(proof.native_moments)["roles"], ["watch_moments"])
                self.assertFalse(proof.ipa.exists())
            ipa.write_bytes(b"x" * self.asset.size)
            with patch.object(ingest, "_opened_verified_ipa") as observer:
                with self.assertRaises(ControllerUnavailable):
                    with ingest.verify_independently_sealed_testflight_watch(private_ipa=ipa, context=self.context,
                                                                             **self.admission()):
                        self.fail("wrong artifact reached role verification")
                observer.assert_not_called()


if __name__ == "__main__":
    unittest.main()
