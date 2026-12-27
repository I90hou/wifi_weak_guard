#!/system/bin/sh
# ============================================================
# wifi_guard.sh — 控制脚本 / WebUI 后端 v2.0.1
# 用法: sh wifi_guard.sh <start|stop|restart|enable|disable|mode> [值]
#       sh wifi_guard.sh <status|status-json|metrics|test|log> [行数]
#       sh wifi_guard.sh <get-config|set-config|set-one> ...
#       sh wifi_guard.sh <uninstall|version>
# ============================================================

MODDIR="${MODDIR:-/data/adb/modules/wifi_weak_guard}"
DATA_DIR="${GUARD_DATA_DIR:-/data/adb/wifi_weak_guard}"
CONFIG="$DATA_DIR/config.conf"
LOG="$DATA_DIR/wifi_guard.log"
STATUS_FILE="$DATA_DIR/status"
STATE_FILE="$DATA_DIR/state"
METRICS_FILE="$DATA_DIR/metrics"
RUN_DIR="$DATA_DIR/run"
PIDFILE="$RUN_DIR/guard.pid"
DISABLED_FILE="$DATA_DIR/disabled"
WLAN_IF="${WLAN_IF:-wlan0}"

GUARD="$MODDIR/bin/wifi_guard.sh"
DAEMON="$MODDIR/bin/wifi_guardd.sh"
if [ ! -f "$DAEMON" ]; then
  SDIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
  [ -f "$SDIR/wifi_guardd.sh" ] && DAEMON="$SDIR/wifi_guardd.sh"
  [ -f "$SDIR/wifi_guard.sh" ] && GUARD="$SDIR/wifi_guard.sh"
fi

CFG_KEYS="MODE RSSI_OBSERVE RSSI_FAST RSSI_RECOVER WEAK_DURATION COOLDOWN FAST_QUALITY GW_LOSS_BAD GW_RTT_BAD LINK_RATE_MIN PING_COUNT PING_TIMEOUT PING_INTERVAL QUALITY_STABLE_INTERVAL QUALITY_WEAK_INTERVAL INTERNET_CHECK INET_TARGETS INTERNET_DOWN_DISCONNECT INTERVAL_SCREEN_ON INTERVAL_SCREEN_OFF INTERVAL_WEAK INTERVAL_TRANSITION HEARTBEAT_SECONDS DISCONNECT_METHOD RESTRICT_SUB_ID REJOIN_SCAN TOGGLE_REENABLE RECONNECT_GUARD RECONNECT_CHECK_INTERVAL REQUIRE_MOBILE_DATA SWITCH_VERIFY_WAIT SCREEN_SOURCE MAX_LOG_KB LOG_BACKUPS"

# ---------------- 基础 ----------------
is_int() {
  case "$1" in
    ''|'-') return 1 ;;
    -*) case "${1#-}" in ''|*[!0-9]*) return 1 ;; esac; return 0 ;;
    *[!0-9]*) return 1 ;;
  esac
  return 0
}
int_between() { is_int "$1" || return 1; [ "$1" -ge "$2" ] 2>/dev/null && [ "$1" -le "$3" ] 2>/dev/null; }
is_bit() { [ "$1" = "0" ] || [ "$1" = "1" ]; }

now_up() {
  local up _
  read up _ < /proc/uptime 2>/dev/null
  up=${up%%.*}
  case "$up" in ''|*[!0-9]*) up=0 ;; esac
  printf '%s' "$up"
}

ensure_dirs() { mkdir -p "$DATA_DIR" "$RUN_DIR" 2>/dev/null; }

