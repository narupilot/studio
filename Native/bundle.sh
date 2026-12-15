#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
app="dist/naru studio.app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/Naru "$app/Contents/MacOS/Naru"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>studio.narupilot.prototype</string>
<key>CFBundleExecutable</key><string>Naru</string>
<key>CFBundleName</key><string>naru studio</string>
<key>CFBundleDisplayName</key><string>naru studio</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
plutil -lint "$app/Contents/Info.plist"
codesign -s - --force "$app"
codesign --verify --strict "$app"
ditto -c -k --keepParent "$app" dist/naru-studio-M1.zip
