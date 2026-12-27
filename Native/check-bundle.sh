#!/bin/bash
# Can be run on an unpacked CI artifact or on the locally built product.
set -euo pipefail
app="$(cd "$1" && pwd)"
cd "$(dirname "$0")"
info="$app/Contents/Info.plist"
bin="$app/Contents/MacOS/Naru"
codesign --verify --deep --strict "$app"
# Xcode 26 parses every argument following -verify_arch as a CPU type.
lipo "$bin" -verify_arch arm64
test "$(plutil -extract CFBundleIdentifier raw -o - "$info")" = studio.narupilot.app
test "$(plutil -extract CFBundleShortVersionString raw -o - "$info")" = "$(cat VERSION)"
test "$(plutil -extract CFBundleVersion raw -o - "$info")" = "$(python3 release.py build)"
test "$(plutil -extract LSMinimumSystemVersion raw -o - "$info")" = 26.0
test "$(plutil -extract SUPublicEDKey raw -o - "$info")" = "$(cat sparkle.pub)"
test "$(plutil -extract SUFeedURL raw -o - "$info")" = https://github.com/narupilot/studio/releases/latest/download/appcast.xml
for key in SUVerifyUpdateBeforeExtraction SURequireSignedFeed SURequireFeedBundleIdentifier; do
  test "$(plutil -extract "$key" raw -o - "$info")" = true
done
test "$(plutil -extract SUSignedFeedFailureExpirationInterval raw -o - "$info")" = 0
test -s "$app/Contents/Resources/Naru.icns"
test -s "$app/Contents/Resources/THIRD_PARTY_NOTICES.md"
test ! -e "$app/Contents/Resources/naru-decoder"
for file in CapnProto-LICENSE Zstandard-LICENSE openpilot-MIT.txt opendbc-MIT.txt; do
  test -s "$app/Contents/Resources/licenses/$file"
done
# A release must resolve Sparkle inside the bundle, never from a build tree.
rpaths=$(otool -l "$bin" | awk '/cmd LC_RPATH$/{getline; getline; print $2}')
grep -Fxq '@executable_path/../Frameworks' <<<"$rpaths"
if grep -E '^/' <<<"$rpaths"; then
  echo "Unexpected absolute framework search path" >&2
  exit 1
fi
libraries=$(otool -L "$bin")
if grep -Ei '^[[:space:]]+(/opt/|/usr/local/|/Users/|/private/|.*python)' <<<"$libraries"; then
  echo "Unexpected development runtime dependency" >&2
  exit 1
fi
