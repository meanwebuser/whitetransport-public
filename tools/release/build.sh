#!/usr/bin/env bash
# Build one release package: tools/release/build.sh <ubuntu|windows|macos|android> <output-dir>
#
# The same commands run in CI and on a developer's machine. Needs Go, Node,
# Python 3.11+, and per target: Wails and GTK (ubuntu), Wails (windows, also
# cross-built on Linux), Xcode and Wails (macos), Android SDK/NDK, JDK 21 and
# gomobile (android). Set WT_SKIP_NPM_CI=1 when node_modules is up to date.
set -euo pipefail

TARGET="${1:?usage: build.sh <ubuntu|windows|macos|android> <output-dir>}"
mkdir -p "${2:?output directory is required}"
OUT="$(cd "$2" && pwd)"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GUI="$ROOT/apps/native-gui"
VERSION="$(python3 "$ROOT/tools/release/version.py")"
COMMIT="$(git -C "$ROOT" rev-parse HEAD)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

SING_BOX_VERSION=1.13.14

# sing_box <official platform> <sha256 of the archive> <destination>
sing_box() {
  local name="sing-box-$SING_BOX_VERSION-$1" kind=tar.gz binary=sing-box
  [[ "$1" == windows-* ]] && kind=zip binary=sing-box.exe
  curl -fsSL --retry 3 -o "$WORK/$name.$kind" \
    "https://github.com/SagerNet/sing-box/releases/download/v$SING_BOX_VERSION/$name.$kind"
  python3 - "$WORK/$name.$kind" "$2" "$binary" "$3" <<'PY'
import hashlib, sys, tarfile, zipfile
from pathlib import Path

archive, expected, binary, target = Path(sys.argv[1]), sys.argv[2], sys.argv[3], Path(sys.argv[4])
if hashlib.sha256(archive.read_bytes()).hexdigest() != expected:
    raise SystemExit(f"{archive.name}: unexpected SHA-256")
if archive.suffix == ".zip":
    with zipfile.ZipFile(archive) as z:
        data = z.read(next(n for n in z.namelist() if n.endswith("/" + binary)))
else:
    with tarfile.open(archive) as t:
        data = t.extractfile(next(m for m in t.getmembers() if m.name.endswith("/" + binary))).read()
target.parent.mkdir(parents=True, exist_ok=True)
target.write_bytes(data)
target.chmod(0o755)
PY
}

# daemon <GOOS> <GOARCH> <destination>
daemon() {
  GOOS="$1" GOARCH="$2" CGO_ENABLED=0 go build -C "$ROOT/core/go" -trimpath -buildvcs=false \
    -ldflags "-s -w -X main.buildCommit=$COMMIT" -o "$3" ./cmd/whitetransportd
}

frontend() {
  [[ "${WT_SKIP_NPM_CI:-0}" == 1 ]] || npm --prefix "$ROOT" ci --ignore-scripts --no-audit --no-fund
  npm --prefix "$GUI" run typecheck
  npm --prefix "$GUI/frontend" run build
}

desktop_profile() { # <token-store destination> <daemon config destination>
  python3 "$ROOT/tools/release/client_profile.py" --token-store "$1" --desktop-config "$2"
}

build_ubuntu() {
  local dir="$WORK/ubuntu-x64"
  frontend
  (cd "$GUI" && wails build -s -clean -trimpath -tags webkit2_41)
  mkdir -p "$dir/resources"
  install -m 0755 "$GUI/build/bin/WhiteTransport" "$dir/WhiteTransport"
  daemon linux amd64 "$dir/whitetransportd"
  sing_box linux-amd64-glibc aae9172317c61760aae3dafcde889b2e51b7ea590c40d2b3c7ccdeae14b361b6 "$dir/resources/sing-box"
  desktop_profile "$dir/resources/token-store.json" "$dir/resources/daemon.json"
  tar -C "$WORK" --owner=0 --group=0 -czf "$OUT/WhiteTransport-ubuntu-x64-$VERSION.tar.gz" ubuntu-x64
}

build_windows() {
  local dir="$WORK/windows-x64"
  frontend
  (cd "$GUI" && wails build -s -clean -trimpath -platform windows/amd64)
  mkdir -p "$dir/resources"
  install -m 0755 "$GUI/build/bin/WhiteTransport.exe" "$dir/WhiteTransport.exe"
  daemon windows amd64 "$dir/whitetransportd.exe"
  bash "$GUI/scripts/fetch-wintun.sh" --destination "$dir/wintun.dll"
  sing_box windows-amd64 f580782c6dd10f7691c66cea1d7c421813c5fbf7e305d1ee7ce0c3a40d196341 "$dir/resources/sing-box.exe"
  desktop_profile "$dir/resources/token-store.json" "$dir/resources/daemon.json"
  tar -C "$WORK" --owner=0 --group=0 -czf "$OUT/WhiteTransport-windows-x64-$VERSION.tar.gz" windows-x64
}

