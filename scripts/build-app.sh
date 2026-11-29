#!/bin/bash
# Package AgentsWidget.app — release build + minimal bundle + ad-hoc signing
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=0.9.0
swift build -c release

APP=build/AgentsWidget.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

cp .build/release/AgentsWidget "$APP/Contents/MacOS/AgentsWidget"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.wezchow.agents-widget</string>
    <key>CFBundleName</key>
    <string>Agents Widget</string>
    <key>CFBundleDisplayName</key>
    <string>Agents Widget</string>
    <key>CFBundleExecutable</key>
    <string>AgentsWidget</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>10</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

codesign --force --sign - "$APP" >/dev/null 2>&1
echo "✓ Built: $APP"
echo "  Install: cp -R $APP ~/Applications/ && open ~/Applications/AgentsWidget.app"
