#!/usr/bin/env bash
# Build the "代理开关" macOS menu bar app.
# Usage: ./build.sh              # install to /Applications/代理开关.app
#        APP_DIR=... ./build.sh  # install to a custom location
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="代理开关"
APP_DIR="${APP_DIR:-/Applications/${APP_NAME}.app}"

if [ -e "$APP_DIR" ] && [ "$(basename "$APP_DIR")" != "${APP_NAME}.app" ]; then
  echo "Refusing to replace unexpected path: $APP_DIR" >&2
  exit 1
fi

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>ProxyToggle</string>
	<key>CFBundleIdentifier</key>
	<string>local.hangliu.proxy-toggle</string>
	<key>CFBundleName</key>
	<string>代理开关</string>
	<key>CFBundleDisplayName</key>
	<string>代理开关</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>13.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>LSMultipleInstancesProhibited</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.utilities</string>
</dict>
</plist>
PLIST

xcrun swiftc -O -swift-version 5 -target arm64-apple-macos13.0 main.swift \
  -framework Cocoa -framework ServiceManagement \
  -o "$APP_DIR/Contents/MacOS/ProxyToggle"

codesign --force --deep --sign - "$APP_DIR" >/dev/null
echo "Built: $APP_DIR"
