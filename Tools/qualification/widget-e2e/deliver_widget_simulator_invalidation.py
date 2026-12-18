"""Deliver a validated Relay invalidation to the disposable native iPad widget."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
from urllib.parse import urlencode, urlsplit
from uuid import UUID

from widget_relay_terminal import widget_invalidations

SIMULATOR_NAME = "DJConnect WidgetKit Visual Fixture iPad"
GROUP_IDENTIFIER = "group.dev.djconnect"
RECEIPT_NAME = "DJConnectWidgetSimulatorReceipt.json"
REQUIRED_RECEIPT_FIELDS = {"projection_sequence", "session_id", "origin", "authorization"}


def simulator_group(device: str) -> Path:
    raw = subprocess.check_output(["xcrun", "simctl", "list", "-j", "devices", "booted"])
    devices = [d for runtime in json.loads(raw)["devices"].values() for d in runtime]
    if not any(d["udid"] == device and d["name"] == SIMULATOR_NAME and d["state"] == "Booted" for d in devices):
        raise ValueError("the explicitly reserved iPad fixture is not booted")
    app = Path(subprocess.check_output(
        ["xcrun", "simctl", "get_app_container", device, "dev.djconnect.ios", "app"], text=True
    ).strip())
    if plistlib.loads((app / "Info.plist").read_bytes()).get("DJConnectSimulatorWidgetE2E") is not True:
        raise ValueError("the installed app is missing the compiled simulator bridge marker")
    directory = (Path.home() / "Library" / "Developer" / "CoreSimulator" / "Devices" / device
                 / "data" / "Containers" / "Shared" / "AppGroup")
    groups = []
    for path in directory.glob("*/.com.apple.mobile_container_manager.metadata.plist"):
        with path.open("rb") as stream:
            if plistlib.load(stream).get("MCMMetadataIdentifier") == GROUP_IDENTIFIER:
                groups.append(path.parent)
    if len(groups) != 1:
        raise ValueError("the exact simulator App Group is unavailable")
    return groups[0]


def validate_receipt(receipt: dict[str, object]) -> None:
    if set(receipt) != REQUIRED_RECEIPT_FIELDS:
        raise ValueError("unexpected online receipt fields")
    origin = urlsplit(receipt["origin"])
    if (origin.scheme != "http" or origin.hostname != "127.0.0.1" or not 1024 <= (origin.port or 0) <= 65535
            or origin.path or origin.query or origin.fragment or origin.username is not None or origin.password is not None):
        raise ValueError("the widget simulator bridge endpoint must stay on loopback")
    if type(receipt["projection_sequence"]) is not int or receipt["projection_sequence"] <= 0:
        raise ValueError("a measured Core projection sequence is required")
    authorization = receipt["authorization"]
    if not isinstance(authorization, dict) or authorization.get("scope") != "online_widget_read_only":
        raise ValueError("the simulator requires an independently issued online-read receipt")


def deliver(args: argparse.Namespace) -> None:
    with args.trace.open(encoding="utf-8") as stream:
        events = list(widget_invalidations(stream, run_id=args.run_id, platform="ipad"))
    matches = [event for event in events if event.sequence == args.sequence]
    if len(matches) != 1:
        raise ValueError("the exact Relay invalidation is missing")
    if args.online_receipt.stat().st_mode & 0o077:
        raise ValueError("the separately issued read receipt must be private")
    with args.online_receipt.open("rb") as stream:
        receipt = json.loads(stream.read(4097))
    validate_receipt(receipt)
    receipt.update(run_id=args.run_id, sequence=args.sequence)
    encoded = json.dumps(receipt, separators=(",", ":"), ensure_ascii=True).encode()
    if len(encoded) > 4096:
        raise ValueError("the receipt exceeds the simulator bridge size limit")

    device = str(args.simulator).upper()
    group = simulator_group(device)
    destination = group / RECEIPT_NAME
    if destination.exists():
        with destination.open("rb") as stream:
            previous = json.loads(stream.read(4097))
        if (previous.get("run_id") != args.run_id or previous.get("sequence", -1) >= args.sequence
                or previous.get("session_id") != receipt["session_id"]
                or previous.get("projection_sequence", -1) >= receipt["projection_sequence"]):
            raise ValueError("the original run, session and monotone sequence must survive")
    path = None
    try:
        with tempfile.NamedTemporaryFile(dir=group, prefix=".widget-simulator-", delete=False) as stream:
            path = Path(stream.name)
            stream.write(encoded)
        os.replace(path, destination)
    finally:
        if path is not None and path.exists():
            path.unlink()

    query = urlencode({"run": args.run_id, "sequence": args.sequence})
    subprocess.run(["xcrun", "simctl", "openurl", device, f"djconnect://widget-simulator-invalidate?{query}"], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--simulator", type=UUID, required=True)
    parser.add_argument("--trace", type=Path, required=True)
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--sequence", type=int, required=True)
    parser.add_argument("--online-receipt", type=Path, required=True)
    try:
        deliver(parser.parse_args())
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        raise SystemExit("The scoped widget invalidation was not delivered.")
