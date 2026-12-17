#!/bin/zsh
set -euo pipefail
cd "${0:h}"

mkdir -p build/cache
common=(-swift-version 5 -target arm64-apple-macos15.0 -module-cache-path build/cache
        Sources/Core/*.swift Sources/Host/{Displays,DesktopSound,RemoteMicrophone}.swift)
xcrun swiftc "${common[@]}" Tests/*.swift -o build/StateTests
build/StateTests | tee build/tests.log
xcrun swiftc "${common[@]}" Sources/Host/{Input,SkydiveInput}.swift Tests/Host/LocalPriority.swift -o build/LocalPriorityTests
build/LocalPriorityTests | tee -a build/tests.log
xcrun swiftc "${common[@]}" Sources/Host/{Input,SkydiveInput}.swift Tests/Host/TrackpadTests.swift -o build/TrackpadTests
build/TrackpadTests | tee -a build/tests.log
xcrun swiftc -swift-version 5 -target arm64-apple-macos15.0 -module-cache-path build/cache Sources/Host/SharingStartup.swift Tests/Host/SharingStartupTests.swift -o build/StartupTests
build/StartupTests | tee -a build/tests.log
