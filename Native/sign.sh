#!/bin/bash
# CI wrapper. See naru-sign.md for the two build integration hooks.
set +x
set -euo pipefail
umask 077
if [[ $# -lt 1 ]]; then
  echo "Usage: $0 APP_PATH [--build COMMAND ...]" >&2
  exit 2
fi
app=$1
shift
: "${DEVELOPER_ID:?Set DEVELOPER_ID to the Developer ID Application identity}"
: "${SIGN_P12_BASE64:?Set SIGN_P12_BASE64 to the base64 PKCS#12 certificate}"
: "${SIGN_P12_PASSWORD:?Set SIGN_P12_PASSWORD}"
tmp=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/naru-sign.XXXXXXXX")
keychain="$tmp/signing.keychain-db"
keypass=$(openssl rand -hex 24)
old_keychains=()
changed=0
cleanup() {
  set +e
  if [[ $changed == 1 ]]; then
    security list-keychains -d user -s "${old_keychains[@]}" >/dev/null 2>&1
  fi
  security delete-keychain "$keychain" >/dev/null 2>&1
  rm -rf -- "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
while IFS= read -r line; do
  [[ -n "$line" ]] && old_keychains+=("$line")
done < <(security list-keychains -d user | sed -E 's/^[[:space:]]*"//; s/"[[:space:]]*$//')
if [[ ${#old_keychains[@]} == 0 ]]; then
  echo "Cannot save the existing keychain search list" >&2
  exit 1
fi
security create-keychain -p "$keypass" "$keychain"
security set-keychain-settings -lut 21600 "$keychain"
security unlock-keychain -p "$keypass" "$keychain"
printf '%s' "$SIGN_P12_BASE64" | /usr/bin/base64 -D > "$tmp/cert.p12"
security import "$tmp/cert.p12" -k "$keychain" -P "$SIGN_P12_PASSWORD" -T /usr/bin/codesign >/dev/null
rm -f "$tmp/cert.p12"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keypass" "$keychain" >/dev/null
changed=1
security list-keychains -d user -s "$keychain" "${old_keychains[@]}"
if ! security find-identity -v -p codesigning "$keychain" | grep -F -- "$DEVELOPER_ID" >/dev/null; then
  echo "Requested signing identity is missing from the temporary keychain" >&2
  exit 1
fi
export NARU_SIGN_IDENTITY="$DEVELOPER_ID"
if [[ $# -gt 0 ]]; then
  [[ $1 == --build && $# -gt 1 ]] || { echo "Expected --build COMMAND" >&2; exit 2; }
  shift
  # Build the PyInstaller payload with the real identity. Defer app signing.
  NARU_DEFER_SIGN=1 DEVELOPER_ID=- NOTARY_PROFILE= "$@"
fi
[[ -d "$app/Contents" ]] || { echo "App bundle missing: $app" >&2; exit 1; }
sign_code() {
  codesign --force --options runtime --timestamp --sign "$NARU_SIGN_IDENTITY" \
    --preserve-metadata=entitlements "$1"
}
# Sign Mach-O leaves first, then nested code bundles in depth-first order.
# Do not follow framework symlinks.
while IFS= read -r -d '' item; do
  case "$(/usr/bin/file -b "$item")" in
    *Mach-O*) sign_code "$item" ;;
  esac
done < <(find "$app/Contents" -type f -print0)
while IFS= read -r -d '' item; do
  sign_code "$item"
done < <(find "$app/Contents" -depth -type d \( -name '*.xpc' -o -name '*.app' -o -name '*.framework' \) -print0)
if [[ -n "${NARU_APP_ENTITLEMENTS:-}" ]]; then
  codesign --force --options runtime --timestamp --sign "$NARU_SIGN_IDENTITY" \
    --entitlements "$NARU_APP_ENTITLEMENTS" "$app"
else
  sign_code "$app"
fi
codesign --verify --deep --strict --verbose=2 "$app"
zip=${NARU_SIGN_ZIP:-"$(dirname "$app")/naru-studio.zip"}
mkdir -p "$(dirname "$zip")"
archive="$tmp/release.zip"
ditto -c -k --keepParent "$app" "$archive"
if [[ ${NOTARIZE:-0} == 1 ]]; then
  : "${APPLE_ID:?Set APPLE_ID}"
  : "${APPLE_TEAM_ID:?Set APPLE_TEAM_ID}"
  : "${APPLE_APP_SPECIFIC_PASSWORD:?Set APPLE_APP_SPECIFIC_PASSWORD}"
  xcrun notarytool store-credentials naru-ci --keychain "$keychain" \
    --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_SPECIFIC_PASSWORD"
  xcrun notarytool submit "$archive" --keychain "$keychain" --keychain-profile naru-ci \
    --wait --output-format json > "$tmp/notary.json"
  status=$(/usr/bin/plutil -extract status raw -o - "$tmp/notary.json")
  [[ "$status" == Accepted ]] || { echo "Notarization status: $status" >&2; exit 1; }
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  ditto -c -k --keepParent "$app" "$archive"
fi
mv -f -- "$archive" "$zip"
echo "Signed archive: $zip"
