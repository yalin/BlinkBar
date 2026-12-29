#!/bin/sh
# Builds "Blink Bar.app" in this folder, signed for this Mac only.
set -eu
cd "$(dirname "$0")"

swift build -c release --product BlinkBar
app="Blink Bar.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/BlinkBar" "$app/Contents/MacOS/BlinkBar"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>BlinkBar</string>
    <key>CFBundleIdentifier</key><string>local.blinkbar</string>
    <key>CFBundleName</key><string>Blink Bar</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign - "$app"
echo "Built: $PWD/$app"
