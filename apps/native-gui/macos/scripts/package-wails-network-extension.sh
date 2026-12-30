#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "usage: $0 --source-only <Wails.app> <xcode-products-dir>" >&2
  echo "       $0 --credentialed <Wails.app> <xcode-products-dir> <daemon-binary> <token-store-json> <sing-box>" >&2
  echo "       $0 --unsigned-direct <Wails.app> <xcode-products-dir> <daemon-binary> <token-store-json> <sing-box>" >&2
}

PACKAGE_MODE=""
DAEMON_SOURCE=""
TOKEN_STORE_SOURCE=""
SINGBOX_SOURCE=""
CLIENT_TELEMETRY_TOKEN_REF="${WT_MACOS_CLIENT_TELEMETRY_TOKEN_REF:-}"
CLIENT_TELEMETRY_ADMIN_URL="${WT_MACOS_CLIENT_TELEMETRY_ADMIN_URL:-}"
if [[ -n "$CLIENT_TELEMETRY_TOKEN_REF" && -z "$CLIENT_TELEMETRY_ADMIN_URL" ]]; then
  echo "WT_MACOS_CLIENT_TELEMETRY_TOKEN_REF requires WT_MACOS_CLIENT_TELEMETRY_ADMIN_URL" >&2
  exit 64
fi
FILTERED_TOKEN_STORE=""
SIDECAR_BUILD_DIR=""

