#!/bin/bash
# Swift 6 严格并发验收：双架构 -swift-version 6 typecheck，警告按错误处理。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

echo "→ Swift typecheck (arm64 + x86_64, -swift-version 6)"
SDK="$("$ROOT/scripts/find_sdk.sh")"
echo "→ SDK: $SDK"
for arch in arm64 x86_64; do
    swiftc -swift-version 6 -typecheck -warnings-as-errors \
        -sdk "$SDK" \
        -target "$arch-apple-macosx14.0" \
        -framework AppKit -framework SwiftUI -framework IOBluetooth \
        -framework ServiceManagement -framework Network -framework IOKit \
        -framework CryptoKit \
        Sources/*.swift
    swiftc -swift-version 6 -typecheck -warnings-as-errors \
        -sdk "$SDK" \
        -target "$arch-apple-macosx14.0" \
        Sources/IslandCore.swift \
        Sources/AppSettings.swift \
        Sources/Tests/IslandCoreTests.swift
    swiftc -swift-version 6 -typecheck -warnings-as-errors \
        -sdk "$SDK" \
        -target "$arch-apple-macosx14.0" \
        Sources/IslandCore.swift \
        Sources/LyricsProvider.swift \
        Sources/Tests/LyricsProviderTests.swift
done

echo "✓ Swift 6 typecheck 通过"
