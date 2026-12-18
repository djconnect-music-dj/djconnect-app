"""Loopback replay of exact Core online-widget reads for the isolated simulator."""

from __future__ import annotations

import argparse
import hmac
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path

READ_PATH = "/api/djconnect/v1/push/surface/widget/read-online"
RECEIPT_NAME = "online-receipt.json"
RESPONSE_NAME = "online-response.json"


def opened(path: Path, limit: int) -> bytes:
    if path.stat().st_mode & 0o077:
        raise ValueError("the Core trace directory must contain private files")
    with path.open("rb") as stream:
        data = stream.read(limit + 1)
    if not 0 < len(data) <= limit:
        raise ValueError("the frame exceeds the qualification intake limit")
    return data


def matches(receipt: bytes, request: bytes, sent_credential: str) -> bool:
    info = json.loads(receipt)
    authorization = info["authorization"]
    registration = authorization["registration"]
    expected = "Bearer " + authorization["credential"]
    return hmac.compare_digest(sent_credential, expected) and json.loads(request) == {
        "contract_version": 1,
        "registration_id": registration["registration_id"],
    }


def serve(directory: Path, port: int) -> None:
    class OnlineWidgetRead(BaseHTTPRequestHandler):
        def do_POST(self) -> None:
            if self.path != READ_PATH:
                self.send_error(404)
                return
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 1 <= size <= 1024:
                    self.send_error(400)
                    return
                request = self.rfile.read(size)
                receipt = opened(directory / RECEIPT_NAME, 4096)
                auth = self.headers.get("Authorization", "")
                if not matches(receipt, request, auth):
                    self.send_error(403)
                    return
                response = opened(directory / RESPONSE_NAME, 65536)
                # Refuse a sequence changed during the filesystem observation.
                if receipt != opened(directory / RECEIPT_NAME, 4096):
                    self.send_error(409)
                    return
            except (OSError, ValueError, KeyError, TypeError):
                self.send_error(503)
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Cache-Control", "private,no-store")
            self.send_header("Content-Length", str(len(response)))
            self.end_headers()
            self.wfile.write(response)
            print("widget_online_read_replayed status=200", flush=True)

        def log_message(self, _format: str, *args: object) -> None:
            pass

    with HTTPServer(("127.0.0.1", port), OnlineWidgetRead) as server:
        server.serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--private-core-frames", type=Path, required=True)
    parser.add_argument("--port", type=int, required=True)
    arguments = parser.parse_args()
    if not 1024 <= arguments.port <= 65535:
        parser.error("port must be in the local non-privileged range")
    serve(arguments.private_core_frames, arguments.port)
