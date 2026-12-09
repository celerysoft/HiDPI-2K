#!/bin/bash
# 清理 ColorSync 设备注册表缓存，供开发期使用。
#
# 背景与实测记录见 AGENTS.md「双外接屏的 ColorSync 写盘循环」一节。
# 判断依据：colorsyncd 或 colorsync.displayservices 持续占用 CPU，且注册表
# 条目数远大于在线显示器数。正常情况下条目数等于在线设备数，反复启停 App
# 不会让它增长。
#
# 用法：./tools/colorsync-registry-purge.sh
# 需要管理员权限，脚本内逐条 sudo。

set -euo pipefail

CACHE=/Library/Caches/ColorSync/com.apple.colorsync.devices

if [[ ! -e "$CACHE" ]]; then
    echo "注册表缓存不存在：$CACHE"
    exit 0
fi

echo "当前注册表：$(sudo stat -f '%z 字节，最后写入 %Sm' -t '%Y-%m-%d %H:%M:%S' "$CACHE")"

count=$(sudo python3 - "$CACHE" <<'PY'
import plistlib
import sys

try:
    data = plistlib.load(open(sys.argv[1], "rb"))
except Exception:
    print("?")
    raise SystemExit

def count_devices(node):
    if isinstance(node, dict):
        hits = sum(1 for k in node if isinstance(k, str) and k.startswith("Device.mntr."))
        if hits:
            return hits
        for value in node.values():
            found = count_devices(value)
            if found:
                return found
    return 0

print(count_devices(data) or "?")
PY
)

echo "设备条目：$count（在线显示器几块就是几条）"

if [[ "$count" != "?" && "$count" -le 8 ]]; then
    echo "条目数量正常，无需清理。"
    exit 0
fi

backup="/tmp/colorsync-devices-$(date +%Y%m%d-%H%M%S).bin"
sudo cp "$CACHE" "$backup"
echo "已备份到 $backup"

sudo rm -f "$CACHE"
sudo killall -9 colorsyncd colorsync.displayservices colorsync.useragent 2>/dev/null || true
sleep 2

echo "已清理并重启 ColorSync 服务；新注册表：$(sudo stat -f '%z 字节' "$CACHE" 2>/dev/null || echo '尚未重建')"
