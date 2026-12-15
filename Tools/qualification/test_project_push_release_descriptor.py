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
    def test_mobile_release_deadline_uses_the_earliest_signed_profile_or_certificate(self):
        from datetime import datetime, timezone
        from protected_watch_moment_relay import TEAM
        from unittest.mock import patch

        def profile(day, certificates):
            return {"TeamIdentifier": [TEAM], "DeveloperCertificates": certificates,
                    "ExpirationDate": datetime(2026, 12, day, tzinfo=timezone.utc)}

        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary) / "DJConnect.app"
            widget = app / "PlugIns" / "DJConnectWidget.appex"
            widget.mkdir(parents=True)
            for bundle in (app, widget):
                (bundle / "embedded.mobileprovision").write_bytes(b"synthetic CMS fixture")
            now = int(datetime(2026, 12, 14, tzinfo=timezone.utc).timestamp() * 1000)
            for widget_day, certificate_day, expected in ((19, 20, 19), (20, 18, 18)):
                with self.subTest(widget_day=widget_day, certificate_day=certificate_day):
                    with patch("protected_watch_moment_relay.verified_cms",
                               side_effect=[profile(21, [b"leaf"]), profile(widget_day, [b"leaf"])]), \
                         patch("signed_macos_widget_distribution.read_macos_signing_leaf", return_value=b"leaf"), \
                         patch("subprocess.check_output", return_value=f"notAfter=Dec {certificate_day} 00:00:00 2026 GMT".encode()):
                        expiry = projection.signed_mobile_release_expiry(app, now_ms=now, paired_target=False)
                    boundary = int(datetime(2026, 12, expected, tzinfo=timezone.utc).timestamp() * 1000)
                    self.assertEqual(expiry, boundary)
            for day, leaves in ((13, [b"leaf"]), (19, [b"wrong certificate"])):
                with self.subTest(day=day, leaves=leaves):
                    with patch("protected_watch_moment_relay.verified_cms", return_value=profile(day, leaves)), \
                         patch("signed_macos_widget_distribution.read_macos_signing_leaf", return_value=b"leaf"), \
                         patch("subprocess.check_output", return_value=b"notAfter=Dec 20 00:00:00 2026 GMT"):
                        with self.assertRaises(InvalidReceipt):
                            projection.signed_mobile_release_expiry(app, now_ms=now, paired_target=False)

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

    def test_paired_development_smart_stack_requires_its_own_signed_executables(self):
        info, grants = self.signed_host_fixture("development")
        host = mobile.build_receipt(self.metadata("development"), info, grants, "c"*64, "d"*64)
        subjects = {mobile.IOS_WIDGET: "e"*64, mobile.WATCH_HOST: "f"*64, mobile.WATCH_WIDGET: "1"*64}

        def read_widget(_path, _host, identifier, **_options):
            return {"bundle_id": identifier, "executable_sha256": subjects[identifier]}

        with tempfile.TemporaryDirectory() as work:
            app = Path(work)
            (app / "PlugIns").mkdir()
            (app / "Watch" / "DJConnect.app" / "PlugIns" / "Complications.appex").mkdir(parents=True)
            with patch.object(mobile, "read_widget_target", side_effect=read_widget):
                widgets = mobile.widget_distribution(app, host)
                unpaired = mobile.widget_distribution(app, host, include_watch=False)
            options = dict(expires_at_ms=2000, now_ms=1000, require_playback_role=True,
                           require_mobile_widget=True, require_watch_widget=True)
            rows = [json.loads(row) for row in projection._mobile_projection(host, widgets=widgets, **options)]
            watch, = [row for row in rows if row["platform"] == "watchos"]
            self.assertEqual(watch["roles"], ["watch_smart_stack"])
            self.assertEqual(watch["signed_artifact_sha256"], "c"*64)
            self.assertEqual(watch["signed_executable_sha256"], subjects[mobile.WATCH_HOST])
            self.assertEqual(watch["extension_executable_sha256"], subjects[mobile.WATCH_WIDGET])
            with self.assertRaises(InvalidReceipt):
                projection._mobile_projection(host, widgets=unpaired, **options)

    def test_paired_watch_moments_requires_matching_post_signing_verification(self):
        from protected_watch_moment_evidence import ATTEST_REALM, CAPABILITY, qualification_candidate
        info, grants = self.signed_host_fixture("development")
        host = mobile.build_receipt(self.metadata(), info, grants, "c"*64, "d"*64)
        watch_info = dict(info, CFBundleIdentifier=mobile.WATCH_HOST, CFBundleShortVersionString="4.1.22",
                          CFBundleSupportedPlatforms=["WatchOS"], WKCompanionAppBundleIdentifier=mobile.BUNDLE_ID,
                          **{CAPABILITY: "watch_moment_app_attest_v1", ATTEST_REALM: "development"})
        watch_grants = grants | {
            "application-identifier": mobile.TEAM_ID + "." + mobile.WATCH_HOST,
            "com.apple.security.application-groups": ["group.dev.djconnect"],
        }
        profile = {"TeamIdentifier": [mobile.TEAM_ID], "Entitlements": watch_grants}
        metadata = self.metadata()
        metadata.pop("distribution")
        metadata.update(manifest_id="release-apple-internal-4.1.22-40590-watch", artifact_id="33", artifact_sha256="2"*64)

        with tempfile.TemporaryDirectory() as work:
            app = Path(work)
            watch = app / "Watch" / "DJConnect.app"
            watch.mkdir(parents=True)
            executable = watch / "DJConnect"
            executable.write_bytes(b"watch fixture")
            watch_executable = hashlib.sha256(executable.read_bytes()).hexdigest()
            stack = json.loads(projection._mobile_projection(host, expires_at_ms=2000, now_ms=1000)[0]) | {
                "bundle_id": mobile.WATCH_HOST, "platform": "watchos", "profile": "watch_widget_internal",
                "roles": ["watch_smart_stack"], "signed_executable_sha256": watch_executable,
                "extension_bundle_id": mobile.WATCH_WIDGET, "extension_executable_sha256": "3"*64,
            }
            signed = qualification_candidate(metadata, watch_info, watch_grants, profile,
                                             mobile.signed_tree_sha256(watch), "e"*64, watch_executable)
            options = dict(workflow_sha="b"*40, run_id="17", run_attempt="1")
            with patch("protected_watch_moment_relay.app_targets", return_value=(watch, [])):
                moment = json.loads(projection.project_verified_watch_moments(app, stack, signed, **options))
                self.assertEqual(moment["profile"], "watch_moments_internal")
                self.assertEqual(moment["signed_artifact_sha256"], mobile.signed_tree_sha256(watch))
                self.assertEqual(moment["roles"], ["watch_moments"])
                self.assertNotIn("extension_bundle_id", moment)
                self.assertNotIn("signed_provisioning_profile_sha256", moment)
                import apple_redacted_push_evidence as redacted
                host_row = json.loads(projection._mobile_projection(
                    host, expires_at_ms=2000, now_ms=1000, require_playback_role=True,
                )[0])
                widget = {key: value for key, value in host_row.items() if key != projection.PLAYBACK_FIELD} | {
                    "profile": "ios_widget_internal", "roles": ["widgetkit"],
                    "extension_bundle_id": mobile.IOS_WIDGET, "extension_executable_sha256": "4"*64,
                }
                context = redacted.ProtectedRunCoordinates("17", "1", "b"*40, "a"*40, "c"*40, "18", 2000, 1000)
                with patch.object(redacted, "inspect_development_mobile_tree",
                                  return_value=tuple(map(canonical, (host_row, widget, stack)))):
                    options_for_export = dict(require_playback_role=True, require_mobile_widget=True,
                                              paired_target=True, mobile_platform="ios")
                    rows = redacted._descriptors(app, context, **options_for_export, watch_candidate=signed)
                    self.assertEqual(rows, sorted(map(lambda d: canonical(d).decode("ascii"),
                                                      (host_row, widget, stack, moment))))
                    with self.assertRaises(redacted.EvidenceUnavailable):
                        redacted._descriptors(app, context, **options_for_export)
                for different in (stack | {"signed_executable_sha256": "f"*64},
                                  stack | {"source_sha": "f"*40}, stack | {"build": "91"},
                                  stack | {"signed_artifact_sha256": moment["signed_artifact_sha256"]}):
                    with self.assertRaises(InvalidReceipt):
                        projection.project_verified_watch_moments(app, different, signed, **options)
                with self.assertRaises(InvalidReceipt):
                    projection.project_verified_watch_moments(app, stack, signed, **(options | {"run_attempt": "2"}))
                executable.write_bytes(b"changed")
                with self.assertRaises(InvalidReceipt):
                    projection.project_verified_watch_moments(app, stack, signed, **options)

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
