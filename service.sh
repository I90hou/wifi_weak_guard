#!/system/bin/sh
# KernelSU late_start service 脚本: 开机后启动守护进程
# 任何失败都安静退出，绝不阻塞系统启动

MODDIR="${MODDIR:-${0%/*}}"
DATA_DIR="/data/adb/wifi_weak_guard"
INSTALL_LOG="$DATA_DIR/install.log"

exit_safe() {
  exit 0
}

# 模块被禁用(disable 文件)时直接退出
[ -f "$MODDIR/disable" ] && exit_safe
[ -x "$MODDIR/bin/wifi_guard.sh" ] || [ -f "$MODDIR/bin/wifi_guard.sh" ] || exit_safe

mkdir -p "$DATA_DIR" 2>/dev/null

# 最多等待 60 秒到 boot_completed，避免开机早期调用 cmd wifi 失败
i=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ]; do
  [ $i -ge 60 ] && break
  sleep 1
  i=$((i + 1))
done

# 后台启动控制脚本，所有输出落到 install.log
(
  /system/bin/sh "$MODDIR/bin/wifi_guard.sh" start >> "$INSTALL_LOG" 2>&1
) >/dev/null 2>&1 &

exit_safe
