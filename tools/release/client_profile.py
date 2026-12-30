#!/usr/bin/env python3
"""Write the connection settings that a packaged client carries.

Every published client contains these settings, so they are not secret. The
source is the CLIENT_PROFILE_JSON variable when it is set, otherwise the
pinned APK of an earlier release. Nothing from the settings is printed.
"""

import argparse
import hashlib
import io
import json
import os
import urllib.request
import zipfile
from pathlib import Path

APK_URL = ("https://github.com/meanwebuser/whitetransport-public/releases/download/"
           "v0.5.3/WhiteTransport-android-0.5.3.apk")
APK_SHA256 = "217dbc62aa810f5828c5c95effe7dda525d63cda94630f52f4c37bf203395fe0"
APK_ENTRY = "assets/wt-runtime-config.json"


def from_published_apk() -> dict:
    with urllib.request.urlopen(APK_URL, timeout=300) as response:
        apk = response.read()
    if hashlib.sha256(apk).hexdigest() != APK_SHA256:
        raise SystemExit("the pinned APK has an unexpected SHA-256")
    with zipfile.ZipFile(io.BytesIO(apk)) as archive:
        return json.loads(archive.read(APK_ENTRY))


def checked(profile: dict) -> dict:
    store = profile.get("token_store") or {}
    if profile.get("role") != "client" or not store.get("tokens") or not store.get("bindings"):
        raise SystemExit("the client profile is incomplete")
    roles = {binding.get("role") for binding in store["bindings"]}
    if roles - {"bootstrap", "client", "control", "discovery", "egress", "node-client"}:
        raise SystemExit("the client profile contains a server role")
    return profile


def desktop_config(profile: dict) -> dict:
    """The desktop app builds its full config itself from the TokenStore."""
    return {"role": "client", "token_store": profile["token_store"]}


def write(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    path.chmod(0o600)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--android-config", type=Path)
    parser.add_argument("--desktop-config", type=Path)
    parser.add_argument("--token-store", type=Path)
    args = parser.parse_args()

    override = os.environ.get("CLIENT_PROFILE_JSON", "").strip()
    profile = checked(json.loads(override) if override else from_published_apk())
    if args.android_config:
        write(args.android_config, profile)
    if args.desktop_config:
        write(args.desktop_config, desktop_config(profile))
    if args.token_store:
        write(args.token_store, profile["token_store"])
    print("client profile written")


if __name__ == "__main__":
    main()