# 配置归一化缓存(进程内): 一次 awk 读完整份配置，cfg_get 纯 shell 扫描，避免 WebUI 状态查询反复 fork
CFG_NORM=""
CFG_NORM_LOADED=""
load_cfg_norm() {
  [ "$CFG_NORM_LOADED" = "1" ] && return 0
  CFG_NORM_LOADED=1
  [ -f "$CONFIG" ] || return 0
  CFG_NORM=$(awk '
    { sub(/\r$/, ""); sub(/#.*/, "") }
    /^[ \t]*$/ { next }
    {
      i = index($0, "="); if (i == 0) next
      k = substr($0, 1, i - 1); v = substr($0, i + 1)
      gsub(/^[ \t]+|[ \t]+$/, "", k); gsub(/^[ \t]+|[ \t]+$/, "", v)
      if (length(v) >= 2) {
        a = substr(v, 1, 1); b = substr(v, length(v), 1)
        if ((a == "\"" && b == "\"") || (a == "'"'"'" && b == "'"'"'")) v = substr(v, 2, length(v) - 2)
      }
      print k "=" v
    }
  ' "$CONFIG" 2>/dev/null)
}

# 从配置文件读取单键(去引用/注释/空白)
cfg_get() {
  local key="$1" v line k
  load_cfg_norm
  if [ -n "$CFG_NORM" ]; then
    while IFS= read -r line; do
      k=${line%%=*}
      [ "$k" = "$key" ] || continue
      v=${line#*=}
      case "$v" in \"*\") v=${v#\"}; v=${v%\"} ;; \'*\') v=${v#\'}; v=${v%\'} ;; esac
      if [ -n "$v" ]; then printf '%s' "$v"; else cfg_default "$key"; fi
      return 0
    done <<EOF
$CFG_NORM
EOF
  fi
  cfg_default "$key"
}

cfg_default() {
  case "$1" in
    MODE) echo enabled ;;
    RSSI_OBSERVE) echo -78 ;;
    RSSI_FAST) echo -83 ;;
    RSSI_RECOVER) echo -72 ;;
    WEAK_DURATION) echo 20 ;;
    COOLDOWN) echo 90 ;;
    FAST_QUALITY) echo 1 ;;
    GW_LOSS_BAD) echo 50 ;;
    GW_RTT_BAD) echo 200 ;;
    LINK_RATE_MIN) echo 6 ;;
    PING_COUNT) echo 3 ;;
    PING_TIMEOUT) echo 1 ;;
    PING_INTERVAL) echo 0.3 ;;
    QUALITY_STABLE_INTERVAL) echo 120 ;;
    QUALITY_WEAK_INTERVAL) echo 10 ;;
    INTERNET_CHECK) echo 1 ;;
    INET_TARGETS) echo "223.5.5.5 119.29.29.29" ;;
    INTERNET_DOWN_DISCONNECT) echo 0 ;;
    INTERVAL_SCREEN_ON) echo 20 ;;
    INTERVAL_SCREEN_OFF) echo 90 ;;
    INTERVAL_WEAK) echo 5 ;;
    INTERVAL_TRANSITION) echo 2 ;;
    HEARTBEAT_SECONDS) echo 600 ;;
    DISCONNECT_METHOD) echo restrict ;;
    RESTRICT_SUB_ID) echo auto ;;
    REJOIN_SCAN) echo 1 ;;
    TOGGLE_REENABLE) echo 1 ;;
    RECONNECT_GUARD) echo 1 ;;
    RECONNECT_CHECK_INTERVAL) echo 10 ;;
    REQUIRE_MOBILE_DATA) echo 1 ;;
    SWITCH_VERIFY_WAIT) echo 4 ;;
    SCREEN_SOURCE) echo auto ;;
    MAX_LOG_KB) echo 256 ;;
    LOG_BACKUPS) echo 2 ;;
    *) echo "" ;;
  esac
}

# 读取 key=value 文件中的键
kv_get() { # file key default
  local f="$1" key="$2" def="$3" k v
  if [ -f "$f" ]; then
    while IFS='=' read -r k v; do
      if [ "$k" = "$key" ]; then
        printf '%s' "$v"
        return 0
      fi
    done < "$f"
  fi
  printf '%s' "$def"
}

json_escape() {
  # 仅转义反斜杠与双引号；不要用 tr 删除控制字符(toybox tr 会把 '-' 一并删掉导致负数变正数)
  case "$1" in
    *\\*|*\"*) printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' ;;
    *) printf '%s' "$1" ;;
  esac
}

# ---------------- 守护进程管理 ----------------
daemon_pid() {
  local pid
  [ -f "$PIDFILE" ] || return 1
  pid=$(cat "$PIDFILE" 2>/dev/null)
  [ -n "$pid" ] || return 1
  is_int "$pid" || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  case "$(tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)" in
    *wifi_guardd*) printf '%s' "$pid"; return 0 ;;
  esac
  return 1
}

restore_flags() {
  local ra wd sub r
  ensure_dirs
  ra=$(kv_get "$STATE_FILE" RESTRICT_ACTIVE 0)
  wd=$(kv_get "$STATE_FILE" WIFI_DISABLED_BY_US 0)
  sub=$(kv_get "$STATE_FILE" RESTRICTED_SUB 1)
  if [ "$ra" = "1" ]; then
    r=$(cmd wifi stop-restricting-auto-join-to-subscription-id 2>&1)
    echo "restore: stop-restricting (${r:-ok})"
    cmd wifi start-scan >/dev/null 2>&1
    echo "restore: start-scan"
  fi
  if [ "$wd" = "1" ]; then
    r=$(cmd wifi set-wifi-enabled enabled 2>&1)
    echo "restore: set-wifi-enabled enabled (${r:-ok})"
  fi
  printf 'PHASE=OK\nCOOLDOWN_UNTIL=0\nRESTRICT_ACTIVE=0\nRESTRICTED_SUB=\nWIFI_DISABLED_BY_US=0\nUPDATED=%s\n' "$(now_up)" > "$STATE_FILE"
}

