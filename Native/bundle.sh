#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
bash sparkle.sh
bash stream-sdk.sh
version=$(cat VERSION)
build=$(python3 release.py build)
swift build -c release
app="dist/naru studio.app"
resources="$app/Contents/Resources"
# Always assemble a clean product. Preserve the previous local build separately.
if [[ -d "$app" ]]; then
  prior="$(mktemp -d .build/bundle-previous.XXXXXX)"
  mv "$app" "$prior/"
fi
mkdir -p "$app/Contents/MacOS" "$resources" .build/Naru.iconset
mkdir -p "$app/Contents/Frameworks"
ditto .build/sparkle/Sparkle.framework "$app/Contents/Frameworks/Sparkle.framework"
cp .build/sparkle/LICENSE "$resources/Sparkle-LICENSE"
swift AppIcon.swift .build/Naru.iconset
iconutil -c icns .build/Naru.iconset -o "$resources/Naru.icns"
mkdir -p "$resources/licenses"
cp ../Workers/RLogWorker/resources/licenses/{openpilot,opendbc}-MIT.txt "$resources/licenses/"
cp .build/stream/{CapnProto,Zstandard}-LICENSE "$resources/licenses/"
cp THIRD_PARTY_NOTICES.md "$resources/"
cp .build/release/Naru "$app/Contents/MacOS/Naru"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>studio.narupilot.app</string>
<key>CFBundleExecutable</key><string>Naru</string>
<key>CFBundleName</key><string>naru studio</string>
<key>CFBundleDisplayName</key><string>naru studio</string>
<key>CFBundleVersion</key><string>$build</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>SUFeedURL</key><string>https://github.com/narupilot/studio/releases/latest/download/appcast.xml</string>
<key>SUPublicEDKey</key><string>$(cat sparkle.pub)</string>
<key>SUEnableAutomaticChecks</key><true/>
<key>SUAutomaticallyUpdate</key><true/>
<key>SUScheduledCheckInterval</key><integer>86400</integer>
<key>SUVerifyUpdateBeforeExtraction</key><true/>
<key>SURequireSignedFeed</key><true/>
<key>SURequireFeedBundleIdentifier</key><true/>
<key>SUSignedFeedFailureExpirationInterval</key><integer>0</integer>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>Naru</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
plutil -lint "$app/Contents/Info.plist"
identity="${DEVELOPER_ID:--}"
flags=(--force)
if [[ "$identity" != "-" ]]; then
  flags+=(--options runtime --timestamp)
fi
codesign -s "$identity" "${flags[@]}" "$app"
codesign --verify --strict --deep "$app"
bash check-bundle.sh "$app"
zip="dist/naru-studio-$version-arm64.zip"
ditto -c -k --keepParent "$app" "$zip"
if [[ -n "${NOTARY_PROFILE:-}" && "$identity" != "-" ]]; then
  xcrun notarytool submit "$zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  ditto -c -k --keepParent "$app" "$zip"
fi
