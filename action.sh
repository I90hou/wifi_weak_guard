#!/system/bin/sh
# KernelSU 管理器模块卡片的“执行”按钮: 显示状态与最近日志(不做破坏性操作)
MODDIR="${MODDIR:-${0%/*}}"
/system/bin/sh "$MODDIR/bin/wifi_guard.sh" status