cmd_start() {
  ensure_dirs
  if [ -f "$DISABLED_FILE" ]; then
    echo "模块已禁用（存在 disabled 标记），如需启用请执行: sh $0 enable"
    return 1
  fi
  local pid mode
  if pid=$(daemon_pid); then
    echo "守护进程已在运行 (pid=$pid)"
    return 0
  fi
  # 清理残留状态：若上次被强制杀进程，可能仍处于 restrict/关 Wi-Fi 状态
  restore_flags >/dev/null 2>&1
  mode=$(cfg_get MODE)
  if [ "$mode" = "disabled" ]; then
    echo "MODE=disabled，不启动守护进程"
    return 0
  fi
  rm -f "$PIDFILE" 2>/dev/null
  # 脱离当前会话与进程组，避免脚本退出时被一起杀掉
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$DAEMON" >/dev/null 2>&1 </dev/null &
  else
    nohup sh "$DAEMON" >/dev/null 2>&1 </dev/null &
  fi
  local w=0
  while [ "$w" -lt 8 ]; do
    sleep 0.5
    w=$((w + 1))
    if pid=$(daemon_pid); then
      echo "守护进程已启动 (pid=$pid, mode=$mode)"
      return 0
    fi
  done
  echo "守护进程启动失败，请查看日志: $LOG"
  return 1
}

cmd_stop() {
  local pid="" p cmd i=0
  if pid=$(daemon_pid); then
    kill -TERM "$pid" 2>/dev/null
  fi
  # 兜底：只清理命令行恰好是 "sh <本模块>/bin/wifi_guardd.sh" 的残留守护进程
  # 注意不能用子串匹配，否则会误杀命令行里包含该路径的 shell(su -c / adb shell)
  for p in /proc/[0-9]*; do
    p=${p#/proc/}
    [ "$p" = "$$" ] && continue
    [ -r "/proc/$p/cmdline" ] || continue
    cmd=$(tr '\000' ' ' 2>/dev/null < "/proc/$p/cmdline")
    case "$cmd" in
      "sh $DAEMON"*|"/system/bin/sh $DAEMON"*|"$DAEMON"*) kill -TERM "$p" 2>/dev/null ;;
    esac
  done
  i=0
  while [ "$i" -lt 40 ]; do
    if pid=$(daemon_pid); then
      sleep 0.2
      i=$((i + 1))
    else
      break
    fi
  done
  if pid=$(daemon_pid); then
    kill -KILL "$pid" 2>/dev/null
  fi
  rm -f "$PIDFILE" 2>/dev/null
  restore_flags
  echo "守护进程已停止"
}

cmd_restart() { cmd_stop >/dev/null 2>&1; cmd_start; }

cmd_enable() {
  ensure_dirs
  rm -f "$DISABLED_FILE" 2>/dev/null
  if [ "$(cfg_get MODE)" != "disabled" ] && ! daemon_pid >/dev/null 2>&1; then
    cmd_start
  else
    echo "模块已启用 (mode=$(cfg_get MODE))"
  fi
}

cmd_disable() {
  ensure_dirs
  date '+%Y-%m-%d %H:%M:%S' > "$DISABLED_FILE" 2>/dev/null
  cmd_stop >/dev/null 2>&1
  echo "模块已禁用（service.sh 开机不再自动启动；Wi-Fi 状态已恢复）"
}

