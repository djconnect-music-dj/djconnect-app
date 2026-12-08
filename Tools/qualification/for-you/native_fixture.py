"""Loopback-only native rendering fixture. No provider, authority or device acceptance.

Pinned Core 2bcc3615 for_you example; catalogue/model data are synthetic.
Run this explicitly, then set DJCONNECT_FOR_YOU_UI_FIXTURE=1 for the UI test.
"""
import copy
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import time
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[3]
WIRE = json.loads((ROOT / "Tests/Fixtures/session-for-you-v1.json").read_text())
SETTINGS = json.loads((ROOT / "Tests/Fixtures/profile-settings3-core-1329ad1.json").read_text())
STATE = {"started": time.monotonic(), "posts": [], "opens": 0, "gets": []}


def offer_projection():
    offer = copy.deepcopy(WIRE["for_you"])
    offer["expires_in"] = max(0, 60 - (time.monotonic() - STATE["started"]))
    offer["result_set"]["expires_in"] = offer["expires_in"]
    offer["actions_available"] = offer["expires_in"] > 0
    if STATE["opens"]:
        offer["offer_id"] += f'-open-{STATE["opens"]}'
        offer["result_set"]["result_set_id"] = offer["offer_id"]
    return offer

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, body, status=200):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == "/fixture/reset":
            STATE.update(started=time.monotonic(), posts=[], opens=0, gets=[])
            return self.reply({"success": True})
        if path == "/fixture/metrics":
            return self.reply({"posts": STATE["posts"], "gets": STATE["gets"], "opens": STATE["opens"]})
        if self.headers.get("Authorization") != "Bearer synthetic-fixture-token":
            return self.reply({"success": False}, 401)
        STATE["gets"].append(path)
        if path.endswith("/capabilities"):
            versions = {"session_conversation_history": 1, "session_start_actions": 2,
                "session_first_play_surprise_mix": 3, "session_for_you_manual_open": 1,
                "profile_session_settings": 3}
            return self.reply({"capabilities": dict.fromkeys(versions, True), "contract_versions": versions})
        if path.endswith("/profile/settings"):
            record = next(case for case in SETTINGS["cases"] if case["case"] == "active_atomic_all_five_and_replay")
            settings = copy.deepcopy(record["response"])
            settings["snapshot"]["session"]["session_id"] = WIRE["session"]["session_id"]
            return self.reply(settings)
        if path.endswith("/session/active"):
            wire = copy.deepcopy(WIRE)
            wire["for_you"] = offer_projection()
            return self.reply({"success": True, **wire})
        if "/session/history" in path:
            session_id = WIRE["session"]["session_id"]
            if path.endswith("/session/history"):
                return self.reply({"success": True, "schema_version": 1, "sessions": [], "revision": "1", "retention_days": 90})
            return self.reply({"success": True, "schema_version": 1, "session": {
                "session_id": session_id, "lifecycle_status": "ACTIVE", "created_at": WIRE["session"]["created_at"],
                "started_at": WIRE["session"]["started_at"], "ended_at": "", "interrupted_at": "",
                "revision": "1", "read_only": False, "history_coverage": "full"},
                "revision": "1", "entries": [], "window": "tail", "window_limit": 20, "scan_complete": True})

        return self.reply({"success": True, "owner_profile_id": "profile-a", "messages": [], "history_revision": 0, "clear_revision": 0})

    def do_POST(self):
        path = urlsplit(self.path).path
        data = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.headers.get("Authorization") != "Bearer synthetic-fixture-token":
            return self.reply({"success": False}, 401)
        STATE["posts"].append(path)
        body = json.loads(data or b"{}")
        if (path.endswith("/ask_dj/message") and body.get("for_you_action") == "open"
                and body.get("conversation_context", {}).get("session_id") == WIRE["session"]["session_id"]):
            STATE["opens"] += 1
            STATE["started"] = time.monotonic()
            return self.reply({"success": True, "for_you": offer_projection()})
        return self.reply({"success": False, "error": "fixture_has_no_effect_adapter"}, 409)

if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", 18179), Handler).serve_forever()
