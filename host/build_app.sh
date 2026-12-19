#!/bin/sh
# Builds "Overscale Host.app" into ../dist. Needs only the Command Line Tools.
set -e
cd "$(dirname "$0")"
swift build -c release
BIN=.build/release/rdhost
APP="../dist/Overscale Host.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/OverscaleHost"
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  "$BIN" --make-icon "$ICONSET/icon_${s}x${s}.png" $s
  "$BIN" --make-icon "$ICONSET/icon_${s}x${s}@2x.png" $((s * 2))
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
"$BIN" --make-icon ../client/icon-256.png 256
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Overscale Host</string>
  <key>CFBundleDisplayName</key><string>Overscale Host</string>
  <key>CFBundleIdentifier</key><string>local.remotedesk.host</string>
  <key>CFBundleExecutable</key><string>OverscaleHost</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.4.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Overscale Host restarts or powers off this Mac when you press those buttons on your PC.</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
</dict></plist>
PLIST
# Signed with the local certificate when it exists, so macOS keeps the Screen Recording and
# Accessibility permissions across rebuilds. Ad hoc otherwise (permissions reset on every build).
ID="RemoteDesk Local Signing"
if security find-identity -p codesigning | grep -q "$ID"; then
  codesign --force --sign "$ID" "$APP"
else
  codesign --force --sign - "$APP"
fi
echo "built $APP"

# Installer image: open it and drag the app onto Applications.
DMG="../dist/$(date +%F)_Overscale_Host.dmg"
STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "Overscale Host" -srcfolder "$STAGE" -format UDZO "$DMG"
rm -rf "$STAGE"
echo "built $DMG"
