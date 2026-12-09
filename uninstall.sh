#!/bin/bash
# 卸载：停止守护进程，显示器立即回到原生 2560x1440
set -uo pipefail

LABEL="local.hidpi4k"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
APP_DIR="$HOME/Library/Application Support/HiDPI4K"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$PLIST"
rm -rf "$APP_DIR"
pkill -f "HiDPI4K/hidpi4k" 2>/dev/null || true
echo "已卸载，显示器已恢复原生分辨率。"
