"""Resolve a reviewed sign-only 40591 manifest from its existing private release."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

REPO_ID = 1444773078
RELEASE_ID = 478051445
RELEASE_TAG = "apple-internal-4.1.23-40591-a9bc496b"
NAMES = {
    f"PLATFORM_4_1_APPLE_40591_{target}_SIGNING_MANIFEST.json"
    for target in ("IPHONE_WATCH_MOMENT_ATTEST", "IPAD_MINI", "MAC_MINI", "MACBOOK")
}


def resolve(name, digest, get_json, get_bytes):
    if name not in NAMES or not re.fullmatch(r"[a-f0-9]{64}", digest):
        raise ValueError("Invalid reviewed 40591 manifest selector")
    repository = f"repositories/{REPO_ID}"
    metadata = get_json(repository)
    if metadata.get("id") != REPO_ID or metadata.get("private") is not True:
        raise ValueError("Unexpected signing manifest repository")
    release = get_json(f"{repository}/releases/{RELEASE_ID}")
    if release.get("id") != RELEASE_ID or release.get("tag_name") != RELEASE_TAG:
        raise ValueError("Unexpected signing manifest release")
    assets = [asset for asset in release.get("assets", []) if asset.get("name") == name]
    if len(assets) != 1:
        raise ValueError("Expected one private signing manifest")
    asset, = assets
    if (asset.get("state") != "uploaded" or asset.get("digest") != f"sha256:{digest}"
            or type(asset.get("id")) is not int or asset["id"] < 1
            or type(asset.get("size")) is not int or not 1 <= asset["size"] <= 16384):
        raise ValueError("Private signing manifest metadata mismatch")
    raw = get_bytes(f"{repository}/releases/assets/{asset['id']}")
    if len(raw) != asset["size"] or hashlib.sha256(raw).hexdigest() != digest:
        raise ValueError("Private signing manifest bytes mismatch")
    return raw


def main(name, digest, output):
    token = os.environ.get("DJCONNECT_ARTIFACT_READ_TOKEN")
    if not token or os.environ.get("GITHUB_REPOSITORY_ID") != "1264041589":
        raise ValueError("Protected artifact reader required")
    command = ["gh", "api", "--hostname", "github.com"]
    env = dict(os.environ, GH_TOKEN=token, GH_PROMPT_DISABLED="1")

    def get_bytes(endpoint, *args):
        return subprocess.check_output([*command, endpoint, *args], env=env, timeout=30)

    raw = resolve(name, digest, lambda endpoint: json.loads(get_bytes(endpoint)),
                  lambda endpoint: get_bytes(endpoint, "-H", "Accept: application/octet-stream"))
    Path(output).write_bytes(raw)


if __name__ == "__main__":
    main(*sys.argv[1:])
