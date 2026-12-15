#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
app="dist/naru studio.app"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources" .build/Naru.iconset
swift AppIcon.swift .build/Naru.iconset
iconutil -c icns .build/Naru.iconset -o "$resources/Naru.icns"
if [[ -z "${NARU_DECODER:-}" ]]; then
  bash Decoder/build.sh "$PWD/.build/decoder"
  NARU_DECODER="$PWD/.build/decoder/naru-decoder"
fi
cp "$NARU_DECODER" "$resources/naru-decoder"
cp -R ../Workers/RLogWorker/resources/licenses "$resources/"
cp ../Workers/RLogWorker/THIRD_PARTY_NOTICES.md "$resources/"
cp .build/release/Naru "$app/Contents/MacOS/Naru"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>studio.narupilot.app</string>
<key>CFBundleExecutable</key><string>Naru</string>
<key>CFBundleName</key><string>naru studio</string>
<key>CFBundleDisplayName</key><string>naru studio</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>0.2.0</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>Naru</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
plutil -lint "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "${GITHUB_RUN_ID:-1}" "$app/Contents/Info.plist"
identity="${DEVELOPER_ID:--}"
flags=(--force)
if [[ "$identity" != "-" ]]; then
  flags+=(--options runtime --timestamp)
fi
codesign -s "$identity" "${flags[@]}" "$resources/naru-decoder"
codesign -s "$identity" "${flags[@]}" "$app"
codesign --verify --strict --deep "$app"
"$resources/naru-decoder" --help >/dev/null
zip=dist/naru-studio.zip
ditto -c -k --keepParent "$app" "$zip"
if [[ -n "${NOTARY_PROFILE:-}" && "$identity" != "-" ]]; then
  xcrun notarytool submit "$zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  ditto -c -k --keepParent "$app" "$zip"
fi
