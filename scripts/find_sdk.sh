#!/bin/bash
# 按 SDKROOT -> xcrun -> Command Line Tools SDK 的顺序，输出首个可编译 AppKit 的 SDK。
set -euo pipefail

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mac-island-sdk.XXXXXX")"
PROBE="$TMP_DIR/probe.swift"

cleanup() {
    local status=$?
    trap - EXIT
    rm -rf "$TMP_DIR" || true
    exit "$status"
}
trap cleanup EXIT

printf 'import AppKit\n' > "$PROBE"

if ! command -v swiftc >/dev/null 2>&1; then
    echo "错误：找不到 swiftc，无法探测兼容的 macOS SDK。" >&2
    exit 1
fi

try_sdk() {
    local sdk="$1"
    [[ -d "$sdk" ]] || return 1
    swiftc -sdk "$sdk" -typecheck "$PROBE" >/dev/null 2>&1
}

if [[ -n "${SDKROOT:-}" ]] && try_sdk "$SDKROOT"; then
    printf '%s\n' "$SDKROOT"
    exit 0
fi

if command -v xcrun >/dev/null 2>&1; then
    if sdk="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null)"; then
        if [[ -n "$sdk" ]] && try_sdk "$sdk"; then
            printf '%s\n' "$sdk"
            exit 0
        fi
    fi
fi

while IFS= read -r sdk; do
    [[ -n "$sdk" ]] || continue
    if try_sdk "$sdk"; then
        printf '%s\n' "$sdk"
        exit 0
    fi
done < <(
    find /Library/Developer/CommandLineTools/SDKs \
        -maxdepth 1 -name 'MacOSX*.sdk' -print 2>/dev/null | sort -rV || true
)

echo "错误：找不到与当前 Swift 编译器兼容的 macOS SDK。" >&2
echo "请安装匹配版本的 Xcode Command Line Tools，或设置 SDKROOT。" >&2
exit 1
