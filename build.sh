#!/bin/sh
# 打包 / 部署脚本：本地打包 zip，可选通过 adb 安装到设备（需 root）
# 用法:
#   ./build.sh                               仅打包 dist/wifi_weak_guard-v2.0.2.zip
#   ADB_DEVICE=<序列号> ./build.sh install   打包并解压安装到设备并重启守护进程
set -e
cd "$(dirname "$0")"
MODID=wifi_weak_guard
VER=v2.0.2
ZIP="dist/${MODID}-${VER}.zip"
DEV="${ADB_DEVICE:-}"
ADB="${ADB:-adb}"

mkdir -p dist
rm -f "$ZIP"
zip -qr "$ZIP" module.prop config.conf service.sh action.sh uninstall.sh bin webroot README.md LICENSE -x '*.DS_Store' '*/.DS_Store'
echo "已生成 $ZIP"
ls -l "$ZIP"

if [ "${1:-}" = "install" ]; then
  if [ -z "$DEV" ]; then
    echo "请先设置 ADB_DEVICE 环境变量指定设备序列号" >&2
    exit 1
  fi
  echo "推送并安装到设备 ($DEV) ..."
  "$ADB" -s "$DEV" push "$ZIP" "/data/local/tmp/${MODID}-${VER}.zip"
  "$ADB" -s "$DEV" shell "su -c '
    set -e
    rm -rf /data/adb/modules/${MODID}.new
    mkdir -p /data/adb/modules/${MODID}.new
    cd /data/adb/modules/${MODID}.new
    unzip -oq /data/local/tmp/${MODID}-${VER}.zip
    chmod 755 service.sh action.sh uninstall.sh bin/wifi_guard.sh bin/wifi_guardd.sh
    chmod 755 webroot
    chmod 644 module.prop config.conf webroot/index.html README.md LICENSE
    # 保留已有数据目录与 v2 配置；首次安装写入默认配置；v1 配置先备份再替换
    mkdir -p /data/adb/${MODID}/run
    if [ ! -f /data/adb/${MODID}/config.conf ]; then
      cp /data/adb/modules/${MODID}.new/config.conf /data/adb/${MODID}/config.conf
    elif ! grep -q "^MODE=" /data/adb/${MODID}/config.conf 2>/dev/null; then
      cp /data/adb/${MODID}/config.conf /data/adb/${MODID}/config.conf.v1.bak
      cp /data/adb/modules/${MODID}.new/config.conf /data/adb/${MODID}/config.conf
    fi
    chmod 600 /data/adb/${MODID}/config.conf
    rm -rf /data/adb/modules/${MODID}
    mv /data/adb/modules/${MODID}.new /data/adb/modules/${MODID}
    rm -f /data/adb/modules/${MODID}/disable
    /system/bin/sh /data/adb/modules/${MODID}/bin/wifi_guard.sh restart
  '"
fi
