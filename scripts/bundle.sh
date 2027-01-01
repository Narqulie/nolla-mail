#!/bin/bash
# Build Nolla.app into dist/. CONFIG=debug makes a development build.
# SIGN_ID picks the codesign identity. A stable one keeps Keychain access between builds; "-" signs ad hoc.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=${VERSION:-0.7.1}
CONFIG=${CONFIG:-release}
SIGN_ID=${SIGN_ID:-Apple Development}
# A development build is an app of its own, so that trying it does not touch the settings of the installed one.
ID=com.narqulie.nolla
[ "$CONFIG" = release ] || ID+=.debug
swift build -c "$CONFIG" --product Nolla
APP=dist/Nolla.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c "$CONFIG" --product Nolla --show-bin-path)/Nolla" "$APP/Contents/MacOS/Nolla"
# Compiles to Assets.car with the Liquid Glass layers, plus an icns.
xcrun actool Resources/AppIcon.icon --compile "$APP/Contents/Resources" --platform macosx \
  --minimum-deployment-target 26.0 --app-icon AppIcon --output-partial-info-plist /dev/null >/dev/null
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Nolla</string>
<key>CFBundleIdentifier</key><string>$ID</string>
<key>CFBundleExecutable</key><string>Nolla</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIconName</key><string>AppIcon</string>
<key>CFBundleURLTypes</key><array><dict><key>CFBundleURLName</key><string>Mail link</string><key>CFBundleTypeRole</key><string>Editor</string><key>CFBundleURLSchemes</key><array><string>mailto</string></array></dict></array>
<key>CoreSpotlightContinuation</key><true/>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
<key>NSHumanReadableCopyright</key><string>GNU AGPL v3. Not affiliated with Inbox Zero Inc.</string>
<key>NSLocalNetworkUsageDescription</key><string>Nolla connects to your Inbox Zero server when it is on this network, and to printers.</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
OPTIONS=(--force --sign "$SIGN_ID")
[ "$SIGN_ID" = "-" ] || OPTIONS+=(--options runtime)
# Notarization asks for a timestamp from Apple.
[[ "$SIGN_ID" != "Developer ID"* ]] || OPTIONS+=(--timestamp)
codesign "${OPTIONS[@]}" "$APP"
echo "built $APP"
