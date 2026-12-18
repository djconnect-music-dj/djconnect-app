from pathlib import Path
import tempfile
import json
import unittest

from deliver_widget_simulator_invalidation import validate_receipt
from prepare_widget_simulator_source import MARKER, prepare
from serve_widget_read_replay import matches


class WidgetSimulatorReceiptTests(unittest.TestCase):
    def receipt(self, **changes):
        return {
            "origin": "http://127.0.0.1:19813",
            "session_id": "test-session",
            "projection_sequence": 12,
            "authorization": {"scope": "online_widget_read_only"},
        } | changes

    def test_receipt_requires_loopback_and_a_real_read_scope(self):
        validate_receipt(self.receipt())
        for origin in (
            "https://ha-dev.example", "http://127.0.0.1:19813/wrong",
            "http://person@127.0.0.1:19813", "http://localhost:19813",
        ):
            with self.assertRaisesRegex(ValueError, "must stay on loopback"):
                validate_receipt(self.receipt(origin=origin))
        with self.assertRaisesRegex(ValueError, "independently issued"):
            validate_receipt(self.receipt(authorization={}))

    def test_loopback_replay_checks_client_method_body_authority(self):
        auth = {"registration": {"registration_id": "fixture"},"credential": "fixture-value"}
        receipt = json.dumps(self.receipt(authorization=auth)).encode()
        request = b'{"contract_version":1,"registration_id":"fixture"}'
        self.assertTrue(matches(receipt, request, "Bearer fixture-value"))
        self.assertFalse(matches(receipt, request, "Bearer wrong-value"))
        self.assertFalse(matches(receipt, b'{"contract_version":1,"registration_id":"other"}', "Bearer fixture-value"))

    def test_generator_requires_a_marked_copy_outside_any_git_checkout(self):
        with tempfile.TemporaryDirectory() as scratch:
            source = Path(scratch)
            with self.assertRaisesRegex(ValueError, "marked, disposable"):
                prepare(source)
            (source / MARKER).touch()
            (source / ".git").touch()
            with self.assertRaisesRegex(ValueError, "marked, disposable"):
                prepare(source)


if __name__ == "__main__":
    unittest.main()