set_config_key() {
  local key="$1" val="$2" raw="$2" tmp line
  case "$key" in
    MODE) case "$val" in enabled|monitor|disabled) ;; *) echo "无效 MODE: $val (可选 enabled|monitor|disabled)"; return 1 ;; esac ;;
    RSSI_OBSERVE) int_between "$val" -100 -30 || { echo "RSSI_OBSERVE 需为 -100~-30 整数"; return 1; } ;;
    RSSI_FAST) int_between "$val" -100 -30 || { echo "RSSI_FAST 需为 -100~-30 整数"; return 1; } ;;
    RSSI_RECOVER) int_between "$val" -100 -30 || { echo "RSSI_RECOVER 需为 -100~-30 整数"; return 1; } ;;
    WEAK_DURATION) int_between "$val" 0 3600 || { echo "WEAK_DURATION 需为 0~3600"; return 1; } ;;
    COOLDOWN) int_between "$val" 0 86400 || { echo "COOLDOWN 需为 0~86400"; return 1; } ;;
    FAST_QUALITY|INTERNET_CHECK|INTERNET_DOWN_DISCONNECT|REJOIN_SCAN|TOGGLE_REENABLE|RECONNECT_GUARD|REQUIRE_MOBILE_DATA)
      is_bit "$val" || { echo "$key 需为 0 或 1"; return 1; } ;;
    GW_LOSS_BAD) int_between "$val" 1 100 || { echo "GW_LOSS_BAD 需为 1~100"; return 1; } ;;
    GW_RTT_BAD) int_between "$val" 10 10000 || { echo "GW_RTT_BAD 需为 10~10000"; return 1; } ;;
    LINK_RATE_MIN) int_between "$val" 0 1000 || { echo "LINK_RATE_MIN 需为 0~1000"; return 1; } ;;
    PING_COUNT) int_between "$val" 1 5 || { echo "PING_COUNT 需为 1~5"; return 1; } ;;
    PING_TIMEOUT) int_between "$val" 1 5 || { echo "PING_TIMEOUT 需为 1~5"; return 1; } ;;
    PING_INTERVAL)
      case "$val" in 0.[1-9]|0.[1-9][0-9]|1|1.[0-9]|1.[0-9][0-9]|2|2.0) ;; *) echo "PING_INTERVAL 需为 0.1~2.0"; return 1 ;; esac ;;
    QUALITY_STABLE_INTERVAL) int_between "$val" 0 86400 || { echo "QUALITY_STABLE_INTERVAL 需为 0~86400"; return 1; } ;;
    QUALITY_WEAK_INTERVAL|INTERVAL_SCREEN_ON|INTERVAL_SCREEN_OFF|INTERVAL_WEAK|INTERVAL_TRANSITION|RECONNECT_CHECK_INTERVAL)
      int_between "$val" 1 3600 || { echo "$key 需为 1~3600"; return 1; } ;;
    HEARTBEAT_SECONDS) int_between "$val" 0 86400 || { echo "HEARTBEAT_SECONDS 需为 0~86400"; return 1; } ;;
    DISCONNECT_METHOD) case "$val" in restrict|toggle) ;; *) echo "DISCONNECT_METHOD 可选 restrict|toggle"; return 1 ;; esac ;;
    RESTRICT_SUB_ID) case "$val" in auto|'') val=auto ;; *) int_between "$val" 1 99 || { echo "RESTRICT_SUB_ID 可选 auto 或 1~99"; return 1; } ;; esac ;;
    SWITCH_VERIFY_WAIT) int_between "$val" 1 30 || { echo "SWITCH_VERIFY_WAIT 需为 1~30"; return 1; } ;;
    SCREEN_SOURCE) case "$val" in auto|sysfs|dumpsys) ;; *) echo "SCREEN_SOURCE 可选 auto|sysfs|dumpsys"; return 1 ;; esac ;;
    MAX_LOG_KB) int_between "$val" 16 10240 || { echo "MAX_LOG_KB 需为 16~10240"; return 1; } ;;
    LOG_BACKUPS) int_between "$val" 0 5 || { echo "LOG_BACKUPS 需为 0~5"; return 1; } ;;
    INET_TARGETS)
      case "$val" in ''|*[!0-9.a-zA-Z\ ]*) echo "INET_TARGETS 仅允许空格分隔的 IP/域名"; return 1 ;; esac
      val=$(printf '%s' "$val" | tr -s ' ' | sed 's/^ //; s/ $//')
      [ -n "$val" ] || { echo "INET_TARGETS 不能为空"; return 1; }
      raw="$val" ;;
    *) echo "未知配置项: $key"; return 1 ;;
  esac
  # 写回配置文件(保留注释，替换同名键；不存在则追加)
  ensure_dirs
  tmp="$DATA_DIR/config.conf.tmp"
  : > "$tmp"
  local found=0 line
  if [ -f "$CONFIG" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "$key="*) printf '%s=%s\n' "$key" "$val" >> "$tmp"; found=1 ;;
        *) printf '%s\n' "$line" >> "$tmp" ;;
      esac
    done < "$CONFIG"
  fi
  if [ "$found" = "0" ]; then printf '%s=%s\n' "$key" "$val" >> "$tmp"; fi
  mv -f "$tmp" "$CONFIG"
  echo "已设置 $key=$val"
  return 0
}

reload_if_running() {
  if daemon_pid >/dev/null 2>&1; then
    cmd_restart >/dev/null 2>&1
    echo "守护进程已重启以应用新配置"
  fi
}

cmd_set_config() { # key=value ...
  local kv k v rc=0 changed=0
  ensure_dirs
  for kv in "$@"; do
    k=${kv%%=*}
    v=${kv#*=}
    if [ "$k" = "$kv" ]; then echo "参数格式应为 key=value: $kv"; rc=1; continue; fi
    set_config_key "$k" "$v" || rc=1
    changed=1
  done
  [ "$rc" = "0" ] && [ "$changed" = "1" ] && reload_if_running
  return "$rc"
}

cmd_mode() {
  case "$1" in
    enabled|monitor|disabled) set_config_key MODE "$1" >/dev/null || return 1 ;;
    *) echo "用法: $0 mode <enabled|monitor|disabled>"; return 1 ;;
  esac
  if daemon_pid >/dev/null 2>&1; then cmd_restart; else
    [ "$1" != "disabled" ] && cmd_start || echo "当前 MODE=$1，守护进程未运行"
  fi
}

