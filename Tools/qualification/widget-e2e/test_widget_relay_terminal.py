import json
import unittest

from widget_relay_terminal import widget_invalidations


class WidgetRelayTerminalTests(unittest.TestCase):
    def record(self, **changes):
        return json.dumps({
            "run_id": "widget-run-A",
            "sequence": 12,
            "apns_topic": "dev.djconnect.ios.push-type.widgets",
            "apns_push_type": "widgets",
            "payload": {"aps": {"content-changed": True}},
        } | changes)

    def verify(self, *records):
        return list(widget_invalidations(records, run_id="widget-run-A", platform="ipad", after=11))

    def test_scoped_successive_invalidation(self):
        self.assertEqual([12, 14], [event.sequence for event in self.verify(
            self.record(), self.record(sequence=14))])

    def test_other_run_and_other_topic_are_rejected(self):
        for event in (self.record(run_id="independent-run"), self.record(
            apns_topic="dev.djconnect.ios.watch.push-type.widgets"
        )):
            with self.assertRaisesRegex(ValueError, "unexpected_widget_scope"):
                self.verify(event)

    def test_stale_and_duplicate_events_are_rejected(self):
        with self.assertRaisesRegex(ValueError, "out_of_order_invalidation"):
            self.verify(self.record(sequence=11))
        with self.assertRaisesRegex(ValueError, "out_of_order_invalidation"):
            self.verify(self.record(), self.record())

    def test_payload_cannot_include_track_or_alert(self):
        for payload in (
            {"aps": {"content-changed": True}, "track": "unexpected"},
            {"aps": {"content-changed": True, "alert": "unexpected"}},
            {"aps": {"content-changed": 1}},
        ):
            with self.assertRaisesRegex(ValueError, "unexpected_widget_payload"):
                self.verify(self.record(payload=payload))

    def test_record_cannot_include_apns_token(self):
        with self.assertRaisesRegex(ValueError, "unexpected_record_fields"):
            self.verify(self.record(apns_token="must-not-appear-in-capture"))


if __name__ == "__main__":
    unittest.main()