cleanup_package_temps() {
  [[ -n "$FILTERED_TOKEN_STORE" ]] && rm -f "$FILTERED_TOKEN_STORE"
  [[ -n "$SIDECAR_BUILD_DIR" ]] && rm -rf "$SIDECAR_BUILD_DIR"
}
trap cleanup_package_temps EXIT
if [[ $# -eq 3 && "$1" == "--source-only" ]]; then
  PACKAGE_MODE=source-only
  APP_PATH="$2"
  PRODUCTS_DIR="$3"
  DAEMON_SOURCE="${WT_DAEMON_SOURCE:-}"
elif [[ $# -eq 6 && ( "$1" == "--credentialed" || "$1" == "--unsigned-direct" ) ]]; then
  PACKAGE_MODE="${1#--}"
  APP_PATH="$2"
  PRODUCTS_DIR="$3"
  DAEMON_SOURCE="$4"
  TOKEN_STORE_SOURCE="$5"
  SINGBOX_SOURCE="$6"
  for exact_path in "$APP_PATH" "$PRODUCTS_DIR" "$DAEMON_SOURCE" "$TOKEN_STORE_SOURCE" "$SINGBOX_SOURCE"; do
    if [[ "$exact_path" != /* ]]; then
      echo "credentialed mode requires absolute paths: $exact_path" >&2
      exit 64
    fi
  done
  test -x "$DAEMON_SOURCE"
  test -f "$TOKEN_STORE_SOURCE"
  test -x "$SINGBOX_SOURCE"
else
  usage
  exit 64
fi

if [[ -n "$DAEMON_SOURCE" ]]; then
  if [[ "$DAEMON_SOURCE" != /* ]]; then
    echo "daemon source must be an absolute path: $DAEMON_SOURCE" >&2
    exit 64
  fi
  test -x "$DAEMON_SOURCE"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/resolve-darwin-architecture.sh
source "$SCRIPT_DIR/lib/resolve-darwin-architecture.sh"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WT_MACOS_GOARCH="$(wt_resolve_darwin_goarch)"
export WT_MACOS_GOARCH
FRAMEWORK_SOURCE="$PRODUCTS_DIR/WhiteTransportMacOS.framework"
APPEX_SOURCE="$PRODUCTS_DIR/WhiteTransportPacketTunnel.appex"
FRAMEWORK_DESTINATION="$APP_PATH/Contents/Frameworks/WhiteTransportMacOS.framework"
APPEX_DESTINATION="$APP_PATH/Contents/PlugIns/WhiteTransportPacketTunnel.appex"
NOTICE_DESTINATION="$APP_PATH/Contents/Resources/third-party-notices/xjasonlyu-tun2socks-MIT.txt"
RESOURCES_DESTINATION="$APP_PATH/Contents/Resources"
DAEMON_CONFIG_DESTINATION="$RESOURCES_DESTINATION/daemon.json"
PROBE_LAUNCHD_DESTINATION="$APP_PATH/Contents/Library/LaunchDaemons"
MACOS_DAEMON_DESTINATION="$APP_PATH/Contents/MacOS/whitetransportd"
MACOS_TOKEN_STORE_DESTINATION="$APP_PATH/Contents/MacOS/resources/token-store.json"
MACOS_SINGBOX_DESTINATION="$APP_PATH/Contents/MacOS/resources/sing-box"
MACOS_CLIENT_TELEMETRY_DESTINATION="$APP_PATH/Contents/MacOS/resources/client-telemetry.json"

test -x "$APP_PATH/Contents/MacOS/WhiteTransport"
test -d "$FRAMEWORK_SOURCE"
if [[ "$PACKAGE_MODE" != "unsigned-direct" ]]; then
  test -d "$APPEX_SOURCE"
fi
test -f "$REPO_ROOT/third_party/tun2socks/upstream/LICENSE"

# Source-only is credential-free, not daemon-free: the managed GUI still needs
# the runtime executable in the bundle. The build script supplies the exact
# daemon path; a direct invocation fails verification if it omits one.
rm -f "$MACOS_TOKEN_STORE_DESTINATION" "$MACOS_SINGBOX_DESTINATION" "$MACOS_CLIENT_TELEMETRY_DESTINATION" "$DAEMON_CONFIG_DESTINATION"
if [[ -n "$DAEMON_SOURCE" ]]; then
  mkdir -p "$(dirname "$MACOS_DAEMON_DESTINATION")"
  cp "$DAEMON_SOURCE" "$MACOS_DAEMON_DESTINATION"
  chmod 755 "$MACOS_DAEMON_DESTINATION"
else
  # A source-only postprocess may be rerun over an already built bundle. Keep
  # its daemon unless the caller explicitly supplies a replacement; removing
  # it would make the verifier reject an otherwise valid credential-free app.
  :
fi
mkdir -p "$(dirname "$FRAMEWORK_DESTINATION")" "$(dirname "$NOTICE_DESTINATION")"
rm -rf "$FRAMEWORK_DESTINATION"
cp -R "$FRAMEWORK_SOURCE" "$FRAMEWORK_DESTINATION"
if [[ "$PACKAGE_MODE" == "unsigned-direct" ]]; then
  # The default runtime uses the self-contained direct helper, not the opt-in
  # Network Extension. Remove stale extension artifacts on a package rebuild.
  rm -rf "$APPEX_DESTINATION"
else
  mkdir -p "$(dirname "$APPEX_DESTINATION")"
  rm -rf "$APPEX_DESTINATION"
  cp -R "$APPEX_SOURCE" "$APPEX_DESTINATION"
fi
cp "$REPO_ROOT/third_party/tun2socks/upstream/LICENSE" "$NOTICE_DESTINATION"

if [[ "$PACKAGE_MODE" == "credentialed" || "$PACKAGE_MODE" == "unsigned-direct" ]]; then
  mkdir -p "$(dirname "$MACOS_TOKEN_STORE_DESTINATION")"
  cp "$DAEMON_SOURCE" "$MACOS_DAEMON_DESTINATION"
  chmod 755 "$MACOS_DAEMON_DESTINATION"
  FILTERED_TOKEN_STORE="$(mktemp "${TMPDIR:-/tmp}/wt-macos-client-store.json.XXXXXX")"
  FILTER_ARGS=()
  if [[ -n "$CLIENT_TELEMETRY_TOKEN_REF" ]]; then
    FILTER_ARGS+=(--include-token-id "$CLIENT_TELEMETRY_TOKEN_REF")
  fi
  python3 "$REPO_ROOT/ops/config/filter-client-token-store.py" "$TOKEN_STORE_SOURCE" "$FILTERED_TOKEN_STORE" "${FILTER_ARGS[@]}"
  cp "$FILTERED_TOKEN_STORE" "$MACOS_TOKEN_STORE_DESTINATION"
  chmod 600 "$MACOS_TOKEN_STORE_DESTINATION"
  if [[ -n "$CLIENT_TELEMETRY_TOKEN_REF" ]]; then
    python3 - "$MACOS_CLIENT_TELEMETRY_DESTINATION" "$CLIENT_TELEMETRY_ADMIN_URL" "$CLIENT_TELEMETRY_TOKEN_REF" <<'PY'
import json
import pathlib
import sys

destination, admin_url, token_ref = map(str, sys.argv[1:])
pathlib.Path(destination).write_text(json.dumps({
    "enabled": True,
    "admin_url": admin_url,
    "token_ref": token_ref,
    "register_path": "/api/client-telemetry",
    "heartbeat_path": "/api/client-telemetry",
    "interval_seconds": 15,
}, sort_keys=True) + "\n", encoding="utf-8")
PY
    chmod 600 "$MACOS_CLIENT_TELEMETRY_DESTINATION"
  fi
  mkdir -p "$RESOURCES_DESTINATION"
  python3 - "$DAEMON_CONFIG_DESTINATION" "$REPO_ROOT" "$FILTERED_TOKEN_STORE" <<'PY'
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(sys.argv[2]) / "ops" / "config"))
from bootstrap_secret import read_bootstrap_secret

payload = {
  "role": "client",
  "token_store": json.loads(Path(sys.argv[3]).read_text(encoding="utf-8")),
}
secret = read_bootstrap_secret()
if secret is not None:
    payload["bootstrap_secret"] = secret
json.dump(payload, open(sys.argv[1], "w", encoding="utf-8"), indent=2)
with open(sys.argv[1], "a", encoding="utf-8") as handle:
    handle.write("\n")
PY
  rm -f "$FILTERED_TOKEN_STORE"
  FILTERED_TOKEN_STORE=""
  chmod 600 "$DAEMON_CONFIG_DESTINATION"
  cp "$SINGBOX_SOURCE" "$MACOS_SINGBOX_DESTINATION"
  chmod 755 "$MACOS_SINGBOX_DESTINATION"
fi

# The direct backend is intentionally self-contained. Build both sidecars for
# the target architecture and place them in Contents/Resources so the GUI can
# copy them to the console user's Application Support bin on first use.
SIDECAR_BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/wt-direct-sidecars.XXXXXX")"
DIRECT_HELPER_SOURCE="${WT_DIRECT_HELPER_SOURCE:-}"
TUN2SOCKS_SOURCE="${WT_TUN2SOCKS_SOURCE:-}"
ROOM_AUTH_HELPER_SOURCE="${WT_ROOM_AUTH_HELPER_SOURCE:-}"
GO_BIN="${WT_GO_BIN:-}"
if [[ -z "$DIRECT_HELPER_SOURCE" || -z "$TUN2SOCKS_SOURCE" ]]; then
  if [[ -z "$GO_BIN" ]] && command -v go >/dev/null 2>&1; then
    GO_BIN="$(command -v go)"
  elif [[ -z "$GO_BIN" && -x /usr/local/go/bin/go ]]; then
    # Non-interactive SSH sessions on the build Mac do not always source the
    # shell profile that adds the standard Go installer path.
    GO_BIN=/usr/local/go/bin/go
  fi
  if [[ -z "$GO_BIN" ]]; then
    echo "macOS Wails packaging requires Go (set WT_GO_BIN or install /usr/local/go/bin/go)" >&2
    exit 70
  fi
  if [[ ! -x "$GO_BIN" ]]; then
    echo "configured Go binary is not executable: $GO_BIN" >&2
    exit 70
  fi
fi
if [[ -z "$DIRECT_HELPER_SOURCE" ]]; then
  (cd "$REPO_ROOT/apps/native-gui/macos/direct-helper" && GOOS=darwin GOARCH="$WT_MACOS_GOARCH" CGO_ENABLED=0 "$GO_BIN" build -trimpath -o "$SIDECAR_BUILD_DIR/direct-helper" .)
  DIRECT_HELPER_SOURCE="$SIDECAR_BUILD_DIR/direct-helper"
fi
if [[ -z "$TUN2SOCKS_SOURCE" ]]; then
  (cd "$REPO_ROOT/third_party/tun2socks/upstream" && GOOS=darwin GOARCH="$WT_MACOS_GOARCH" CGO_ENABLED=0 "$GO_BIN" build -trimpath -ldflags='-s -w' -o "$SIDECAR_BUILD_DIR/tun2socks" .)
  TUN2SOCKS_SOURCE="$SIDECAR_BUILD_DIR/tun2socks"
fi
for sidecar in direct-helper tun2socks; do
  if [[ "$sidecar" == "direct-helper" ]]; then
    source_var=DIRECT_HELPER_SOURCE
  else
    source_var=TUN2SOCKS_SOURCE
  fi
  source_path="${!source_var}"
  test -f "$source_path"
  mkdir -p "$RESOURCES_DESTINATION"
  cp "$source_path" "$RESOURCES_DESTINATION/$sidecar"
  chmod 755 "$RESOURCES_DESTINATION/$sidecar"
  test -x "$RESOURCES_DESTINATION/$sidecar"
done

# RoomAuthHelper owns an ephemeral non-persistent WKWebView session. It is a
# GUI resource rather than a privileged sidecar, and it is built only on macOS.
if [[ -z "$ROOM_AUTH_HELPER_SOURCE" ]]; then
  command -v swiftc >/dev/null 2>&1 || { echo "macOS Wails packaging requires swiftc for RoomAuthHelper" >&2; exit 70; }
  bash "$REPO_ROOT/apps/native-gui/macos/room-auth-helper/build-room-auth-helper.sh" "$SIDECAR_BUILD_DIR/RoomAuthHelper" >/dev/null
  ROOM_AUTH_HELPER_SOURCE="$SIDECAR_BUILD_DIR/RoomAuthHelper"
fi
test -f "$ROOM_AUTH_HELPER_SOURCE"
mkdir -p "$RESOURCES_DESTINATION"
cp "$ROOM_AUTH_HELPER_SOURCE" "$RESOURCES_DESTINATION/RoomAuthHelper"
chmod 755 "$RESOURCES_DESTINATION/RoomAuthHelper"
test -x "$RESOURCES_DESTINATION/RoomAuthHelper"

# The SMAppService probe is a signed app-bundled LaunchDaemon. Linux source-
# only packaging keeps the immutable plist for topology checks; the helper
# executable is built on macOS (or supplied explicitly for CI packaging).
if [[ "$PACKAGE_MODE" == "unsigned-direct" ]]; then
  rm -rf "$PROBE_LAUNCHD_DESTINATION"
else
  mkdir -p "$PROBE_LAUNCHD_DESTINATION"
  cp "$REPO_ROOT/apps/native-gui/macos/direct-helper/com.meanwebuser.whitetransport.net-helper.plist" "$PROBE_LAUNCHD_DESTINATION/"
  if [[ -n "${WT_SMAPP_HELPER_SOURCE:-}" ]]; then
    if [[ "$(uname -s)" != "Darwin" ]]; then
      echo "refusing arbitrary SMAppService helper source without macOS codesign verification" >&2
      exit 69
    fi
    cp "$WT_SMAPP_HELPER_SOURCE" "$PROBE_LAUNCHD_DESTINATION/com.meanwebuser.whitetransport.net-helper"
  elif [[ "$(uname -s)" == "Darwin" && -n "${WT_SMAPP_SIGNING_IDENTITY:-}" ]]; then
    "$REPO_ROOT/apps/native-gui/macos/direct-helper/build-probe-helper.sh" "$PROBE_LAUNCHD_DESTINATION/com.meanwebuser.whitetransport.net-helper"
  elif [[ "$(uname -s)" == "Darwin" ]]; then
    echo "[package-wails-network-extension] SMAppService helper deferred to signed build (set WT_SMAPP_SIGNING_IDENTITY)" >&2
  else
    echo "[package-wails-network-extension] SMAppService helper executable deferred to macOS build host" >&2
  fi
  if [[ -f "$PROBE_LAUNCHD_DESTINATION/com.meanwebuser.whitetransport.net-helper" ]]; then
    chmod 755 "$PROBE_LAUNCHD_DESTINATION/com.meanwebuser.whitetransport.net-helper"
  fi
  if [[ "$(uname -s)" == "Darwin" && -f "$PROBE_LAUNCHD_DESTINATION/com.meanwebuser.whitetransport.net-helper" ]]; then
    "$SCRIPT_DIR/verify-smappservice-bundle.sh" "$APP_PATH"
  fi
fi

if [[ "$PACKAGE_MODE" == "credentialed" || "$PACKAGE_MODE" == "unsigned-direct" ]]; then
  if [[ "$PACKAGE_MODE" == "unsigned-direct" ]]; then
    WT_ALLOW_CREDENTIALS=1 "$SCRIPT_DIR/verify-wails-bundle.sh" --unsigned-direct "$APP_PATH"
  else
    WT_ALLOW_CREDENTIALS=1 "$SCRIPT_DIR/verify-wails-bundle.sh" "$APP_PATH"
  fi
else
  "$SCRIPT_DIR/verify-wails-bundle.sh" "$APP_PATH"
fi