# ---------------- 状态展示 ----------------
probe_text() {
  local out probed=""
  if out=$(GUARD_DATA_DIR="$DATA_DIR" MODDIR="$MODDIR" sh "$DAEMON" --probe 2>/dev/null); then
    printf '%s\n' "$out"
  else
    printf 'connected=0 ssid="" bssid=NA rssi=NA band=? freq=NA txrate=NA rxrate=NA default_dev=none screen=? mobile_data=? src=none\n'
  fi
}

cmd_status() {
  local pid mode phase p ssid
  mode=$(cfg_get MODE)
  echo "== wifi_weak_guard v2.0.1 状态 =="
  if daemon_pid >/dev/null 2>&1; then
    echo "守护进程: 运行中 (pid=$(daemon_pid))"
  else
    echo "守护进程: 未运行"
  fi
  echo "禁用标记: $([ -f "$DISABLED_FILE" ] && echo 存在 || echo 无) | MODE=$mode"
  echo "运行阶段: $(kv_get "$STATUS_FILE" PHASE unknown) | 更新于 uptime=$(kv_get "$STATUS_FILE" UPDATED -)"
  echo "弱信号持续: $(kv_get "$STATUS_FILE" WEAK_ELAPSED 0)s | 冷却至 uptime=$(kv_get "$STATUS_FILE" COOLDOWN_UNTIL 0)"
  echo "断开方式: $(cfg_get DISCONNECT_METHOD) | 断开冷却: $(cfg_get COOLDOWN)s | 弱信号持续阈值: $(cfg_get WEAK_DURATION)s"
  echo "阈值: 观察 $(cfg_get RSSI_OBSERVE)dBm / 快速 $(cfg_get RSSI_FAST)dBm / 恢复 $(cfg_get RSSI_RECOVER)dBm | 网关丢包>=$(cfg_get GW_LOSS_BAD)% RTT>=$(cfg_get GW_RTT_BAD)ms 速率<$(cfg_get LINK_RATE_MIN)Mbps"
  echo "检测间隔: 亮屏 $(cfg_get INTERVAL_SCREEN_ON)s / 息屏 $(cfg_get INTERVAL_SCREEN_OFF)s / 弱信号 $(cfg_get INTERVAL_WEAK)s | 稳定态质量抽样(亮屏) $(cfg_get QUALITY_STABLE_INTERVAL)s"
  echo
  echo "== 实时探测 =="
  probe_text
  echo
  echo "== 最近缓存 =="
  [ -f "$STATUS_FILE" ] && cat "$STATUS_FILE"
  echo
  echo "== 最近 12 条日志 =="
  [ -f "$LOG" ] && tail -n 12 "$LOG" || echo "(无日志)"
}

cmd_log() {
  local n="${1:-40}"
  is_int "$n" || n=40
  [ -f "$LOG" ] || { echo "(无日志: $LOG)"; return 0; }
  tail -n "$n" "$LOG"
}

cmd_test() {
  echo "== 1) 读取连接状态/RSSI/频段/速率 =="
  probe_text
  echo "== 2) 网关/互联网质量探测(仅只读 ping) =="
  GUARD_DATA_DIR="$DATA_DIR" MODDIR="$MODDIR" sh "$DAEMON" --quality 2>/dev/null || echo "quality=unknown"
  echo "== 3) 相关命令可用性 =="
  for c in iw ping ip cmd; do
    if command -v "$c" >/dev/null 2>&1; then echo "  $c: $(command -v "$c")"; else echo "  $c: 缺失"; fi
  done
  echo "== 4) 断开能力(不实际执行) =="
  echo "  cmd wifi start-restricting-auto-join-to-subscription-id: $(cmd wifi help 2>/dev/null | grep -c 'restricting-auto-join') 个匹配"
}

