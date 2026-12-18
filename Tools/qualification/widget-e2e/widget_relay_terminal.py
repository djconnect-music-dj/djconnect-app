"""Read the sanitized terminal records made by the isolated Relay provider port."""

from __future__ import annotations

import json
import re
from collections.abc import Iterable, Iterator
from dataclasses import dataclass

TOPICS = {
    "ipad": "dev.djconnect.ios.push-type.widgets",
    "iphone": "dev.djconnect.ios.push-type.widgets",
    "watch": "dev.djconnect.ios.watch.push-type.widgets",
    "mac": "dev.djconnect.mac.push-type.widgets",
}
FIELDS = {"run_id", "sequence", "apns_topic", "apns_push_type", "payload"}


@dataclass(frozen=True)
class WidgetRelayInvalidation:
    sequence: int
    apns_topic: str


def _unique_pairs(pairs: list[tuple[str, object]]) -> dict[str, object]:
    result: dict[str, object] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate_record_key")
        result[key] = value
    return result


def widget_invalidations(
    lines: Iterable[str], *, run_id: str, platform: str, after: int = 0
) -> Iterator[WidgetRelayInvalidation]:
    """Accept only the selected run's increasing, content-free WidgetKit events."""
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}", run_id):
        raise ValueError("invalid_run_id")
    topic = TOPICS[platform]
    previous = after
    for line in lines:
        if len(line) > 1024:
            raise ValueError("record_too_large")
        event = json.loads(line, object_pairs_hook=_unique_pairs)
        if not isinstance(event, dict) or set(event) != FIELDS:
            raise ValueError("unexpected_record_fields")
        if event["run_id"] != run_id or event["apns_topic"] != topic or event["apns_push_type"] != "widgets":
            raise ValueError("unexpected_widget_scope")
        sequence = event["sequence"]
        if type(sequence) is not int or not previous < sequence <= 9_007_199_254_740_991:
            raise ValueError("out_of_order_invalidation")
        payload = event["payload"]
        if not isinstance(payload, dict) or set(payload) != {"aps"}:
            raise ValueError("unexpected_widget_payload")
        aps = payload["aps"]
        if not isinstance(aps, dict) or set(aps) != {"content-changed"} or aps["content-changed"] is not True:
            raise ValueError("unexpected_widget_payload")
        previous = sequence
        yield WidgetRelayInvalidation(sequence, topic)
