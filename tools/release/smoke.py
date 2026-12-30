#!/usr/bin/env python3
"""Start a packaged client, connect through a real exit node and load a page.

With --gui the desktop app starts first and builds its own daemon config, the
one that people get. Without it the daemon uses the config from --config.

Logs of public CI runs are public, so this script never prints addresses,
node names or the daemon log: only which step passed or failed.
"""

import argparse
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

IP_URL = "https://api.ipify.org"
PAGE_URL = "https://example.com/"


def free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def isolated_config(source: Path, work: Path, sing_box: Path, api: int, socks: int) -> Path:
    """The packaged config with its own ports, state and client identity."""
    config = json.loads(source.read_text(encoding="utf-8"))
    config["listen_api"] = f"127.0.0.1:{api}"
    config["socks_listen"] = f"127.0.0.1:{socks}"
    config["state_file"] = str(work / "state.json")
    config["client_id"] = f"release-smoke-{secrets.token_hex(8)}"
    egress = config.setdefault("session_egress", {}).setdefault("sing_box", {})
    egress.update(binary_path=str(sing_box), config_dir=str(work / "sing-box"),
                  local_listen="127.0.0.1:0", start_timeout_secs=15)
    target = work / "daemon.json"
    target.write_text(json.dumps(config), encoding="utf-8")
    target.chmod(0o600)
    return target


def config_from_gui(gui: Path, work: Path, seconds: int = 60) -> Path | None:
    """Let the desktop app create its config, check that it stays up, stop it."""
    home = work / "gui"
    home.mkdir()
    environment = {**os.environ, "WT_NATIVE_GUI_CONFIG_DIR": str(home),
                   "WT_NATIVE_GUI_LOG_FILE": str(home / "gui.log")}
    with (home / "output.log").open("wb") as log:
        app = subprocess.Popen([str(gui.resolve())], cwd=gui.resolve().parent, env=environment,
                               stdout=log, stderr=log)
        try:
            deadline = time.monotonic() + seconds
            while time.monotonic() < deadline and app.poll() is None and not (home / "daemon.json").exists():
                time.sleep(1)
            time.sleep(10)
            if app.poll() is not None:
                print("smoke: FAIL: the desktop app closed by itself")
                return None
            if not (home / "daemon.json").exists():
                print("smoke: FAIL: the desktop app did not write its config")
                return None
            print("smoke: the desktop app runs")
            return home / "daemon.json"
        finally:
            stop(app)


def stop(process: subprocess.Popen) -> None:
    if process.poll() is not None:
        return
    if os.name == "nt":
        subprocess.run(["taskkill", "/T", "/F", "/PID", str(process.pid)], capture_output=True, check=False)
    else:
        process.terminate()
    try:
        process.wait(15)
    except subprocess.TimeoutExpired:
        process.kill()


def call(api: int, path: str, body: dict | None = None, timeout: int = 100) -> dict:
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(f"http://127.0.0.1:{api}{path}", data=data,
                                     headers={"Content-Type": "application/json"})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(request, timeout=timeout) as response:
        return json.loads(response.read() or b"{}")


def curl(url: str, socks: int | None = None) -> str:
    command = ["curl", "-fsS", "--max-time", "40"]
    if socks is not None:
        command += ["--noproxy", "", "--socks5-hostname", f"127.0.0.1:{socks}"]
    done = subprocess.run([*command, url], capture_output=True, text=True, check=False)
    return done.stdout.strip() if done.returncode == 0 else ""


def wait_for_api(api: int, daemon: subprocess.Popen, seconds: int = 60) -> bool:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline and daemon.poll() is None:
        try:
            call(api, "/v1/status", timeout=5)
            return True
        except OSError:
            time.sleep(1)
    return False


def wait_for_nodes(api: int, seconds: int = 120) -> bool:
    """Exit nodes announce themselves some time after the daemon starts."""
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            if json.dumps(call(api, "/v1/nodes", timeout=10)).count('"node_id"'):
                return True
        except OSError:
            pass
        time.sleep(3)
    return False


def connect(api: int, node: str) -> str:
    try:
        return str(call(api, "/v1/session/connect", {"node_id": node}).get("state", ""))
    except urllib.error.HTTPError as error:
        return masked(json.loads(error.read() or b"{}").get("error", f"error {error.code}"))
    except OSError as error:
        return type(error).__name__


def masked(text: str) -> str:
    """Keep the words of an error, drop everything that looks like an identifier."""
    words = [word if re.fullmatch(r"[A-Za-z]{1,20}[,:;.]?", word) else "*" for word in text.split()]
    return " ".join(words)[:300]


def try_session(api: int, socks: int, node: str, direct: str) -> str:
    """Return an empty string when traffic leaves through the exit node."""
    state = connect(api, node)
    if state != "connected":
        return f"the session did not connect ({state})"
    through = curl(IP_URL, socks)
    if not through:
        return "connected, but no answer came through SOCKS"
    if through == direct:
        return "connected, but traffic left directly"
    if "Example Domain" not in curl(PAGE_URL, socks):
        return "connected, but the test page did not load"
    return ""


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--daemon", type=Path, required=True)
    parser.add_argument("--sing-box", type=Path, required=True)
    origin = parser.add_mutually_exclusive_group(required=True)
    origin.add_argument("--config", type=Path)
    origin.add_argument("--gui", type=Path)
    parser.add_argument("--attempts", type=int, default=6)
    parser.add_argument("--private-log", type=Path, help="keep the daemon log here; never upload it")
    args = parser.parse_args()

    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        work = Path(directory)
        api, socks = free_port(), free_port()
        source = args.config or config_from_gui(args.gui, work)
        if source is None:
            return 1
        config = isolated_config(source, work, args.sing_box.resolve(), api, socks)
        node = json.loads(config.read_text(encoding="utf-8")).get("preferred_node_id", "")
        with (args.private_log or work / "daemon.log").open("wb") as log:
            daemon = subprocess.Popen([str(args.daemon.resolve()), "-config", str(config), "-serve"],
                                      cwd=work, stdout=log, stderr=log)
            try:
                if not wait_for_api(api, daemon):
                    print("smoke: FAIL: the daemon did not start")
                    return 1
                print("smoke: the daemon answers")
                if not wait_for_nodes(api):
                    print("smoke: FAIL: no exit node was found")
                    return 1
                print("smoke: an exit node was found")
                direct = curl(IP_URL)
                for attempt in range(1, args.attempts + 1):
                    problem = try_session(api, socks, node, direct)
                    if not problem:
                        print("smoke: PASS: the page loads through the exit node")
                        return 0
                    print(f"smoke: attempt {attempt} of {args.attempts}: {problem}")
                    try:
                        call(api, "/v1/session/disconnect", {}, timeout=20)
                    except OSError:
                        pass
                    time.sleep(10)
                print("smoke: FAIL")
                return 1
            finally:
                try:
                    call(api, "/v1/session/disconnect", {}, timeout=10)
                except OSError:
                    pass
                stop(daemon)


if __name__ == "__main__":
    sys.exit(main())