cmd_metrics() {
  local pid ctime stat_line ut st start_ticks now up clk hz
  echo "== 模块内部指标 =="
  [ -f "$METRICS_FILE" ] && cat "$METRICS_FILE" || echo "(无 metrics)"
  echo "== 系统侧指标(用于功耗对比) =="
  echo "timestamp=$(date '+%Y-%m-%d %H:%M:%S')"
  echo "battery_level=$(dumpsys battery 2>/dev/null | awk '/ level:/{print $2; exit}')"
  echo "battery_status=$(dumpsys battery 2>/dev/null | awk '/ status:/{print $2; exit}')"
  echo "battery_temp=$(dumpsys battery 2>/dev/null | awk '/ temperature:/{print $2; exit}')"
  echo "wifi_num_scans=$(dumpsys wifi 2>/dev/null | sed -n 's/.*mWifiLogProto.numScans=\([0-9][0-9]*\).*/\1/p' | head -n 1)"
  echo "batterystats_uid0=$(dumpsys batterystats 2>/dev/null | grep -m 1 '  UID 0:' | sed 's/^ *//')"
  echo "wakefulness=$(dumpsys power 2>/dev/null | sed -n 's/.*mWakefulness=\([A-Za-z]*\).*/\1/p' | head -n 1)"
  up=$(now_up)
  echo "uptime_sec=$up"
  echo "proc_stat_first_line=$(head -n 1 /proc/stat 2>/dev/null)"
  if pid=$(daemon_pid); then
    stat_line=$(cat "/proc/$pid/stat" 2>/dev/null)
    ut=$(printf '%s' "$stat_line" | awk '{print $14}')
    st=$(printf '%s' "$stat_line" | awk '{print $15}')
    start_ticks=$(printf '%s' "$stat_line" | awk '{print $22}')
    echo "daemon_pid=$pid"
    echo "daemon_utime_ticks=$ut"
    echo "daemon_stime_ticks=$st"
    echo "daemon_start_ticks=$start_ticks"
    clk=$(getconf CLK_TCK 2>/dev/null)
    [ -n "$clk" ] || clk=100
    if is_int "$ut" && is_int "$st" && is_int "$clk"; then
      echo "daemon_cpu_seconds=$(awk -v a="$ut" -v b="$st" -v c="$clk" 'BEGIN{printf "%.2f", (a+b)/c}')"
    fi
    echo "daemon_minflt=$(printf '%s' "$stat_line" | awk '{print $10}')"
    echo "daemon_majflt=$(printf '%s' "$stat_line" | awk '{print $12}')"
    echo "daemon_wchan=$(cat "/proc/$pid/wchan" 2>/dev/null)"
    echo "daemon_voluntary_ctxt=$(awk '/voluntary_ctxt_switches/{print $2}' "/proc/$pid/status" 2>/dev/null)"
    echo "daemon_nonvoluntary_ctxt=$(awk '/nonvoluntary_ctxt_switches/{print $2}' "/proc/$pid/status" 2>/dev/null)"
  else
    echo "daemon_pid=none"
  fi
}

cmd_status_json() {
  local probe pid mode phase cu now cooldown_rem running=0 disabled=0 mk k line
  ensure_dirs
  probe=$(probe_text)
  pid=$(daemon_pid 2>/dev/null)
  if [ -n "$pid" ]; then running=1; else pid=""; fi
  mode=$(cfg_get MODE)
  phase=$(kv_get "$STATUS_FILE" PHASE idle)
  now=$(now_up)
  cu=$(kv_get "$STATUS_FILE" COOLDOWN_UNTIL 0)
  is_int "$cu" || cu=0
  cooldown_rem=$((cu - now))
  [ "$cooldown_rem" -gt 0 ] || cooldown_rem=0
  [ -f "$DISABLED_FILE" ] && disabled=1

  # 单次 awk 生成完整 JSON：避免几十次 sed/tr 子进程 fork，WebUI 轮询不再卡 4~5 秒
  {
    printf 'probe\t%s\n' "$probe"
    printf 'mode\t%s\n' "$mode"
    printf 'disabled\t%s\n' "$disabled"
    printf 'running\t%s\n' "$running"
    printf 'pid\t%s\n' "$pid"
    printf 'phase\t%s\n' "$phase"
    printf 'cooldown_rem\t%s\n' "$cooldown_rem"
    for k in Q_STATUS Q_GW Q_LOSS Q_RTT Q_INET Q_LINK_BAD WEAK_ELAPSED WEAK_START RESTRICT_ACTIVE UPDATED; do
      case "$k" in
        Q_STATUS) printf 'st.%s\t%s\n' "$k" "$(kv_get "$STATUS_FILE" Q_STATUS unknown)" ;;
        Q_GW)     printf 'st.%s\t%s\n' "$k" "$(kv_get "$STATUS_FILE" Q_GW '')" ;;
        Q_LOSS)   printf 'st.%s\t%s\n' "$k" "$(kv_get "$STATUS_FILE" Q_LOSS '')" ;;
        Q_RTT)    printf 'st.%s\t%s\n' "$k" "$(kv_get "$STATUS_FILE" Q_RTT '')" ;;
        Q_INET)   printf 'st.%s\t%s\n' "$k" "$(kv_get "$STATUS_FILE" Q_INET unknown)" ;;
        Q_LINK_BAD) printf 'st.%s\t%s\n' "$k" "$(kv_get "$STATUS_FILE" Q_LINK_BAD 0)" ;;
        WEAK_ELAPSED) printf 'st.%s\t%s\n' "$k" "$(kv_get "$STATUS_FILE" WEAK_ELAPSED 0)" ;;
        WEAK_START) printf 'st.%s\t%s\n' "$k" "$(kv_get "$STATUS_FILE" WEAK_START 0)" ;;
        RESTRICT_ACTIVE) printf 'st.%s\t%s\n' "$k" "$(kv_get "$STATUS_FILE" RESTRICT_ACTIVE 0)" ;;
        UPDATED) printf 'st.%s\t%s\n' "$k" "$(kv_get "$STATUS_FILE" UPDATED 0)" ;;
      esac
    done
    for mk in CYCLES QUALITY_PROBES DISCONNECTS WOULD_DISCONNECTS DISCONNECT_SKIPPED SWITCH_OK SWITCH_FAIL RECONNECT_GUARDS FAST_DISCONNECTS WEAK_DISCONNECTS DAEMON_RESTARTS; do
      printf 'metric\t%s\t%s\n' "$mk" "$(kv_get "$METRICS_FILE" "$mk" 0)"
    done
    if [ -n "$CFG_NORM" ]; then
      while IFS= read -r line; do
        case "$line" in *=*) printf 'cfg\t%s\n' "$line" ;; esac
      done <<EOF
