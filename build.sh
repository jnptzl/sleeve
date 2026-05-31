#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Build, sign, and install the app. One command does everything.
# To rename the app, change NAME / BUNDLE_ID below and re-run.
set -e
cd "$(dirname "$0")"

NAME="Sleeve"
BUNDLE_ID="com.0xjean.sleeve"
VERSION="1.0"

APP="/Applications/${NAME}.app"
EXEC="$(echo "$NAME" | tr -d ' ')"   # executable name, no spaces

echo "▸ Generating icon…"
if [ ! -f AppIcon.icns ] || [ icon.swift -nt AppIcon.icns ]; then
  swiftc -O -o /tmp/_icongen icon.swift && /tmp/_icongen
  iconutil -c icns /tmp/AppIcon.iconset -o AppIcon.icns
fi

echo "▸ Building bundle: $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -o "$APP/Contents/MacOS/$EXEC" app.swift
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>               <string>${NAME}</string>
	<key>CFBundleDisplayName</key>        <string>${NAME}</string>
	<key>CFBundleIdentifier</key>         <string>${BUNDLE_ID}</string>
	<key>CFBundleExecutable</key>         <string>${EXEC}</string>
	<key>CFBundleIconFile</key>           <string>AppIcon</string>
	<key>CFBundlePackageType</key>        <string>APPL</string>
	<key>CFBundleShortVersionString</key> <string>${VERSION}</string>
	<key>CFBundleVersion</key>            <string>${VERSION}</string>
	<key>LSUIElement</key>                <true/>
	<key>LSMinimumSystemVersion</key>     <string>13.0</string>
	<key>NSHighResolutionCapable</key>    <true/>
	<key>NSAppleEventsUsageDescription</key>
	<string>${NAME} reads the album of the track playing in Music so it can set the cover as your wallpaper.</string>
</dict>
</plist>
EOF

echo "▸ Signing (ad-hoc)…"
codesign --force --deep --sign - "$APP"

echo "✓ Installed $APP"
echo "  Run:  open \"$APP\""
