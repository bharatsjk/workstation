#!/bin/bash
# Builds dist/Workstation.app (release, ad-hoc signed for this Mac) and a zip beside it. Installs nothing.
set -euo pipefail
source "$(dirname "$0")/env.sh"
VERSION=$(sed -n 's/^let appVersion = "\(.*\)"/\1/p' Sources/Workstation/Shell.swift)
NAME="${APP_NAME:-Workstation}"; APP="dist/$NAME.app"
swift build -c release --product Workstation -j "$JOBS"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/Workstation" "$APP/Contents/MacOS/Workstation"
strip -x "$APP/Contents/MacOS/Workstation" 2>/dev/null || true
cp -R Resources/Fonts "$APP/Contents/Resources/"; cp CHANGELOG.md "$APP/Contents/Resources/"
ICON=$(mktemp -d); swift scripts/icon.swift "$ICON/AppIcon.iconset"; iconutil -c icns "$ICON/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"; rm -rf "$ICON"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Workstation</string>
<key>CFBundleIdentifier</key><string>app.workstation.local</string>
<key>CFBundleName</key><string>$NAME</string><key>CFBundleDisplayName</key><string>$NAME</string>
<key>CFBundleIconFile</key><string>AppIcon</string><key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string><key>CFBundleVersion</key><string>$(git rev-list --count HEAD 2>/dev/null || echo 1)</string>
<key>LSMinimumSystemVersion</key><string>26.0</string><key>LSUIElement</key><true/><key>NSHighResolutionCapable</key><true/>
<key>NSMicrophoneUsageDescription</key><string>Records or meters the input you choose, only while you ask it to.</string>
<key>NSAudioCaptureUsageDescription</key><string>Adjusts or records app audio, only while you ask it to.</string>
<key>NSCameraUsageDescription</key><string>Shows the camera in recordings you start.</string>
<key>NSCalendarsFullAccessUsageDescription</key><string>Shows today’s events in your agenda.</string>
<key>NSRemindersFullAccessUsageDescription</key><string>Shows and completes reminders in your agenda.</string>
<key>NSAppleEventsUsageDescription</key><string>Changes appearance, Dock or power settings after you confirm.</string>
<key>NSLocalNetworkUsageDescription</key><string>Finds and sends files to devices you pair, only while transfer is on.</string>
<key>NSBluetoothAlwaysUsageDescription</key><string>Shows connected Bluetooth devices.</string>
<key>NSLocationWhenInUseUsageDescription</key><string>macOS requires this to show the Wi-Fi network name.</string>
<key>NSBonjourServices</key><array><string>_wsxfer._tcp</string></array>
<key>NSServices</key><array>
<dict><key>NSMessage</key><string>compressFiles</string><key>NSPortName</key><string>$NAME</string><key>NSMenuItem</key><dict><key>default</key><string>Compress with $NAME</string></dict><key>NSSendFileTypes</key><array><string>public.item</string></array></dict>
<dict><key>NSMessage</key><string>extractArchives</string><key>NSPortName</key><string>$NAME</string><key>NSMenuItem</key><dict><key>default</key><string>Extract with $NAME</string></dict><key>NSSendFileTypes</key><array><string>public.archive</string></array></dict>
</array>
</dict></plist>
P
plutil -lint -s "$APP/Contents/Info.plist"
codesign --force --sign - --identifier app.workstation.local "$APP"; codesign --verify --strict "$APP"
(cd dist && rm -f "$NAME-$VERSION.zip" && ditto -c -k --keepParent "$NAME.app" "$NAME-$VERSION.zip" && shasum -a 256 "$NAME-$VERSION.zip" > "$NAME-$VERSION.zip.sha256")
echo "$PWD/$APP  $VERSION  $(du -sh "$APP" | cut -f1)"
