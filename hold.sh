#!/bin/zsh
set -euo pipefail
cd "${0:h}"

mkdir -p build/cache
cp Tests/Hold.test build/Hold.swift
xcrun swiftc -swift-version 5 -D MENU_TEST -target arm64-apple-macos15.0 -module-cache-path build/cache Sources/Core/*.swift Sources/Client/{Viewer,Passage,ViewerSound,Listening,RenderMeter,Scroll*}.swift Sources/Host/{Server,DesktopSound,RemoteMicrophone,Input,SkydiveInput}.swift Sources/Lab/Source.swift build/Hold.swift -o build/HoldTest
build/HoldTest | tee build/hold.log
