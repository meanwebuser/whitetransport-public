#!/usr/bin/env bash
# Sign the APK with the release key from ANDROID_KEYSTORE_BASE64 and
# ANDROID_KEYSTORE_PASSWORD. Without the key the APK stays unsigned.
set -euo pipefail
APK="${1:?usage: sign-android.sh <unsigned.apk>}"
# Android installs updates only with this same key, so check it every time.
CERTIFICATE=e3f4e8d1d1e014dcbb40318315912582b98f006da3d85b0efb4fec797896b5a9

if [[ -z "${ANDROID_KEYSTORE_BASE64:-}" || -z "${ANDROID_KEYSTORE_PASSWORD:-}" ]]; then
  echo "::warning::No Android release key: the APK stays unsigned and cannot be installed as is."
  exit 0
fi
TOOLS="$(ls -d "$ANDROID_HOME"/build-tools/* | sort -V | tail -1)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
(umask 077 && base64 -d <<<"$ANDROID_KEYSTORE_BASE64" > "$WORK/release.keystore")

SIGNED="${APK%-unsigned.apk}.apk"
"$TOOLS/zipalign" -p 4 "$APK" "$SIGNED"
"$TOOLS/apksigner" sign --ks "$WORK/release.keystore" --ks-key-alias whitetransport \
  --ks-pass env:ANDROID_KEYSTORE_PASSWORD --v1-signing-enabled false "$SIGNED"
"$TOOLS/apksigner" verify --print-certs "$SIGNED" | grep -q "SHA-256 digest: $CERTIFICATE" ||
  { echo "the APK is signed with an unexpected key" >&2; exit 1; }
rm "$APK"
echo "signed $(basename "$SIGNED")"
