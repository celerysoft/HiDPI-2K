#!/bin/bash
# 构建 HiDPI.app
#
#   ./build.sh              # 构建到 dist/HiDPI.app
#   ./build.sh --install    # 构建并安装到 /Applications，然后启动
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="HiDPI"
BUNDLE="dist/$APP_NAME.app"
INSTALL_USER="/Applications/$APP_NAME.app"
INSTALL=0
[ "${1:-}" = "--install" ] && INSTALL=1

echo "==> 清理"
rm -rf dist
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

echo "==> 编译 ObjC 桥接层"
OBJ_DIR=$(mktemp -d)
trap 'rm -rf "$OBJ_DIR"' EXIT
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
    # 先停掉正在运行的旧版本
    osascript -e 'tell application "HiDPI" to quit' >/dev/null 2>&1 || true
    pkill -x "$APP_NAME" >/dev/null 2>&1 || true
    sleep 1
    rm -rf "$INSTALL_USER"
    cp -R "$BUNDLE" "$INSTALL_USER"
    echo "==> 启动"
    open "$INSTALL_USER"
    echo
    echo "已安装并启动：$INSTALL_USER"
else
    echo
    echo "构建完成：$BUNDLE"
    echo "试试看：open \"$BUNDLE\""
fi
