#!/bin/zsh
set -euo pipefail
cd "${0:h}"

apps="${BLACK_REMOTE_PRODUCTS:-build/Apps}"
identity="${BLACK_REMOTE_SIGN_ID:--}"
python3 Tools/check-addresses.py "${BR_BLACK:-}" "${BR_WHITE:-}"
mkdir -p build/cache "$apps"
case "${1:-all}" in
    client|host|all) ;;
    *) echo "Usage: ./build.sh [client|host|all]" >&2; exit 64 ;;
esac
compile_bundle() {
    local component="$1" title="$2" ident="$3" binary="$4"
    local version=0.7.2 revision=63
    local -a keyFlags=(-D BR_DUPLEX) sideFlags=()
    local localName=White
    if [[ "$component" == Host ]]; then
        localName=Black
        keyFlags+=(-D BR_LOCAL_BLACK)
    else
        sideFlags+=(-D BR_DISPLAY_WHITE)
    fi
    local app="$apps/$title.app" tmp
    if [[ -L "$app" ]]; then
        echo "The product path points to an installed app. Set BLACK_REMOTE_PRODUCTS to a staging directory." >&2
        return 1
    fi
    if [[ -f "$app/Contents/MacOS/$binary" ]] && /usr/sbin/lsof -t -a -d txt "$app/Contents/MacOS/$binary" >/dev/null 2>&1; then
        echo "$title is running. Use BLACK_REMOTE_PRODUCTS=build/Review to stage a separate build." >&2
        return 1
    fi
    # File Provider can attach Finder metadata before codesign completes.
    tmp="$(mktemp -d "${TMPDIR:-/private/tmp}/BlackRemote-build.XXXXXXXX")"
    local target="$tmp/$title.app"
    mkdir -p "$target/Contents/MacOS" "$target/Contents/Resources"
    xcrun swiftc -O -whole-module-optimization -swift-version 5 -module-cache-path build/cache -target arm64-apple-macos15.0 "${keyFlags[@]}" Sources/Core/*.swift Sources/Client/*.swift Sources/Host/*.swift -o "$target/Contents/MacOS/$binary"
    cat > "$target/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>en</string></array>
<key>CFBundleName</key><string>$title</string>
<key>CFBundleDisplayName</key><string>$title</string>
<key>CFBundleExecutable</key><string>$binary</string>
<key>CFBundleIdentifier</key><string>org.blackremote.community.$ident</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$revision</string>
<key>LSUIElement</key><true/>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>NSLocalNetworkUsageDescription</key><string>Connect Black and White over your private Tailscale network.</string>
<key>NSMicrophoneUsageDescription</key><string>Send your voice while a connected app on your paired Mac is using Black Remote Microphone.</string>
<key>NSAudioCaptureUsageDescription</key><string>Share the sound from $localName with your paired Mac while sharing your screen.</string>
<key>BRBlackAddress</key><string>$BR_BLACK</string>
<key>BRWhiteAddress</key><string>$BR_WHITE</string>
<key>PreferredCodec</key><string>hevc</string>
</dict></plist>
PLIST
    {
        mkdir -p "$target/Contents/Helpers"
        local helper="$target/Contents/Helpers/BlackRemoteDisplay"
        xcrun swiftc -O -whole-module-optimization -swift-version 5 -target arm64-apple-macos15.0 -module-cache-path build/cache -D DISPLAY_KEEPER "${sideFlags[@]}" Sources/Core/Model.swift Sources/Host/Displays.swift -o "$helper"
        codesign --force --sign "$identity" --options runtime --timestamp=none "$helper"
        local voice="$target/Contents/Helpers/BlackRemoteVoice"
        xcrun swiftc -O -whole-module-optimization -swift-version 5 -target arm64-apple-macos15.0 -module-cache-path build/cache -parse-as-library -D BR_VOICE_HELPER "${sideFlags[@]}" Sources/Host/RemoteMicrophone.swift -o "$voice"
        codesign --force --sign "$identity" --identifier "org.blackremote.community.$ident.voice" --options runtime --timestamp=none "$voice"
        codesign --verify --strict "$voice"
        plutil -insert NSScreenCaptureUsageDescription -string "Share the desktop on $localName with your paired Mac." "$target/Contents/Info.plist"
        plutil -insert NSInputMonitoringUsageDescription -string "Pause remote control when you use the keyboard, mouse, or trackpad on $localName." "$target/Contents/Info.plist"
        Tools/light.sh "$target/Contents/Helpers/Black Remote Light.app" "$ident"
        xcrun swift -module-cache-path build/cache Tools/Icon.swift "$tmp/Remote.iconset"
        iconutil -c icns -o "$target/Contents/Resources/Remote.icns" "$tmp/Remote.iconset"
        rm -r "$tmp/Remote.iconset"
        plutil -insert CFBundleIconFile -string Remote.icns "$target/Contents/Info.plist"
    }
    plutil -lint "$target/Contents/Info.plist"
    {
        codesign --force --sign "$identity" --entitlements Tools/Voice.entitlements --options runtime --timestamp=none "$target"
        codesign --verify --deep --strict "$target"
    }
    if [[ -e "$app" ]];then
        [[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = "org.blackremote.community.$ident" ]] || return 1
        mv "$app" "$tmp/previous.app"
    fi
    mv "$target" "$app"
    if [[ -d "$tmp/previous.app" ]]; then /usr/bin/trash "$tmp/previous.app";fi
    rmdir "$tmp"
    codesign --verify --deep --strict "$app"
    echo "$app"
}
if [[ "${1:-all}" != client ]]; then
    compile_bundle Host 'Black Remote Host' host BlackRemoteHost
fi
if [[ "${1:-all}" != host ]]; then
    compile_bundle Client 'Black Remote' client BlackRemote
fi
