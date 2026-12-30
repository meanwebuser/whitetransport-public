#!/usr/bin/env python3
"""Print the product version, after checking that every platform agrees on it."""

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def matched(path: str, pattern: str) -> str:
    found = re.search(pattern, (ROOT / path).read_text(encoding="utf-8"))
    return found.group(1) if found else "missing"


def android_version() -> str:
    gradle = "apps/android/whitelist-bypass-client/app/build.gradle.kts"
    return ".".join(matched(gradle, rf"val version{part} = (\d+)") for part in ("Major", "Minor", "Patch"))


def versions() -> dict[str, str]:
    return {
        "daemon": matched("core/go/internal/config/version.go", r'const Version = "([^"]+)"'),
        "desktop": json.loads((ROOT / "apps/native-gui/wails.json").read_text())["info"]["productVersion"],
        "interface": json.loads((ROOT / "apps/client-web/package.json").read_text())["version"],
        "android": android_version(),
    }


def main() -> None:
    found = versions()
    expected = sys.argv[1].removeprefix("v") if len(sys.argv) > 1 and sys.argv[1] else found["daemon"]
    wrong = {name: value for name, value in found.items() if value != expected}
    if wrong:
        raise SystemExit(f"expected version {expected}, but found {wrong}")
    print(expected)


if __name__ == "__main__":
    main()