$CFG_NORM
EOF
    fi
  } | awk -F '\t' '
    function esc(s) {
      if (s == "") return "";
      gsub(/\t/, " ", s); gsub(/\r/, "", s); gsub(/\n/, " ", s);
      gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s);
      return s;
    }
    function jnum(s) { return (s == "" ? 0 : s + 0); }
    BEGIN {
      p["connected"]="0"; p["ssid"]=""; p["rssi"]=""; p["band"]="?"; p["freq"]="";
      p["txrate"]=""; p["rxrate"]=""; p["default_dev"]="none"; p["screen"]="?"; p["mobile_data"]="?";
      def["MODE"]="enabled"; def["DISCONNECT_METHOD"]="restrict";
      def["RSSI_OBSERVE"]="-78"; def["RSSI_FAST"]="-83"; def["RSSI_RECOVER"]="-72";
      def["WEAK_DURATION"]="20"; def["COOLDOWN"]="90"; def["FAST_QUALITY"]="1";
      def["GW_LOSS_BAD"]="50"; def["GW_RTT_BAD"]="200"; def["LINK_RATE_MIN"]="6";
      def["INTERNET_CHECK"]="1"; def["INET_TARGETS"]="223.5.5.5 119.29.29.29"; def["INTERNET_DOWN_DISCONNECT"]="0";
      def["INTERVAL_SCREEN_ON"]="20"; def["INTERVAL_SCREEN_OFF"]="90"; def["INTERVAL_WEAK"]="5";
      def["QUALITY_STABLE_INTERVAL"]="120"; def["QUALITY_WEAK_INTERVAL"]="10"; def["HEARTBEAT_SECONDS"]="600";
      def["PING_COUNT"]="3"; def["PING_TIMEOUT"]="1"; def["PING_INTERVAL"]="0.3";
      def["RESTRICT_SUB_ID"]="auto"; def["REJOIN_SCAN"]="1"; def["RECONNECT_GUARD"]="1";
      def["RECONNECT_CHECK_INTERVAL"]="10"; def["REQUIRE_MOBILE_DATA"]="1"; def["SWITCH_VERIFY_WAIT"]="4";
      def["TOGGLE_REENABLE"]="1"; def["SCREEN_SOURCE"]="auto"; def["MAX_LOG_KB"]="256"; def["LOG_BACKUPS"]="2";
      ck="MODE DISCONNECT_METHOD RSSI_OBSERVE RSSI_FAST RSSI_RECOVER WEAK_DURATION COOLDOWN FAST_QUALITY GW_LOSS_BAD GW_RTT_BAD LINK_RATE_MIN INTERNET_CHECK INET_TARGETS INTERNET_DOWN_DISCONNECT INTERVAL_SCREEN_ON INTERVAL_SCREEN_OFF INTERVAL_WEAK QUALITY_STABLE_INTERVAL QUALITY_WEAK_INTERVAL HEARTBEAT_SECONDS PING_COUNT PING_TIMEOUT PING_INTERVAL RESTRICT_SUB_ID REJOIN_SCAN RECONNECT_GUARD RECONNECT_CHECK_INTERVAL REQUIRE_MOBILE_DATA SWITCH_VERIFY_WAIT TOGGLE_REENABLE SCREEN_SOURCE MAX_LOG_KB LOG_BACKUPS";
    }
    $1=="probe" {
      s=$2;
      while (match(s, /[A-Za-z_]+=("[^"]*"|[^ ]*)/)) {
        tok=substr(s,RSTART,RLENGTH); s=substr(s,RSTART+RLENGTH);
        eq=index(tok,"="); pk=substr(tok,1,eq-1); pv=substr(tok,eq+1);
        if (substr(pv,1,1)=="\"") pv=substr(pv,2,length(pv)-2);
        p[pk]=pv;
      }
      next
    }
    $1=="cfg" { eq=index($2,"="); if (eq>0) cv[substr($2,1,eq-1)]=substr($2,eq+1); next }
    $1=="metric" { mv[$2]=$3; mo[++mn]=$2; next }
    $1!="" { v[$1]=$2; next }
    END {
      printf "{\n"
      printf "  \"module\": {\"id\":\"wifi_weak_guard\",\"version\":\"v2.0.1\",\"code\":201},\n"
      printf "  \"mode\": \"%s\",\n", esc(v["mode"])
      printf "  \"disabled\": %s,\n", (v["disabled"]=="1" ? "true" : "false")
      printf "  \"daemon\": {\"running\": %s, \"pid\": \"%s\"},\n", (v["running"]=="1" ? "true" : "false"), esc(v["pid"])
      printf "  \"phase\": \"%s\",\n", esc(v["phase"])
      printf "  \"wifi\": {\"connected\": %s, \"ssid\": \"%s\", \"rssi\": \"%s\", \"band\": \"%s\", \"freq\": \"%s\", \"txrate\": \"%s\", \"rxrate\": \"%s\"},\n", \
        (p["connected"]=="1" ? "true" : "false"), esc(p["ssid"]), esc(p["rssi"]), esc(p["band"]), esc(p["freq"]), esc(p["txrate"]), esc(p["rxrate"])
      printf "  \"quality\": {\"status\": \"%s\", \"gw\": \"%s\", \"loss\": \"%s\", \"rtt\": \"%s\", \"inet\": \"%s\", \"link_bad\": \"%s\"},\n", \
        esc(v["st.Q_STATUS"]), esc(v["st.Q_GW"]), esc(v["st.Q_LOSS"]), esc(v["st.Q_RTT"]), esc(v["st.Q_INET"]), esc(v["st.Q_LINK_BAD"])
      printf "  \"network\": {\"default_dev\": \"%s\", \"screen\": \"%s\", \"mobile_data\": \"%s\"},\n", \
        esc(p["default_dev"]), esc(p["screen"]), esc(p["mobile_data"])
      printf "  \"state\": {\"weak_elapsed\": %d, \"weak_start\": %d, \"cooldown_remaining\": %d, \"restrict_active\": %d, \"updated\": %d},\n", \
        jnum(v["st.WEAK_ELAPSED"]), jnum(v["st.WEAK_START"]), jnum(v["cooldown_rem"]), jnum(v["st.RESTRICT_ACTIVE"]), jnum(v["st.UPDATED"])
      printf "  \"metrics\": {"
      for (i=1; i<=mn; i++) { k=mo[i]; printf "%s\"%s\": %d", (i>1?", ":""), k, jnum(mv[k]) }
      printf "},\n"
      printf "  \"config\": {"
      cn=split(ck, cko, " ")
      for (i=1; i<=cn; i++) {
        k=cko[i]; val=(k in cv && cv[k]!="") ? cv[k] : def[k];
        printf "%s\"%s\": \"%s\"", (i>1?", ":""), k, esc(val)
      }
      printf "}\n"
      printf "}\n"
    }
  '
}

