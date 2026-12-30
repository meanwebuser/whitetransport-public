#!/usr/bin/env bash
# Install an unsigned APK on the connected emulator with a throwaway key and
# check that the app starts and stays up.
set -euo pipefail
APK="${1:?usage: smoke-android.sh <unsigned.apk>}"
PACKAGE=com.meanwebuser.whitetransport
TOOLS="$(ls -d "$ANDROID_HOME"/build-tools/* | sort -V | tail -1)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

keytool -genkeypair -keystore "$WORK/test.jks" -storepass throwaway -alias test \
  -keyalg RSA -keysize 2048 -validity 2 -dname CN=test 2>/dev/null
"$TOOLS/zipalign" -p 4 "$APK" "$WORK/app.apk"
"$TOOLS/apksigner" sign --ks "$WORK/test.jks" --ks-pass pass:throwaway "$WORK/app.apk"
adb install "$WORK/app.apk"
adb logcat -c
adb shell monkey -p "$PACKAGE" -c android.intent.category.LAUNCHER 1 >/dev/null
sleep 25
if adb logcat -d -b crash | grep -q "$PACKAGE"; then
  echo "android smoke: FAIL: the app crashed"
  adb logcat -d -b crash | head -40
  exit 1
fi
adb shell pidof "$PACKAGE" >/dev/null || { echo "android smoke: FAIL: the app closed by itself"; exit 1; }
echo "android smoke: PASS: the app is installed and runs"
