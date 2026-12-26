#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PATH="${APP_PATH:-$ROOT/dist/Mac Island.app}"
ARCH_LABEL="${ARCH_LABEL:-arm64}"
ARCH_DISPLAY="${ARCH_DISPLAY:-Apple Silicon}"

if [[ ! -f "$APP_PATH/Contents/MacOS/MacIsland" || ! -f "$APP_PATH/Contents/Info.plist" ]]; then
    echo "错误：找不到有效的 ${APP_PATH}，请先运行 ./build.sh" >&2
    exit 1
fi
if ! codesign --verify --strict "$APP_PATH" >/dev/null 2>&1; then
    echo "错误：$APP_PATH 签名校验失败，拒绝打包" >&2
    exit 1
fi
case "$ARCH_LABEL" in
    arm64|x86_64)
        if ! lipo -archs "$APP_PATH/Contents/MacOS/MacIsland" | tr ' ' '\n' | grep -qx "$ARCH_LABEL"; then
            echo "错误：$APP_PATH 的架构与 ARCH_LABEL=$ARCH_LABEL 不一致" >&2
            exit 1
        fi
        ;;
    *)
        echo "错误：ARCH_LABEL 必须是 arm64 或 x86_64（当前: ${ARCH_LABEL}）" >&2
        exit 1
        ;;
esac

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist")"
case "$VERSION" in
    ""|.*|*.|*..*|*[!0-9.]*)
        echo "错误：CFBundleShortVersionString 含非法字符：${VERSION}" >&2
        exit 1
        ;;
esac
if [[ ! "$ARCH_DISPLAY" =~ ^[A-Za-z0-9._-]+( [A-Za-z0-9._-]+)*$ ]]; then
    echo "错误：ARCH_DISPLAY 含非法字符：${ARCH_DISPLAY}" >&2
    exit 1
fi
DMG="$ROOT/dist/MacIsland-$VERSION-$ARCH_LABEL.dmg"
mkdir -p "$ROOT/dist"
WORK_DIR="$(mktemp -d "$ROOT/dist/.mac-island-dmg-work.XXXXXX")"
DMG_TMP="$WORK_DIR/MacIsland-$VERSION-$ARCH_LABEL-tmp.dmg"
RW_DMG="$WORK_DIR/MacIsland-$VERSION-$ARCH_LABEL-rw.dmg"
VOLUME_NAME="Mac Island $VERSION $ARCH_DISPLAY"
STAGING="$(mktemp -d "${TMPDIR:-/tmp}/mac-island-dmg.XXXXXX")"
MOUNT=""
trap 'status=$?; trap - EXIT; set +e; if [[ -n "$MOUNT" ]]; then hdiutil detach -force "$MOUNT" >/dev/null 2>&1 || true; fi; rm -rf "$STAGING" "$WORK_DIR"; exit "$status"' EXIT

mkdir -p "$STAGING/.background"
ditto "$APP_PATH" "$STAGING/Mac Island.app"
ln -s /Applications "$STAGING/Applications"
cp "$ROOT/Resources/dmg-background.png" "$STAGING/.background/background.png"

cat > "$STAGING/安装说明.txt" <<TXT
Mac Island $VERSION ($ARCH_DISPLAY / $ARCH_LABEL)

安装步骤
1. 将「Mac Island.app」拖入右侧的 Applications（应用程序）文件夹。
2. 打开「应用程序」中的 Mac Island。
3. 首次打开若提示无法验证开发者：
   右键点按 App → 打开 → 打开；
   或前往 系统设置 → 隐私与安全性，点击“仍要打开”。
4. 首次使用蓝牙时，请在系统提示中点“允许”。
5. 如果需要开机自启：打开 Mac Island 设置 → 开机启动 → 开机时自动启动。
   应用必须放在“应用程序”文件夹中，且可能需要在
   系统设置 → 通用 → 登录项 中允许 Mac Island。

