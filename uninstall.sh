#!/system/bin/sh
# KernelSU 卸载脚本 v2.0.2: 在模块被删除前停止守护进程并清理持久数据
# 同时确保如果守护进程曾 restrict 断开或关闭过 Wi-Fi，会恢复(不关射频/重新启用 Wi-Fi)

MODDIR="${MODDIR:-${0%/*}}"
DATA_DIR="/data/adb/wifi_weak_guard"

if [ -f "$MODDIR/bin/wifi_guard.sh" ]; then
  /system/bin/sh "$MODDIR/bin/wifi_guard.sh" stop >/dev/null 2>&1
fi

# 强制清理残留进程(只匹配本模块守护脚本)
if [ -f "$DATA_DIR/run/guard.pid" ]; then
  pid=$(cat "$DATA_DIR/run/guard.pid" 2>/dev/null)
  case "$pid" in ''|*[!0-9]*) ;; *) kill -9 "$pid" 2>/dev/null ;; esac
fi

# 恢复可能遗留的 Wi-Fi 状态(兼容 v1 WIFI_OFF_BY_US 与 v2 RESTRICT_ACTIVE/WIFI_DISABLED_BY_US)
if [ -f "$DATA_DIR/state" ]; then
  ra=$(sed -n 's/^RESTRICT_ACTIVE=//p' "$DATA_DIR/state" 2>/dev/null | head -n 1)
  wd=$(sed -n 's/^WIFI_DISABLED_BY_US=//p' "$DATA_DIR/state" 2>/dev/null | head -n 1)
  old=$(sed -n 's/^WIFI_OFF_BY_US=//p' "$DATA_DIR/state" 2>/dev/null | head -n 1)
  [ "$ra" = "1" ] && cmd wifi stop-restricting-auto-join-to-subscription-id >/dev/null 2>&1
  [ "$wd" = "1" ] && cmd wifi set-wifi-enabled enabled >/dev/null 2>&1
  [ "$old" = "1" ] && cmd wifi set-wifi-enabled enabled >/dev/null 2>&1
  # 如果曾处于冷却/断网状态，触发一次扫描帮助系统重连
  if [ "$ra" = "1" ] || [ "$wd" = "1" ] || [ "$old" = "1" ]; then
    cmd wifi start-scan >/dev/null 2>&1
  fi
fi

rm -rf "$DATA_DIR" 2>/dev/null
exit 0
