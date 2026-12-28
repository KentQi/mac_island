#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="${APP_NAME-Mac Island}"
EXECUTABLE="MacIsland"
BUNDLE_ID="com.local.macisland"
DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"
LOCK_DIR="$DIST/.mac-island-build.lock"
LOCK_HELD=0
ARCH="${ARCH:-$(uname -m)}"
TARGET="$ARCH-apple-macosx14.0"

if [[ -z "$APP_NAME" || "$APP_NAME" == "." || "$APP_NAME" == ".." || "$APP_NAME" == */* ]]; then
    echo "错误：APP_NAME 必须是非空的单层目录名。" >&2
    exit 1
fi

# 供应链基线：仓库内的 helper 必须与 ThirdParty/MediaRemoteAdapter.SOURCE.md 钉死的哈希一致。
EXPECTED_DYLIB_SHA256="04b90a067d1af26166f47aae41a649748bd66f1a0f6a96e8e498c0891271c1ac"
EXPECTED_SCRIPT_SHA256="a5e4ef200cdc6bd8f06b87349c1ae00da114967c9e1ae7f324f97bce6e4ebd06"

verify_source_hash() {
    local path="$1" expected="$2"
    local actual
    actual="$(/usr/bin/shasum -a 256 "$path" | awk '{print $1}')"
    if [[ "$actual" != "$expected" ]]; then
        echo "错误：$path 的 SHA-256 与钉死值不一致，拒绝构建。" >&2
        echo "  期望: $expected" >&2
        echo "  实际: $actual" >&2
        exit 1
    fi
}

verify_source_hash "$ROOT/Resources/MediaRemoteMini.dylib" "$EXPECTED_DYLIB_SHA256"
verify_source_hash "$ROOT/Resources/mediaremote-mini.pl" "$EXPECTED_SCRIPT_SHA256"

case "$ARCH" in
    arm64|x86_64) ;;
    *)
        echo "错误：ARCH 必须是 arm64 或 x86_64（当前: ${ARCH}）" >&2
        exit 1
        ;;
esac
# BSD mktemp 只会替换末尾的 X，因此这里创建随机临时目录，而不是带后缀的文件名。
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mac-island-sdk.XXXXXX")"
TMP_CHECK="$TMP_DIR/probe.swift"
STAGE_ROOT=""
BACKUP_APP=""
cleanup() {
    local status=$?
    trap - EXIT
    set +e
    if [[ -n "$BACKUP_APP" && -e "$BACKUP_APP" && ! -e "$APP" ]]; then
        mv "$BACKUP_APP" "$APP" || true
    fi
    [[ -z "$STAGE_ROOT" ]] || rm -rf "$STAGE_ROOT"
    rm -rf "$TMP_DIR"
    if [[ "$LOCK_HELD" -eq 1 ]]; then
        rm -f "$LOCK_DIR/pid"
        rmdir "$LOCK_DIR" 2>/dev/null || true
    fi
    exit "$status"
}
trap cleanup EXIT

printf 'import AppKit\n' > "$TMP_CHECK"

find_sdk() {
    local sdk
    local candidates=()

    if [[ -n "${SDKROOT:-}" ]]; then
        candidates+=("$SDKROOT")
    fi

    if command -v xcrun >/dev/null 2>&1; then
        sdk="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
        [[ -n "$sdk" ]] && candidates+=("$sdk")
    fi

    if [[ -d /Library/Developer/CommandLineTools/SDKs ]]; then
        while IFS= read -r sdk; do
            candidates+=("$sdk")
        done < <(find /Library/Developer/CommandLineTools/SDKs -maxdepth 1 -name 'MacOSX*.sdk' -print | sort -rV)
    fi

    for sdk in "${candidates[@]}"; do
        [[ -d "$sdk" ]] || continue
        # CLT 的默认 SDK 可能比 Swift 编译器更新（例如 SDK 27 + Swift 6.3），
        # 此时需要回退到与编译器兼容的旧 SDK。
        if swiftc -sdk "$sdk" -typecheck "$TMP_CHECK" >/dev/null 2>&1; then
            printf '%s\n' "$sdk"
            return 0
        fi
    done

    return 1
}

SDK="$(find_sdk || true)"
if [[ -z "$SDK" ]]; then
    echo "错误：找不到与当前 Swift 编译器兼容的 macOS SDK。" >&2
    echo "请安装匹配版本的 Xcode Command Line Tools，或设置 SDKROOT。" >&2
    exit 1
fi

echo "→ SDK: $SDK"
echo "→ Target: $TARGET"

mkdir -p "$DIST"
lock_attempts=0
while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    if [[ -f "$LOCK_DIR/pid" ]]; then
        lock_owner="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
        if [[ -n "$lock_owner" ]] && ! kill -0 "$lock_owner" 2>/dev/null; then
            rm -f "$LOCK_DIR/pid"
            rmdir "$LOCK_DIR" 2>/dev/null || true
            continue
        fi
    fi
    lock_attempts=$((lock_attempts + 1))
    if [[ "$lock_attempts" -ge 300 ]]; then
        echo "错误：等待其他构建进程超时。" >&2
        exit 1
    fi
    sleep 0.1
done
printf '%s\n' "$$" > "$LOCK_DIR/pid"
LOCK_HELD=1

STAGE_ROOT="$(mktemp -d "$DIST/.mac-island-build.XXXXXX")"
STAGED_APP="$STAGE_ROOT/$APP_NAME.app"
mkdir -p "$STAGED_APP/Contents/MacOS" "$STAGED_APP/Contents/Resources"

install -m 644 "$ROOT/Resources/Info.plist" "$STAGED_APP/Contents/Info.plist"
if [[ -f "$ROOT/Resources/AppIcon.icns" ]]; then
    install -m 644 "$ROOT/Resources/AppIcon.icns" "$STAGED_APP/Contents/Resources/AppIcon.icns"
fi
install -m 644 "$ROOT/Resources/MediaRemoteMini.dylib" "$STAGED_APP/Contents/Resources/MediaRemoteMini.dylib"
install -m 644 "$ROOT/Resources/mediaremote-mini.pl" "$STAGED_APP/Contents/Resources/mediaremote-mini.pl"
if [[ -f "$ROOT/ThirdParty/MediaRemoteAdapter.LICENSE" ]]; then
    install -m 644 "$ROOT/ThirdParty/MediaRemoteAdapter.LICENSE" "$STAGED_APP/Contents/Resources/MediaRemoteAdapter.LICENSE"
fi
install -m 644 "$ROOT/LICENSE" "$STAGED_APP/Contents/Resources/LICENSE"

# Nested helper must be signed before sealing the app bundle.
codesign --force --sign - --timestamp=none "$STAGED_APP/Contents/Resources/MediaRemoteMini.dylib"

# 记录（重签后）随包 helper 的 SHA-256，运行时据此校验，防止包内文件被替换。
SCRIPT_HASH=$(/usr/bin/shasum -a 256 "$STAGED_APP/Contents/Resources/mediaremote-mini.pl" | awk '{print $1}')
DYLIB_HASH=$(/usr/bin/shasum -a 256 "$STAGED_APP/Contents/Resources/MediaRemoteMini.dylib" | awk '{print $1}')
/usr/libexec/PlistBuddy -c "Add :MediaRemoteScriptSHA256 string $SCRIPT_HASH" "$STAGED_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :MediaRemoteDylibSHA256 string $DYLIB_HASH" "$STAGED_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$STAGED_APP/Contents/Info.plist"
plutil -lint "$STAGED_APP/Contents/Info.plist" >/dev/null

# 将重签后的 helper 哈希编入可执行文件，避免只信任同包内可被替换的 Info.plist。
TRUST_SWIFT="$TMP_DIR/BundledHelperTrust.generated.swift"
printf 'enum BundledHelperTrust {\n    static let scriptSHA256: String? = "%s"\n    static let dylibSHA256: String? = "%s"\n}\n' \
    "$SCRIPT_HASH" "$DYLIB_HASH" > "$TRUST_SWIFT"

swiftc \
    -sdk "$SDK" \
    -target "$TARGET" \
    -swift-version 5 \
    -module-name MacIsland \
    -O \
    -whole-module-optimization \
    -DHELPER_HASHES_EMBEDDED \
    -framework AppKit \
    -framework SwiftUI \
    -framework IOBluetooth \
    -framework ServiceManagement \
    -framework Network \
    -framework IOKit \
    -framework CryptoKit \
    "$ROOT"/Sources/*.swift \
    "$TRUST_SWIFT" \
    -o "$STAGED_APP/Contents/MacOS/$EXECUTABLE"

chmod 755 "$STAGED_APP/Contents/MacOS/$EXECUTABLE"
xattr -cr "$STAGED_APP" 2>/dev/null || true

# 链接完成、签名之前裁剪本地符号；失败不致命，但要明确警告（不静默）。
if ! strip -x "$STAGED_APP/Contents/MacOS/$EXECUTABLE" 2>/dev/null; then
    echo "警告：strip 失败（不影响签名）" >&2
fi

codesign --force --sign - --timestamp=none "$STAGED_APP" >/dev/null

TARGET_EXECUTABLE="$APP/Contents/MacOS/$EXECUTABLE"
if pgrep -f "$TARGET_EXECUTABLE" >/dev/null 2>&1; then
    echo "→ 退出正在运行的旧版本…"
    pkill -f "$TARGET_EXECUTABLE" >/dev/null 2>&1 || true
    sleep 0.8
fi

BACKUP_APP="$DIST/.$APP_NAME.previous.$$"
if [[ -e "$APP" ]]; then
    mv "$APP" "$BACKUP_APP"
fi
if mv "$STAGED_APP" "$APP"; then
    if ! codesign --verify --strict "$APP" >/dev/null 2>&1; then
        rm -rf "$APP"
        if [[ -n "$BACKUP_APP" && -e "$BACKUP_APP" ]]; then
            mv "$BACKUP_APP" "$APP"
            BACKUP_APP=""
        fi
        echo "错误：替换后的应用签名校验失败，已恢复旧版本。" >&2
        exit 1
    fi
    if [[ -n "$BACKUP_APP" ]]; then
        rm -rf "$BACKUP_APP"
        BACKUP_APP=""
    fi
else
    if [[ -n "$BACKUP_APP" && -e "$BACKUP_APP" ]]; then
        mv "$BACKUP_APP" "$APP"
        BACKUP_APP=""
    fi
    echo "错误：无法替换现有应用包。" >&2
    exit 1
fi

echo "✓ 构建完成: $APP"
echo "  运行: open \"$APP\""
