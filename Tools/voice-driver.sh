#!/bin/zsh
# Build only. Installation and the Core Audio service are separate operations.
set -euo pipefail
cd "${0:h}/.."

signer="${BLACK_REMOTE_SIGN_ID:?Set the app signing certificate fingerprint}"
[[ "${#signer}" == 40 && "${signer}" != *[^A-Fa-f0-9]* ]] || exit 64
bundle="${1:?Provide an empty staging location ending in BlackRemoteVoice.driver}"
[[ "$bundle" == */BlackRemoteVoice.driver && ! -e "$bundle" && ! -L "$bundle" ]] || exit 64
mkdir -p "$bundle/Contents/MacOS"
xcrun clang -target arm64-apple-macos15 -std=c11 -fblocks -O2 -fvisibility=hidden \
  -Wall -Wextra -Werror -Wno-unused-parameter "-DBR_LEAF=\"$signer\"" \
  -bundle Sources/Voice/BridgeDriver.c -framework CoreFoundation -framework Security \
  -o "$bundle/Contents/MacOS/BlackRemoteVoice"
cat >"$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleExecutable</key><string>BlackRemoteVoice</string>
<key>CFBundleIdentifier</key><string>org.blackremote.community.voice</string>
<key>CFBundleName</key><string>Black Remote Microphone</string>
<key>CFBundlePackageType</key><string>BNDL</string>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleVersion</key><string>55</string>
<key>CFBundleShortVersionString</key><string>0.7.2</string>
<key>CFPlugInDynamicRegistration</key><string>NO</string>
<key>CFPlugInFactories</key>
<dict><key>773DA78A-5DBB-4819-9849-69096EBA85F3</key><string>BlackRemoteVoiceFactory</string></dict>
<key>CFPlugInTypes</key>
<dict><key>443ABAB8-E7B3-491A-B985-BEB9187030DB</key>
<array><string>773DA78A-5DBB-4819-9849-69096EBA85F3</string></array></dict>
</dict></plist>
PLIST
plutil -lint "$bundle/Contents/Info.plist"
codesign --force --sign "$signer" --options runtime --timestamp=none "$bundle"
codesign --verify --deep --strict "$bundle"
