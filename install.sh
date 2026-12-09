#!/bin/bash
# 已废弃：请改用菜单栏 App
#
# 早期的 CLI 守护进程（LaunchAgent）每次启动和每次重试都会申请一个新的显示器身份，
# 而 WindowServer 给每个新身份分配一个显示器 UUID 并注册一份 ColorSync 描述文件，
# 那个池子只增不减。跑几天之后 ColorSync 服务就会被拖死（CPU 100%、整机冻死重启）。
#
# 现在统一走 app/ 里的菜单栏 App：身份号固定复用，重试有上限，还带残留清理。
# 这个脚本保留下来只做两件事：卸掉可能残留的旧守护进程，然后引导你装 App。
set -euo pipefail

LABEL="local.hidpi4k"
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
APP_DIR="$HOME/Library/Application Support/HiDPI4K"
LOG="$HOME/Library/Logs/hidpi4k.log"

echo "⚠️  install.sh 已废弃 —— CLI 守护进程会无限累积显示器身份，导致系统卡死。"
echo

if [ -e "$PLIST" ] || [ -d "$APP_DIR" ]; then
    echo "==> 清理旧版守护进程"
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    rm -f "$PLIST" "$LOG"
    rm -rf "$APP_DIR"
    echo "    已移除"
    echo
fi

echo "请改用菜单栏 App："
echo
echo "    cd \"$SRC_DIR/app\" && ./build.sh --install"
echo
echo "没有自动安装？手动执行上面那条命令即可。"
exit 0
