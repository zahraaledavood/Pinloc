#!/bin/bash
set -e
APP_NAME="Pinloc"

killall "$APP_NAME" 2>/dev/null || true
rm -rf "/Applications/${APP_NAME}.app"
mkdir -p "/Applications/${APP_NAME}.app/Contents/MacOS"

swiftc -O -parse-as-library App.swift -o "/Applications/${APP_NAME}.app/Contents/MacOS/${APP_NAME}"
chmod +x "/Applications/${APP_NAME}.app/Contents/MacOS/${APP_NAME}"

cat << PLIST > "/Applications/${APP_NAME}.app/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key><string>com.personal.${APP_NAME}</string>
    <key>CFBundleVersion</key><string>1.0.0</string>
    <key>CFBundleShortVersionString</key><string>1.0.0</string>
    <key>CFBundleExecutable</key><string>${APP_NAME}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "/Applications/${APP_NAME}.app"
open "/Applications/${APP_NAME}.app"
echo "Built and launched ${APP_NAME}!"
