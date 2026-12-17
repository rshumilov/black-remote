#!/bin/zsh
set -euo pipefail
cd "${0:h}/.."

service="$1"
side="${2:-client}"
typeset -a sideFlags=()
case "$side" in
  host) sideFlags=(-D BR_LIGHT_BLACK) ;;
  client) ;;
  *) exit 64 ;;
esac
mkdir -p "$service/Contents/MacOS"
cat > "$service/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Black Remote Light</string>
<key>CFBundleExecutable</key><string>BlackRemoteLight</string>
<key>CFBundleIdentifier</key><string>org.blackremote.community.$side.light</string>
<key>CFBundleVersion</key><string>63</string>
<key>CFBundleShortVersionString</key><string>0.7.2</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSUIElement</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
xcrun swiftc -O -whole-module-optimization -swift-version 5 -module-cache-path build/cache "${sideFlags[@]}" -target arm64-apple-macos15.0 Sources/Transition/*.swift Sources/Client/Passage.swift -o "$service/Contents/MacOS/BlackRemoteLight"
codesign --force -s "${BLACK_REMOTE_SIGN_ID:--}" --timestamp=none --options runtime "$service"
