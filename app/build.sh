#!/bin/bash
# 构建 HiDPI 2K.app
#
#   ./build.sh              # 构建到 dist/HiDPI 2K.app
#   ./build.sh --install    # 构建并安装到 /Applications，然后启动；仓库内不留副本
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="HiDPI 2K"
# 改名前的应用名。安装时一并清掉，避免 /Applications 里并排两个图标。
OLD_APP_NAME="HiDPI"
INSTALL_USER="/Applications/$APP_NAME.app"
INSTALL=0
[ "${1:-}" = "--install" ] && INSTALL=1

# 安装模式在临时目录里组装，装完即删，不在仓库里留副本。
# 开发模式仍然落在 dist/，方便直接 open 试用。
if [ "$INSTALL" = "1" ]; then
    BUILD_ROOT=$(mktemp -d)
else
    BUILD_ROOT="dist"
fi
BUNDLE="$BUILD_ROOT/$APP_NAME.app"

CLEANUP_DIRS=()
[ "$INSTALL" = "1" ] && CLEANUP_DIRS+=("$BUILD_ROOT")

echo "==> 清理"
rm -rf dist "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

echo "==> 编译 ObjC 桥接层"
OBJ_DIR=$(mktemp -d)
trap 'rm -rf "$OBJ_DIR" ${CLEANUP_DIRS[@]+"${CLEANUP_DIRS[@]}"}' EXIT
clang -c -O2 -fobjc-arc \
      -mmacosx-version-min=13.0 \
      Sources/VirtualDisplayBridge.m \
      -o "$OBJ_DIR/VirtualDisplayBridge.o"

echo "==> 编译 Swift"
TARGET_ARCH=$(uname -m)
swiftc -O -swift-version 5 \
       -target "${TARGET_ARCH}-apple-macosx13.0" \
       -import-objc-header Sources/Bridging-Header.h \
       Sources/main.swift \
       Sources/AppDelegate.swift \
       Sources/StatusBarController.swift \
       Sources/VirtualDisplayController.swift \
       Sources/DisplayUnit.swift \
       Sources/DisplayIdentity.swift \
       Sources/HelpWindowController.swift \
       Sources/Uninstaller.swift \
       Sources/Preferences.swift \
       Sources/Log.swift \
       Sources/LegacyCleanup.swift \
       Sources/ColorSyncHygiene.swift \
       Sources/RefreshRates.swift \
       Sources/NativeHiDPI.swift \
       Sources/StatusRowText.swift \
       "$OBJ_DIR/VirtualDisplayBridge.o" \
       -framework AppKit \
       -framework CoreGraphics \
       -framework WebKit \
       -framework ServiceManagement \
       -o "$BUNDLE/Contents/MacOS/$APP_NAME"

echo "==> 打包资源"
cp Info.plist "$BUNDLE/Contents/Info.plist"
cp Resources/help.html "$BUNDLE/Contents/Resources/help.html"

echo "==> 生成图标"
if [ -f Resources/AppIcon.icns ]; then
    cp Resources/AppIcon.icns "$BUNDLE/Contents/Resources/AppIcon.icns"
    /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" \
        "$BUNDLE/Contents/Info.plist" 2>/dev/null || true
fi

echo "==> 签名（ad-hoc）"
codesign --force --deep --sign - "$BUNDLE" 2>&1 | sed 's/^/    /'

echo "==> 自检签名"
codesign --verify --verbose=2 "$BUNDLE" 2>&1 | sed 's/^/    /'

if [ "$INSTALL" = "1" ]; then
    echo "==> 安装到 /Applications"
    # 先停掉正在运行的版本，新旧名字都停：改名后系统里可能还留着旧的那个
    osascript -e "tell application \"$APP_NAME\" to quit" >/dev/null 2>&1 || true
    osascript -e "tell application \"$OLD_APP_NAME\" to quit" >/dev/null 2>&1 || true
    pkill -x "$APP_NAME" >/dev/null 2>&1 || true
    pkill -x "$OLD_APP_NAME" >/dev/null 2>&1 || true
    sleep 1
    # 清理改名前的应用与日志，否则 Dock 与访达里会并排出现两个图标
    rm -rf "/Applications/$OLD_APP_NAME.app"
    rm -f "$HOME/Library/Logs/$OLD_APP_NAME.log" "$HOME/Library/Logs/$OLD_APP_NAME.log.old"
    rm -rf "$INSTALL_USER"
    # ditto 保留权限与扩展属性，cp -R 在部分系统上会丢掉签名附属数据
    ditto "$BUNDLE" "$INSTALL_USER"
    echo "==> 启动"
    open "$INSTALL_USER"
    echo
    echo "已安装并启动：$INSTALL_USER"
    echo "仓库内不留副本，临时构建目录已删除：${BUILD_ROOT}"
else
    echo
    echo "构建完成：$BUNDLE"
    echo "试试看：open \"$BUNDLE\""
fi