架构说明
本安装包适用于：$ARCH_DISPLAY ($ARCH_LABEL)。
Apple Silicon 与 Intel 版本请分别下载对应的 DMG。

说明
本应用使用 ad-hoc 签名，未经过 Apple 公证。DMG 仅负责安装，
首次运行的安全确认由 macOS 负责。
TXT

rm -f "$RW_DMG" "$DMG_TMP"
hdiutil create \
    -quiet \
    -volname "$VOLUME_NAME" \
    -srcfolder "$STAGING" \
    -fs HFS+ \
    -format UDRW \
    "$RW_DMG"

ATTACH_OUTPUT="$(hdiutil attach "$RW_DMG" -readwrite)"
MOUNT="$(printf '%s\n' "$ATTACH_OUTPUT" | awk -F'\t' '/\/Volumes\// {print $NF; exit}')"
if [[ -z "$MOUNT" || "$MOUNT" != /Volumes/* ]]; then
    ATTACHED_DEVICE="$(printf '%s\n' "$ATTACH_OUTPUT" | awk '/^\/dev\/disk/ {print $1; exit}')"
    if [[ -n "$ATTACHED_DEVICE" ]]; then
        MOUNT="$ATTACHED_DEVICE"
    fi
    echo "错误：无法解析 hdiutil 挂载路径，终止打包。" >&2
    exit 1
fi
VOLUME_NAME="$(basename "$MOUNT")"
echo "→ 设置安装窗口布局: $MOUNT"

if osascript <<APPLESCRIPT
with timeout of 15 seconds
    tell application "Finder"
        tell disk "$VOLUME_NAME"
            open
            set current view of container window to icon view
            set toolbar visible of container window to false
            set statusbar visible of container window to false
            set the bounds of container window to {200, 160, 820, 590}
            set viewOptions to the icon view options of container window
            set arrangement of viewOptions to not arranged
            set icon size of viewOptions to 96
            set text size of viewOptions to 12
            set background picture of viewOptions to file ".background:background.png"
            set position of item "Mac Island.app" of container window to {140, 170}
            set position of item "Applications" of container window to {480, 170}
            set position of item "安装说明.txt" of container window to {560, 330}
            update without registering applications
            delay 1
            close
        end tell
    end tell
end timeout
APPLESCRIPT
then
    echo "→ 安装箭头与图标位置已写入"
else
    echo "警告：Finder 布局设置失败；DMG 仍会生成，但背景箭头可能不显示。" >&2
fi

sync
sleep 1

detach_mounted_volume() {
    local target="$1"
    local attempt
    for attempt in 1 2 3 4 5 6; do
        if ! mount | grep -Fq " on ${target} ("; then
            return 0
        fi
        case "$attempt" in
            1)
                hdiutil detach "$target" >/dev/null 2>&1 || true
                ;;
            2)
                hdiutil detach -force "$target" >/dev/null 2>&1 || true
                ;;
            *)
                diskutil unmount force "$target" >/dev/null 2>&1 \
                    || hdiutil detach -force "$target" >/dev/null 2>&1 \
                    || true
                ;;
        esac
        if ! mount | grep -Fq " on ${target} ("; then
            return 0
        fi
        if [[ "$attempt" -lt 6 ]]; then
            echo "→ 卸载 $target 失败（第 $attempt 次），${attempt} 秒后重试…" >&2
            sleep "$attempt"
        fi
    done
    return 1
}

if ! detach_mounted_volume "$MOUNT"; then
    echo "错误：无法卸载 ${MOUNT}，终止打包以免压缩仍挂载的镜像。" >&2
    exit 1
fi
MOUNT=""

hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG_TMP" >/dev/null
rm -f "$RW_DMG"
hdiutil verify "$DMG_TMP" >/dev/null
mv "$DMG_TMP" "$DMG"

echo "✓ 安装镜像 ($ARCH_DISPLAY): $DMG"
echo "  校验: hdiutil verify \"$DMG\""
