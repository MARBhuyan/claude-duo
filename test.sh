#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build/tests
xcrun swiftc -swift-version 5 -D SWITCHER_TESTS -parse-as-library Sources/*.swift Tests/ParallelDesktopTests.swift -o build/tests/parallel
build/tests/parallel
xcrun swiftc -swift-version 5 -D SWITCHER_TESTS -parse-as-library Sources/*.swift Tests/SessionRestartTests.swift -o build/tests/session-restart
xcrun swiftc -swift-version 5 -D SWITCHER_TESTS -parse-as-library Sources/*.swift Tests/SafetyTests.swift -o build/tests/safety
build/tests/safety
build/tests/session-restart
xcrun swiftc -swift-version 5 -parse-as-library Sources/SettingsSync.swift Tests/SettingsSyncTests.swift -o build/tests/settings
build/tests/settings
xcrun swiftc -swift-version 5 -parse-as-library Sources/SettingsSync.swift Sources/MemorySync.swift Tests/MemorySyncTests.swift -o build/tests/memory
build/tests/memory

python3 Tests/MigrationTests.py
