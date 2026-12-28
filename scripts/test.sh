#!/bin/bash
# 零依赖单元测试：分别编译核心与服务逻辑测试入口（不引入 XCTest/SwiftPM）。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SDK="$("$ROOT/scripts/find_sdk.sh")"
CORE_BIN="$(mktemp "${TMPDIR:-/tmp}/island-core-tests.XXXXXX")"
LYRICS_BIN="$(mktemp "${TMPDIR:-/tmp}/island-lyrics-tests.XXXXXX")"
cleanup() {
    local status=$?
    trap - EXIT
    rm -f "$CORE_BIN" "$LYRICS_BIN" || true
    exit "$status"
}
trap cleanup EXIT

swiftc -parse-as-library -O \
    -sdk "$SDK" \
    Sources/IslandCore.swift \
    Sources/AppSettings.swift \
    Sources/Tests/IslandCoreTests.swift \
    -o "$CORE_BIN"

"$CORE_BIN"

swiftc -parse-as-library -O \
    -sdk "$SDK" \
    Sources/IslandCore.swift \
    Sources/LyricsProvider.swift \
    Sources/Tests/LyricsProviderTests.swift \
    -o "$LYRICS_BIN"

"$LYRICS_BIN"
