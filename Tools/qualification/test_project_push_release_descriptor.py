"""Synthetic release projection only; no signing, publication or credentials."""
import hashlib
import json
from pathlib import Path
import tempfile
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import project_push_release_descriptor as projection
import signed_host_distribution as mobile
from signed_iphone_host_receipt import InvalidReceipt, canonical


class ProjectReleaseDescriptorTests(unittest.TestCase):
    def metadata(self, distribution="development"):
        return dict(repository=mobile.REPOSITORY, candidate_sha="a"*40, relay_source_sha="b"*40,
                    run_id="17", run_attempt="1", distribution=distribution)

    def signed_host_fixture(self, environment, families=None):
        info = {
            "CFBundleIdentifier": mobile.BUNDLE_ID, "CFBundleExecutable": "DJConnect",
            "CFBundleVersion": "40590", "NSSupportsLiveActivities": True,
            "UIDeviceFamily": [1, 2] if families is None else families,
            "DJConnectInternalAPNSEnvironment": environment,
            "DJConnectOrdinaryActivityPlaybackUpdateScope": "private_existing_activity_playback_v1",
        }
        grants = {"com.apple.developer.team-identifier": mobile.TEAM_ID,
                  "application-identifier": mobile.TEAM_ID + "." + mobile.BUNDLE_ID,
                  "aps-environment": environment, mobile.APP_ATTEST: environment}
        if environment == "development":
            grants["get-task-allow"] = True
        return info, grants

    def inspect(self, app, **changes):
        args = dict(source_sha="a"*40, workflow_sha="b"*40, run_id="17", run_attempt="1",
                    expires_at_ms=2000, now_ms=1000)
        return projection.inspect_development_mobile_tree(app, **dict(args, **changes))

    def test_mobile_internal_canonical_exact_real_tree_and_executable_digests(self):
        info, grants = self.signed_host_fixture("development")
        with tempfile.TemporaryDirectory() as work:
            app = Path(work) / "DJConnect.app"
            app.mkdir()
            (app / "DJConnect").write_bytes(b"synthetic executable")
            with patch.object(projection, "read_signed_host", return_value=(info, grants)) as verifier:
                rows = self.inspect(app)
            verifier.assert_called_once_with(app, signing_requirement=mobile.SIGNING_REQUIREMENT)
            self.assertEqual(len(rows), 2)
            for platform, row in zip(("ios", "ipados"), rows):
                self.assertEqual(row, canonical(json.loads(row)))
                d = json.loads(row)
                self.assertEqual(d["platform"], platform)
                self.assertEqual(d["profile"], "ios_internal")
                self.assertEqual(d["roles"], ["ask_dj", "moments"])
                self.assertEqual(d["app_attest_signing_shape"], "development")
                self.assertEqual(d["signed_artifact_sha256"], mobile.signed_tree_sha256(app))
                self.assertEqual(d["signed_executable_sha256"], hashlib.sha256(b"synthetic executable").hexdigest())
                self.assertEqual(projection.provenance_bytes(row),
                                 canonical([projection.DOMAIN, row.decode("ascii")]))

    def test_mutated_tree_between_native_reads_is_rejected(self):
        info, grants = self.signed_host_fixture("development")
        with tempfile.TemporaryDirectory() as work:
            app = Path(work)
            exe = app / "DJConnect"
            exe.write_bytes(b"original")
            def verify(*_args, **_kwargs):
                exe.write_bytes(b"modified")
                return info, grants
            with patch.object(projection, "read_signed_host", side_effect=verify), self.assertRaises(InvalidReceipt):
                self.inspect(app)

    def test_runtime_inputs_are_not_distribution_flags_and_expiry_is_strict(self):
        info, grants = self.signed_host_fixture("production")
        with tempfile.TemporaryDirectory() as work:
            app = Path(work)
            (app / "DJConnect").write_bytes(b"synthetic executable")
            with patch.object(projection, "read_signed_host", return_value=(info, grants)), self.assertRaises(InvalidReceipt):
                self.inspect(app)
            info, grants = self.signed_host_fixture("development", [2])
            with patch.object(projection, "read_signed_host", return_value=(info, grants)):
                for expiry in (1000, True, 9_007_199_254_740_992):
                    with self.assertRaises(InvalidReceipt):
                        self.inspect(app, expires_at_ms=expiry)
                self.assertEqual([json.loads(r)["platform"] for r in self.inspect(app)], ["ipados"])

    def test_exact_testflight_widget_projection_never_promotes_watch_host(self):
        info, grants = self.signed_host_fixture("production")
        host = mobile.build_receipt(self.metadata("testflight"), info, grants, "c"*64, "d"*64)
        with tempfile.TemporaryDirectory() as work:
            app = Path(work)
            (app / "PlugIns").mkdir()
            (app / "Watch" / "DJConnect.app" / "PlugIns" / "Complications.appex").mkdir(parents=True)
            signed_subjects = {
                mobile.IOS_WIDGET: "e"*64, mobile.WATCH_HOST: "f"*64, mobile.WATCH_WIDGET: "1"*64,
            }
            def widget_read(_path, _host, identifier):
                return {"bundle_id": identifier, "executable_sha256": signed_subjects[identifier]}
            with patch.object(mobile, "read_widget_target", side_effect=widget_read):
                widgets = mobile.widget_distribution(app, host)
        project = lambda h,w: projection._mobile_projection(h, expires_at_ms=2000, now_ms=1000, widgets=w)
        records = [json.loads(row) for row in project(host, widgets)]
        self.assertEqual({row["profile"] for row in records}, {"ios_testflight", "ios_widget_testflight"})
        self.assertEqual({row["platform"] for row in records}, {"ios", "ipados"})
        widget_records = [row for row in records if row["roles"] == ["widgetkit"]]
        self.assertEqual(len(widget_records), 2)
        for row in widget_records:
            self.assertEqual(row["extension_bundle_id"], mobile.IOS_WIDGET)
            self.assertEqual(row["extension_executable_sha256"], "e"*64)
            self.assertEqual(row["signed_executable_sha256"], "d"*64)
        altered_host = mobile.build_receipt(self.metadata("testflight"), info, grants, "9"*64, "d"*64)
        with self.assertRaises(InvalidReceipt):
            project(altered_host, widgets)
        with self.assertRaises(InvalidReceipt):
            project(host, widgets | {"native_watch_moments": True})


if __name__ == "__main__":
    unittest.main()