cmd_get_config() {
  local k
  echo "# $CONFIG"
  for k in $CFG_KEYS; do printf '%s=%s\n' "$k" "$(cfg_get "$k")"; done
}

# ---------------- 其他 ----------------
cmd_uninstall() {
  cmd_stop >/dev/null 2>&1
  rm -rf "$DATA_DIR" 2>/dev/null
  echo "已停止守护进程并清理运行数据 ($DATA_DIR)，Wi-Fi 状态已恢复。"
  echo "如需彻底移除模块: 在 KernelSU/Magisk 管理器中卸载 wifi_weak_guard，或删除 $MODDIR 后重启。"
}

cmd_version() { echo "wifi_weak_guard v2.0.1 (code 201)"; }

# ---------------- 入口 ----------------
case "$1" in
  start) cmd_start ;;
  stop) cmd_stop ;;
  restart) cmd_restart ;;
  enable) cmd_enable ;;
  disable) cmd_disable ;;
  mode) shift; cmd_mode "$@" ;;
  status) cmd_status ;;
  status-json) cmd_status_json ;;
  metrics) cmd_metrics ;;
  test) cmd_test ;;
  log) shift; cmd_log "$@" ;;
  get-config) cmd_get_config ;;
  set-config) shift; cmd_set_config "$@" ;;
  set-one) shift; set_config_key "$1" "$2" && reload_if_running ;;
  uninstall) cmd_uninstall ;;
  version) cmd_version ;;
  --probe) probe_text ;;
  *)
    echo "用法: $0 {start|stop|restart|enable|disable|mode <enabled|monitor|disabled>|status|status-json|metrics|test|log [行数]|get-config|set-config k=v...|uninstall|version}"
    exit 1
    ;;
esac