#!/bin/bash
# 静态检查与双架构 typecheck：SPEC AC1 的可执行验收入口。
# 只做检查，不构建 App、不触碰运行中的进程；警告按错误处理（AC1 要求零警告）。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

echo "→ 脚本与资源语法检查"
for script in build.sh scripts/*.sh verify; do
    bash -n "$script"
done
perl -c Resources/mediaremote-mini.pl >/dev/null
plutil -lint Resources/Info.plist >/dev/null

echo "→ Swift typecheck (arm64 + x86_64, -swift-version 5)"
SDK="$("$ROOT/scripts/find_sdk.sh")"
echo "→ SDK: $SDK"
for arch in arm64 x86_64; do
    swiftc -swift-version 5 -typecheck -warnings-as-errors \
        -sdk "$SDK" \
        -target "$arch-apple-macosx14.0" \
        -framework AppKit -framework SwiftUI -framework IOBluetooth \
        -framework ServiceManagement -framework Network -framework IOKit \
        -framework CryptoKit \
        Sources/*.swift
done

echo "→ 单元测试 (IslandCore)"
bash scripts/test.sh

echo "✓ check 通过"