build_macos() {
  local package="$WORK/package" app
  app="$package/WhiteTransport.app"
  # No credentials reach the Xcode and Wails build; they are added below.
  WT_NATIVE_GUI_PROVISIONING_ONLY=1 WT_MACOS_GOARCH=arm64 WT_BUILD_COMMIT="$COMMIT" \
    bash "$GUI/macos/scripts/build-source-only-wails-network-extension.sh" "$WORK/products"
  mkdir -p "$package"
  ditto "$GUI/build/bin/WhiteTransport.app" "$app"
  sing_box darwin-arm64 73e8967b0fc08e17bce4263ca56ebc394822401a16497a1c4e02316c888202ab "$app/Contents/MacOS/resources/sing-box"
  desktop_profile "$app/Contents/MacOS/resources/token-store.json" "$app/Contents/Resources/daemon.json"
  WT_MACOS_GOARCH=arm64 WT_ALLOW_CREDENTIALS=1 bash "$GUI/macos/scripts/verify-wails-bundle.sh" "$app"
  # An ad-hoc signature is not an Apple one: macOS still asks before the first
  # start. Without it Apple Silicon calls the changed app damaged.
  codesign --force --deep --sign - "$app"
  codesign --verify --deep --strict "$app"
  cp "$app/Contents/MacOS/resources/sing-box" "$package/sing-box-darwin-arm64"
  cp "$app/Contents/MacOS/whitetransportd" "$package/whitetransportd-darwin-arm64"
  daemon darwin amd64 "$package/whitetransportd-darwin-x64"
  sing_box darwin-amd64 5245d645e847f90bb708da74bc020ae078c28489690756419685c04f56b4e3bb "$package/sing-box-darwin-x64"
  ditto -c -k --sequesterRsrc "$package" "$OUT/WhiteTransport-macos-universal-$VERSION.zip"
}

build_android() {
  local app="$ROOT/apps/android/whitelist-bypass-client" libs relay
  libs="$app/app/src/main/jniLibs"
  [[ "${WT_SKIP_NPM_CI:-0}" == 1 ]] || npm --prefix "$ROOT" ci --ignore-scripts --no-audit --no-fund
  npm --prefix "$ROOT/apps/client-web" run build
  (cd "$ROOT/apps/client-web" && npx cap copy android)

  sing_box android-arm64 59a4d18a4108e2f2a1bd49ca547829112712123975092d4a4bf1f443b6f3d747 "$libs/arm64-v8a/libsingbox.so"
  sing_box android-arm f650977ff36f50ed59135ee8344c622ba737fbb9ff343b9e200fea246a81c181 "$libs/armeabi-v7a/libsingbox.so"
  sing_box android-amd64 b3a265a7e2dca1a5e77aaa666ad38a155be0d00c14f8b06bba35753f64b13da1 "$libs/x86_64/libsingbox.so"
  relay="$(cd "$ROOT/core/go" && go mod download && go list -m -f '{{.Dir}}' whitelist-bypass/relay)"
  for pair in arm64:arm64-v8a arm:armeabi-v7a amd64:x86_64; do
    GOOS=linux GOARCH="${pair%%:*}" CGO_ENABLED=0 go build -C "$relay" -trimpath -buildvcs=false \
      -ldflags='-s -w' -o "$libs/${pair##*:}/librelay.so" .
  done

  mkdir -p "$app/app/libs"
  (cd "$ROOT/core/go" && gomobile bind -target=android -androidapi 23 -ldflags=-checklinkname=0 \
    -o "$app/app/libs/wt-runtime.aar" ./mobile)
  mkdir -p "$WORK/notice/assets/third_party"
  cp "$ROOT/third_party/tun2socks/upstream/LICENSE" "$WORK/notice/assets/third_party/tun2socks-LICENSE.txt"
  (cd "$WORK/notice" && jar uf "$app/app/libs/wt-runtime.aar" assets/third_party/tun2socks-LICENSE.txt)

  python3 "$ROOT/tools/release/client_profile.py" --android-config "$app/app/src/main/assets/wt-runtime-config.json"
  (
    cd "$app"
    export WT_ANDROID_UNSIGNED=1 WT_USE_GO_RUNTIME_AAR=1 ALLOW_EMPTY_MOBILE_SECRETS=1 ALLOW_NO_AUTOUPDATE=1
    bash ./gradlew --no-daemon :app:testReleaseUnitTest :app:assembleRelease -Dkotlin.incremental=false
  )
  rm -f "$app/app/src/main/assets/wt-runtime-config.json"
  cp "$app/app/build/outputs/apk/release/app-release-unsigned.apk" "$OUT/WhiteTransport-android-$VERSION-unsigned.apk"
}

case "$TARGET" in
  ubuntu | windows | macos | android) "build_$TARGET" ;;
  *) echo "unknown target: $TARGET" >&2; exit 64 ;;
esac
ls -l "$OUT"
