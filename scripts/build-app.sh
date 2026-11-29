#!/bin/bash
# Package AgentsWidget.app — release build + minimal bundle + ad-hoc signing
# Version is derived from the latest git tag (v0.1.7 → 0.1.7) so a release
# zip can never carry a stale hand-edited version again.
set -euo pipefail
cd "$(dirname "$0")/.."

# CI checkouts are shallow and tagless — fetch tags first when possible,
# fall back to 0.0.0-dev so smoke builds still pass
if ! git rev-parse --git-dir >/dev/null 2>&1; then
  VERSION="0.0.0-dev"
else
  git fetch --tags --quiet 2>/dev/null || true
  VERSION=$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//') || true
  if [ -z "$VERSION" ]; then
    VERSION="0.0.0-dev"
    echo "warning: no git tag found — using $VERSION (tag releases before shipping zips)" >&2
  fi
fi
# Warn when HEAD is ahead of the tag (building unreleased changes)
if [ "$(git rev-list "$VERSION"..HEAD --count 2>/dev/null || echo 0)" -gt 0 ]; then
  echo "warning: HEAD is ahead of tag v$VERSION — zip will contain unreleased commits" >&2
fi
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
    <string>$(git rev-list HEAD --count)</string>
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
