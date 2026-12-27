#!/system/bin/sh
# ============================================================
# wifi_guardd.sh — 弱信号 Wi-Fi 守护进程 v2.0.2 (KernelSU root)
# 适用: KernelSU root 环境（不同 Android/ROM 的命令支持不同，请先用 wifi_guard.sh test 检查）
#
# 只读采集: iw link -> RSSI/频段/链路速率; ping 网关/国内目标 -> 链路质量
# 只操作 Wi-Fi: restrict(断开当前关联，不关射频) / toggle(关闭 Wi-Fi，兼容)
# 不修改: SIM/移动数据开关/APN/路由表/rmnet/代理规则/系统分区
#
# 调试入口: GUARD_SIM_RSSI=-85 GUARD_SIM_TX=12 ./wifi_guardd.sh --probe
# CLI: --probe 单次读取当前状态；--quality 单次网关/互联网质量探测
# ============================================================

MODDIR="${MODDIR:-/data/adb/modules/wifi_weak_guard}"
DATA_DIR="${GUARD_DATA_DIR:-/data/adb/wifi_weak_guard}"
CONFIG="$DATA_DIR/config.conf"
LOG="$DATA_DIR/wifi_guard.log"
RUN_DIR="$DATA_DIR/run"
STATE_FILE="$DATA_DIR/state"
STATUS_FILE="$DATA_DIR/status"
METRICS_FILE="$DATA_DIR/metrics"
PIDFILE="$RUN_DIR/guard.pid"
WLAN_IF="${WLAN_IF:-wlan0}"
BRIGHT_FILE="/sys/class/backlight/panel0-backlight/brightness"

# ---------------- 默认配置 ----------------
MODE=enabled
RSSI_OBSERVE=-78
RSSI_FAST=-83
RSSI_RECOVER=-72
WEAK_DURATION=20
COOLDOWN=90
FAST_QUALITY=1
GW_LOSS_BAD=50
GW_RTT_BAD=200
LINK_RATE_MIN=6
PING_COUNT=3
PING_TIMEOUT=1
PING_INTERVAL=0.3
QUALITY_STABLE_INTERVAL=120
QUALITY_WEAK_INTERVAL=10
INTERNET_CHECK=1
INET_TARGETS="223.5.5.5 119.29.29.29"
INTERNET_DOWN_DISCONNECT=0
INTERVAL_SCREEN_ON=20
INTERVAL_SCREEN_OFF=90
INTERVAL_WEAK=5
INTERVAL_TRANSITION=2
HEARTBEAT_SECONDS=600
DISCONNECT_METHOD=restrict
RESTRICT_SUB_ID=auto
REJOIN_SCAN=1
TOGGLE_REENABLE=1
RECONNECT_GUARD=1
RECONNECT_CHECK_INTERVAL=10
REQUIRE_MOBILE_DATA=1
SWITCH_VERIFY_WAIT=4
SCREEN_SOURCE=auto
MAX_LOG_KB=256
LOG_BACKUPS=2

# ---------------- 运行时状态 ----------------
NOW=0
SCR="?"
PHASE="OK"                 # OK | OBSERVE | COOLDOWN
WEAK_START=0
WEAK_ELAPSED=0
COOLDOWN_UNTIL=0
RESTRICT_ACTIVE=0
RESTRICTED_SUB=""
WIFI_DISABLED_BY_US=0

# Wi-Fi 采集结果
W_CONN=0
W_SSID=""
W_BSSID=""
W_RSSI=""
W_FREQ=""
W_BAND=""
W_TXRATE=""
W_RXRATE=""
W_SRC="none"

# 质量探测结果
Q_TS=0
Q_GW=""
Q_LOSS=""
Q_RTT=""
Q_INET="unknown"
Q_LINK_BAD=0
Q_STATUS="unknown"

# 计数器(持久化到 metrics)
M_CYCLES=0
M_PROBES=0
M_DISCONNECTS=0
M_WOULD=0
M_SKIPPED=0
M_SWITCH_OK=0
M_SWITCH_FAIL=0
M_GUARD=0
M_RESTARTS=0
M_FAST=0
M_WEAK=0
M_SAVE_TICK=0

LAST_W_CONN="-1"
LAST_HB=0
LAST_Q_PROBE=0
LAST_Q_SIG=""

mkdir -p "$DATA_DIR" "$RUN_DIR" 2>/dev/null

# ---------------- 基础工具 ----------------
is_int() {
  case "$1" in
    ''|'-') return 1 ;;
    -*) case "${1#-}" in ''|*[!0-9]*) return 1 ;; esac; return 0 ;;
    *[!0-9]*) return 1 ;;
  esac
  return 0
}

int_in_range() { # value min max
  is_int "$1" || return 1
  [ "$1" -ge "$2" ] 2>/dev/null && [ "$1" -le "$3" ] 2>/dev/null
}

is_bit() { [ "$1" = "0" ] || [ "$1" = "1" ]; }

get_now() {
  local up _
  read up _ < /proc/uptime 2>/dev/null
  up=${up%%.*}
  case "$up" in ''|*[!0-9]*) up=0 ;; esac
  NOW=$up
}

# ---------------- 配置解析(白名单，不 source) ----------------
load_config() {
  local k v line cfg_norm=""
  if [ -f "$CONFIG" ]; then
    # 用一次 awk 归一化(去 CR/注释/首尾空白/引号)，避免逐行 fork sed/tr 拖慢启动
    cfg_norm=$(awk '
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
    while IFS='=' read -r k v; do
      case "$k" in ''|\#*) continue ;; esac
      case "$k" in
        MODE) case "$v" in enabled|monitor|disabled) MODE="$v" ;; esac ;;
        RSSI_OBSERVE|RSSI_DISCONNECT) int_in_range "$v" -100 -30 && RSSI_OBSERVE="$v" ;;
        RSSI_FAST) int_in_range "$v" -100 -30 && RSSI_FAST="$v" ;;
        RSSI_RECOVER) int_in_range "$v" -100 -30 && RSSI_RECOVER="$v" ;;
        WEAK_DURATION|DISCONNECT_DELAY) int_in_range "$v" 0 3600 && WEAK_DURATION="$v" ;;
        COOLDOWN) int_in_range "$v" 0 86400 && COOLDOWN="$v" ;;
        FAST_QUALITY) is_bit "$v" && FAST_QUALITY="$v" ;;
        GW_LOSS_BAD) int_in_range "$v" 1 100 && GW_LOSS_BAD="$v" ;;
        GW_RTT_BAD) int_in_range "$v" 10 10000 && GW_RTT_BAD="$v" ;;
        LINK_RATE_MIN) int_in_range "$v" 0 1000 && LINK_RATE_MIN="$v" ;;
        PING_COUNT) int_in_range "$v" 1 5 && PING_COUNT="$v" ;;
        PING_TIMEOUT) int_in_range "$v" 1 5 && PING_TIMEOUT="$v" ;;
        PING_INTERVAL)
          case "$v" in 0.[1-9]|0.[1-9][0-9]|1|1.[0-9]|1.[0-9][0-9]|2|2.0) PING_INTERVAL="$v" ;; esac ;;
        QUALITY_STABLE_INTERVAL) int_in_range "$v" 0 86400 && QUALITY_STABLE_INTERVAL="$v" ;;
        QUALITY_WEAK_INTERVAL) int_in_range "$v" 1 3600 && QUALITY_WEAK_INTERVAL="$v" ;;
        INTERNET_CHECK) is_bit "$v" && INTERNET_CHECK="$v" ;;
        INET_TARGETS) case "$v" in *[!0-9.a-zA-Z\ ]*) ;; *) [ -n "$v" ] && INET_TARGETS="$v" ;; esac ;;
        INTERNET_DOWN_DISCONNECT) is_bit "$v" && INTERNET_DOWN_DISCONNECT="$v" ;;
        INTERVAL_SCREEN_ON|CHECK_INTERVAL) int_in_range "$v" 1 3600 && INTERVAL_SCREEN_ON="$v" ;;
        INTERVAL_SCREEN_OFF) int_in_range "$v" 1 3600 && INTERVAL_SCREEN_OFF="$v" ;;
        INTERVAL_WEAK) int_in_range "$v" 1 3600 && INTERVAL_WEAK="$v" ;;
        INTERVAL_TRANSITION) int_in_range "$v" 1 3600 && INTERVAL_TRANSITION="$v" ;;
        HEARTBEAT_SECONDS) int_in_range "$v" 0 86400 && HEARTBEAT_SECONDS="$v" ;;
        DISCONNECT_METHOD)
          case "$v" in restrict|toggle) DISCONNECT_METHOD="$v" ;; iw|link) DISCONNECT_METHOD=restrict ;; esac ;;
        RESTRICT_SUB_ID)
          case "$v" in auto) RESTRICT_SUB_ID=auto ;; *) int_in_range "$v" 1 99 && RESTRICT_SUB_ID="$v" ;; esac ;;
        REJOIN_SCAN) is_bit "$v" && REJOIN_SCAN="$v" ;;
        TOGGLE_REENABLE) is_bit "$v" && TOGGLE_REENABLE="$v" ;;
        RECONNECT_GUARD) is_bit "$v" && RECONNECT_GUARD="$v" ;;
        RECONNECT_CHECK_INTERVAL) int_in_range "$v" 1 3600 && RECONNECT_CHECK_INTERVAL="$v" ;;
        REQUIRE_MOBILE_DATA) is_bit "$v" && REQUIRE_MOBILE_DATA="$v" ;;
        SWITCH_VERIFY_WAIT) int_in_range "$v" 1 30 && SWITCH_VERIFY_WAIT="$v" ;;
        SCREEN_SOURCE) case "$v" in auto|sysfs|dumpsys) SCREEN_SOURCE="$v" ;; esac ;;
        MAX_LOG_KB) int_in_range "$v" 16 10240 && MAX_LOG_KB="$v" ;;
        LOG_BACKUPS) int_in_range "$v" 0 5 && LOG_BACKUPS="$v" ;;
      esac
    done <<EOF
$cfg_norm
EOF
  fi

  # 交叉/范围保护
  [ "$RSSI_OBSERVE" -ge -100 ] && [ "$RSSI_OBSERVE" -le -30 ] || RSSI_OBSERVE=-78
  [ "$RSSI_RECOVER" -ge -100 ] && [ "$RSSI_RECOVER" -le -30 ] || RSSI_RECOVER=-72
  if [ "$RSSI_RECOVER" -le "$RSSI_OBSERVE" ]; then
    RSSI_OBSERVE=-78
    RSSI_RECOVER=-72
  fi
  [ "$RSSI_FAST" -ge -100 ] && [ "$RSSI_FAST" -le -30 ] || RSSI_FAST=-83
  if [ "$RSSI_FAST" -ge "$RSSI_OBSERVE" ]; then
    RSSI_FAST=$((RSSI_OBSERVE - 5))
    [ "$RSSI_FAST" -lt -100 ] && RSSI_FAST=-100
  fi
  [ "$INTERVAL_WEAK" -ge 1 ] || INTERVAL_WEAK=5
  [ "$INTERVAL_SCREEN_ON" -ge 1 ] || INTERVAL_SCREEN_ON=20
  [ "$INTERVAL_SCREEN_OFF" -ge 1 ] || INTERVAL_SCREEN_OFF=90
}
# ---------------- 日志(事件驱动 + 大小轮转) ----------------
rotate_log() {
  local i="$LOG_BACKUPS"
  if [ "$LOG_BACKUPS" -le 0 ]; then
    : > "$LOG" 2>/dev/null
    return 0
  fi
  while [ "$i" -gt 1 ]; do
    mv -f "$LOG.$((i - 1))" "$LOG.$i" 2>/dev/null
    i=$((i - 1))
  done
  mv -f "$LOG" "$LOG.1" 2>/dev/null
  : > "$LOG" 2>/dev/null
}

log() {
  local ts sz
  [ -f "$LOG" ] || : > "$LOG" 2>/dev/null
  ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
  printf '[%s] %s\n' "$ts" "$*" >> "$LOG" 2>/dev/null
  sz=$(wc -c < "$LOG" 2>/dev/null)
  case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
  if [ "$sz" -gt $((MAX_LOG_KB * 1024)) ]; then
    rotate_log
  fi
}

# ---------------- 指标持久化 ----------------
load_metrics() {
  [ -f "$METRICS_FILE" ] || return 0
  local k v
  while IFS='=' read -r k v; do
    is_int "$v" || continue
    case "$k" in
      CYCLES) M_CYCLES="$v" ;;
      QUALITY_PROBES) M_PROBES="$v" ;;
      DISCONNECTS) M_DISCONNECTS="$v" ;;
      WOULD_DISCONNECTS) M_WOULD="$v" ;;
      DISCONNECT_SKIPPED) M_SKIPPED="$v" ;;
      SWITCH_OK) M_SWITCH_OK="$v" ;;
      SWITCH_FAIL) M_SWITCH_FAIL="$v" ;;
      RECONNECT_GUARDS) M_GUARD="$v" ;;
      FAST_DISCONNECTS) M_FAST="$v" ;;
      WEAK_DISCONNECTS) M_WEAK="$v" ;;
      DAEMON_RESTARTS) M_RESTARTS="$v" ;;
    esac
  done < "$METRICS_FILE"
}

save_metrics() {
  local tmp="$METRICS_FILE.tmp"
  {
    printf 'CYCLES=%s\n' "$M_CYCLES"
    printf 'QUALITY_PROBES=%s\n' "$M_PROBES"
    printf 'DISCONNECTS=%s\n' "$M_DISCONNECTS"
    printf 'WOULD_DISCONNECTS=%s\n' "$M_WOULD"
    printf 'DISCONNECT_SKIPPED=%s\n' "$M_SKIPPED"
    printf 'SWITCH_OK=%s\n' "$M_SWITCH_OK"
    printf 'SWITCH_FAIL=%s\n' "$M_SWITCH_FAIL"
    printf 'RECONNECT_GUARDS=%s\n' "$M_GUARD"
    printf 'FAST_DISCONNECTS=%s\n' "$M_FAST"
    printf 'WEAK_DISCONNECTS=%s\n' "$M_WEAK"
    printf 'DAEMON_RESTARTS=%s\n' "$M_RESTARTS"
  } > "$tmp" 2>/dev/null && mv -f "$tmp" "$METRICS_FILE" 2>/dev/null
}

save_metrics_maybe() {
  M_SAVE_TICK=$((M_SAVE_TICK + 1))
  if [ "$M_SAVE_TICK" -ge 10 ]; then
    M_SAVE_TICK=0
    save_metrics
  fi
}

# ---------------- 状态持久化 ----------------
save_state() {
  local tmp="$STATE_FILE.tmp"
  {
    printf 'PHASE=%s\n' "$PHASE"
    printf 'COOLDOWN_UNTIL=%s\n' "$COOLDOWN_UNTIL"
    printf 'RESTRICT_ACTIVE=%s\n' "$RESTRICT_ACTIVE"
    printf 'RESTRICTED_SUB=%s\n' "$RESTRICTED_SUB"
    printf 'WIFI_DISABLED_BY_US=%s\n' "$WIFI_DISABLED_BY_US"
    printf 'UPDATED=%s\n' "$NOW"
  } > "$tmp" 2>/dev/null && mv -f "$tmp" "$STATE_FILE" 2>/dev/null
}

load_state() {
  RESTRICT_ACTIVE=0
  RESTRICTED_SUB=""
  WIFI_DISABLED_BY_US=0
  COOLDOWN_UNTIL=0
  local k v
  if [ -f "$STATE_FILE" ]; then
    while IFS='=' read -r k v; do
      case "$k" in
        RESTRICT_ACTIVE) [ "$v" = "1" ] && RESTRICT_ACTIVE=1 ;;
        RESTRICTED_SUB) is_int "$v" && RESTRICTED_SUB="$v" ;;
        WIFI_DISABLED_BY_US) [ "$v" = "1" ] && WIFI_DISABLED_BY_US=1 ;;
        COOLDOWN_UNTIL) is_int "$v" && COOLDOWN_UNTIL="$v" ;;
      esac
    done < "$STATE_FILE"
  fi
  COOLDOWN_UNTIL=0
  # 上次异常退出/重启时若仍处于断开状态，先立即恢复，避免卡在断网/受限制状态
  if [ "$RESTRICT_ACTIVE" = "1" ] || [ "$WIFI_DISABLED_BY_US" = "1" ]; then
    log "event=RECOVER_ON_START restrict_active=$RESTRICT_ACTIVE restricted_sub=${RESTRICTED_SUB:-NA} wifi_off_by_us=$WIFI_DISABLED_BY_US"
    restore_wifi 1
  fi
  save_state
}

write_status() {
  local tmp="$STATUS_FILE.tmp" iv="${1:-}"
  {
    printf 'PHASE=%s\n' "$PHASE"
    printf 'INTERVAL=%s\n' "$iv"
    printf 'UPDATED=%s\n' "$NOW"
    printf 'RSSI=%s\n' "${W_RSSI:-}"
    printf 'BAND=%s\n' "${W_BAND:-}"
    printf 'FREQ=%s\n' "${W_FREQ:-}"
    printf 'TXRATE=%s\n' "${W_TXRATE:-}"
    printf 'RXRATE=%s\n' "${W_RXRATE:-}"
    printf 'Q_STATUS=%s\n' "${Q_STATUS:-unknown}"
    printf 'Q_GW=%s\n' "${Q_GW:-}"
    printf 'Q_LOSS=%s\n' "${Q_LOSS:-}"
    printf 'Q_RTT=%s\n' "${Q_RTT:-}"
    printf 'Q_INET=%s\n' "${Q_INET:-}"
    printf 'Q_LINK_BAD=%s\n' "${Q_LINK_BAD:-0}"
    printf 'WEAK_ELAPSED=%s\n' "${WEAK_ELAPSED:-0}"
    printf 'WEAK_START=%s\n' "${WEAK_START:-0}"
    printf 'COOLDOWN_UNTIL=%s\n' "$COOLDOWN_UNTIL"
    printf 'RESTRICT_ACTIVE=%s\n' "$RESTRICT_ACTIVE"
  } > "$tmp" 2>/dev/null && mv -f "$tmp" "$STATUS_FILE" 2>/dev/null
}

# ---------------- Wi-Fi 信息读取 ----------------
read_wifi() {
  W_CONN=0
  W_SSID=""
  W_BSSID=""
  W_RSSI=""
  W_FREQ=""
  W_BAND=""
  W_TXRATE=""
  W_RXRATE=""
  W_SRC="none"

  # 调试/状态机自测注入(仅当环境变量显式提供时生效)
  if [ -n "$GUARD_SIM_RSSI" ] && is_int "$GUARD_SIM_RSSI"; then
    W_CONN=1
    W_RSSI="$GUARD_SIM_RSSI"
    W_SSID="${GUARD_SIM_SSID:-SIMULATED}"
    W_BSSID="00:00:00:00:00:00"
    W_FREQ="${GUARD_SIM_FREQ:-5805}"
    W_TXRATE="${GUARD_SIM_TXRATE:-300}"
    W_RXRATE="300"
    W_SRC="sim"
    return 0
  fi

  local out iw_state parsed sep
  out=$(iw dev "$WLAN_IF" link 2>/dev/null)
  iw_state="unknown"
  case "$out" in
    *"Connected to"*)
      sep=$(printf '\037')
      parsed=$(printf '%s\n' "$out" | awk '
        /^Connected to / { conn=1; bssid=$3 }
        /^[ \t]*SSID:/ { s=$0; sub(/^[ \t]*SSID:[ \t]*/, "", s); ssid=s }
        /^[ \t]*freq:/ { f=$0; sub(/^[ \t]*freq:[ \t]*/, "", f); sub(/\..*/, "", f); freq=f }
        /^[ \t]*signal:/ { g=$0; sub(/^[ \t]*signal:[ \t]*/, "", g); sub(/[ \t].*/, "", g); rssi=g }
        /^[ \t]*tx bitrate:/ { tb=$0; sub(/^[ \t]*tx bitrate:[ \t]*/, "", tb); sub(/[ \t].*/, "", tb); tx=tb }
        /^[ \t]*rx bitrate:/ { rb=$0; sub(/^[ \t]*rx bitrate:[ \t]*/, "", rb); sub(/[ \t].*/, "", rb); rx=rb }
        END { printf "%d\037%s\037%s\037%s\037%s\037%s\037%s\n", conn+0, ssid, rssi, freq, bssid, tx, rx }
      ')
      IFS=$sep read -r W_CONN W_SSID W_RSSI W_FREQ W_BSSID W_TXRATE W_RXRATE <<EOF
$parsed
EOF
      W_SRC="iw"
      iw_state="connected"
      ;;
    *"Not connected"*)
      iw_state="disconnected"
      ;;
  esac

  # iw 不可用/异常时才回退 cmd wifi status(避免每轮都启动 Java 命令)
  if [ "$iw_state" = "unknown" ]; then
    local st cstate cparsed csep
    st=$(cmd wifi status 2>/dev/null)
    case "$st" in
      *"Wifi is connected to"*)
        csep=$(printf '\037')
        cparsed=$(printf '%s\n' "$st" | awk '
          /WifiInfo:/ {
            if (match($0, /SSID: "[^"]*"/)) { s=substr($0, RSTART+7, RLENGTH-8) }
            if (match($0, /RSSI: -?[0-9]+/)) { r=substr($0, RSTART+6, RLENGTH-6) }
            if (match($0, /Frequency: [0-9]+MHz/)) { f=substr($0, RSTART+11, RLENGTH-14) }
            if (match($0, /Tx Link speed: [0-9]+Mbps/)) { t=substr($0, RSTART+15, RLENGTH-19) }
            if (t=="") { if (match($0, /Link speed: [0-9]+Mbps/)) { t=substr($0, RSTART+12, RLENGTH-16) } }
            if (match($0, /BSSID: [0-9a-fA-F:]+/)) { b=substr($0, RSTART+7, RLENGTH-7) }
            exit
          }
          END { printf "%s\037%s\037%s\037%s\037%s\n", s, r, f, b, t }
        ')
        IFS=$csep read -r W_SSID W_RSSI W_FREQ W_BSSID W_TXRATE <<EOF
$cparsed
EOF
        W_CONN=1
        W_RXRATE=""
        W_SRC="cmd"
        ;;
    esac
  fi

  # 最后回退 dumpsys wifi 的 mWifiInfo 行(仅在以上均无法判断连接状态时)
  if [ "$W_CONN" != "1" ] && [ "$iw_state" = "unknown" ] && [ "$W_SRC" = "none" ]; then
    local info
    info=$(dumpsys wifi 2>/dev/null | grep -m 1 'mWifiInfo')
    if [ -n "$info" ]; then
      W_RSSI=$(printf '%s\n' "$info" | sed -n 's/.*RSSI: \(-\{0,1\}[0-9][0-9]*\).*/\1/p')
      W_SSID=$(printf '%s\n' "$info" | sed -n 's/.*SSID: \(.*\), BSSID:.*/\1/p')
      if [ -n "$W_RSSI" ]; then
        W_CONN=1
        W_SRC="dumpsys"
      fi
    fi
  fi
  return 0
}

set_band() {
  case "$W_FREQ" in
    ''|*[!0-9]*) W_BAND="?" ;;
    *)
      if [ "$W_FREQ" -lt 3000 ]; then W_BAND="2.4GHz"
      elif [ "$W_FREQ" -lt 5925 ]; then W_BAND="5GHz"
      elif [ "$W_FREQ" -le 7125 ]; then W_BAND="6GHz"
      else W_BAND="?"; fi
      ;;
  esac
}

# ---------------- 系统信息采集 ----------------
default_dev() {
  local line dev=""
  line=$(ip route get 223.5.5.5 2>/dev/null | head -n 1)
  dev=$(printf '%s\n' "$line" | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  printf '%s' "$dev"
}

get_gateway() {
  local line gw="" t
  line=$(ip route show table "$WLAN_IF" 2>/dev/null | grep -m 1 '^default ')
  if [ -n "$line" ]; then
    gw=$(printf '%s\n' "$line" | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')
  fi
  if [ -z "$gw" ]; then
    line=$(ip route get 223.5.5.5 2>/dev/null | head -n 1)
    case "$line" in
      *" dev $WLAN_IF"*)
        gw=$(printf '%s\n' "$line" | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')
        ;;
    esac
  fi
  printf '%s' "$gw"
}

link_connected_quick() {
  local out
  out=$(iw dev "$WLAN_IF" link 2>/dev/null)
  case "$out" in *"Connected to"*) return 0 ;; esac
  return 1
}

screen_is_on() {
  local b
  if [ "$SCREEN_SOURCE" != "dumpsys" ] && [ -r "$BRIGHT_FILE" ]; then
    read b < "$BRIGHT_FILE" 2>/dev/null
    case "$b" in
      ''|*[!0-9]*) ;;
      *) [ "$b" -gt 0 ] && return 0 || return 1 ;;
    esac
  fi
  if [ "$SCREEN_SOURCE" != "sysfs" ]; then
    if dumpsys power 2>/dev/null | grep -q 'mWakefulness=Awake'; then
      return 0
    fi
    return 1
  fi
  return 0
}

# 只读检查移动数据是否启用(双卡机型 global mobile_data 可能为 0，需逐卡读取)
mobile_data_enabled() {
  # 调试/自测注入(仅当环境变量显式提供时生效，正常运行时不会设置)
  if [ "$GUARD_SIM_MOBILE_DATA" = "0" ]; then return 1; fi
  if [ "$GUARD_SIM_MOBILE_DATA" = "1" ]; then return 0; fi
  # 只读检查移动数据是否启用(双卡机型 global mobile_data 可能为 0，需逐卡读取)
  if settings list global 2>/dev/null | grep -qE '^mobile_data[1-4]?=1'; then
    return 0
  fi
  # 兜底: telephony 注册表里存在已连接数据(MOBILE)状态
  if dumpsys telephony.registry 2>/dev/null | grep -q 'mDataConnectionState=2'; then
    return 0
  fi
  return 1
}

active_sub_id() {
  local sub=""
  sub=$(dumpsys telephony.registry 2>/dev/null | sed -n 's/.*mActiveDataSubId=\([0-9][0-9]*\).*/\1/p' | head -n 1)
  if [ -z "$sub" ]; then
    sub=$(dumpsys isub 2>/dev/null | sed -n 's/.*activeDataSubId=\([0-9][0-9]*\).*/\1/p' | head -n 1)
  fi
  case "$sub" in ''|*[!0-9]*) sub=1 ;; esac
  printf '%s' "$sub"
}

# ---------------- 质量探测 ----------------
ping_parse() { # stdin: ping output -> "loss<US>avg"
  awk '
    / transmitted/ {
      if (match($0, /[0-9]+% packet loss/)) {
        t=substr($0, RSTART, RLENGTH)
        sub(/% packet loss/, "", t)
        loss=t
      }
    }
    /rtt min\/avg/ || /round-trip min\/avg/ {
      n=split($0, a, "=")
      if (n >= 2) {
        m=split(a[2], b, "/")
        if (m >= 2) { avg=b[2]; gsub(/ /, "", avg) }
      }
    }
    END { printf "%s\037%s\n", (loss=="" ? "100" : loss), avg }
  '
}

probe_quality() {
  Q_TS=$NOW
  Q_GW=""
  Q_LOSS=""
  Q_RTT=""
  Q_INET="unknown"
  Q_LINK_BAD=0
  Q_STATUS="unknown"
  M_PROBES=$((M_PROBES + 1))

  Q_GW=$(get_gateway)
  if [ -z "$Q_GW" ]; then
    Q_STATUS="link_down"
    Q_LINK_BAD=1
    Q_LOSS=100
    return 0
  fi

  local out parsed sep loss avg
  sep=$(printf '\037')
  out=$(ping -I "$WLAN_IF" -c "$PING_COUNT" -W "$PING_TIMEOUT" -i "$PING_INTERVAL" "$Q_GW" 2>/dev/null)
  parsed=$(printf '%s\n' "$out" | ping_parse)
  IFS=$sep read -r loss avg <<EOF
$parsed
EOF
  loss=${loss:-100}
  is_int "$loss" || loss=100
  Q_LOSS="$loss"
  Q_RTT="$avg"

  if [ "$loss" -ge 100 ]; then
    Q_STATUS="link_down"
    Q_LINK_BAD=1
    return 0
  fi
  if [ "$loss" -ge "$GW_LOSS_BAD" ]; then
    Q_LINK_BAD=1
  fi
  if [ -n "$avg" ]; then
    local ai="${avg%%.*}"
    case "$ai" in ''|*[!0-9]*) ai=0 ;; esac
    [ "$ai" -ge "$GW_RTT_BAD" ] && Q_LINK_BAD=1
  fi
  if [ "$LINK_RATE_MIN" -gt 0 ] && [ -n "$W_TXRATE" ]; then
    local ti="${W_TXRATE%%.*}"
    case "$ti" in ''|*[!0-9]*) ;; *) [ "$ti" -lt "$LINK_RATE_MIN" ] && Q_LINK_BAD=1 ;; esac
  fi
  if [ "$Q_LINK_BAD" = "1" ]; then
    Q_STATUS="link_bad"
    return 0
  fi

  if [ "$INTERNET_CHECK" = "1" ]; then
    local t ok=0
    for t in $INET_TARGETS; do
      if ping -I "$WLAN_IF" -c 1 -W "$PING_TIMEOUT" "$t" >/dev/null 2>&1; then
        ok=1
        break
      fi
    done
    if [ "$ok" = "1" ]; then
      Q_INET="ok"
      Q_STATUS="ok"
    else
      Q_INET="unreachable"
      Q_STATUS="internet_unreachable"
    fi
  else
    Q_INET="disabled"
    Q_STATUS="ok"
  fi
  return 0
}

log_quality_if_changed() {
  local sig="$Q_STATUS|$Q_LOSS|$Q_RTT|$Q_INET|$Q_LINK_BAD"
  if [ "$sig" != "$LAST_Q_SIG" ]; then
    LAST_Q_SIG="$sig"
    log "event=QUALITY status=$Q_STATUS link_bad=$Q_LINK_BAD gw=${Q_GW:-none} loss=${Q_LOSS:-NA} rtt=${Q_RTT:-NA} inet=$Q_INET txrate=${W_TXRATE:-NA} rssi=${W_RSSI:-NA} band=${W_BAND:-?}"
  fi
}

# ---------------- Wi-Fi 恢复 ----------------
restore_wifi() { # $1: 1=同时触发一次 scan 帮助重连
  local scan="${1:-0}" r
  if [ "$RESTRICT_ACTIVE" = "1" ]; then
    r=$(cmd wifi stop-restricting-auto-join-to-subscription-id 2>&1)
    RESTRICT_ACTIVE=0
    RESTRICTED_SUB=""
    log "event=RESTORE action=stop-restricting result=${r:-ok}"
    if [ "$scan" = "1" ] && [ "$REJOIN_SCAN" = "1" ]; then
      cmd wifi start-scan >/dev/null 2>&1
      log "event=REJOIN_SCAN action=start-scan"
    fi
  fi
  if [ "$WIFI_DISABLED_BY_US" = "1" ]; then
    r="skipped"
    if [ "$TOGGLE_REENABLE" = "1" ] || [ "$scan" = "0" ]; then
      r=$(cmd wifi set-wifi-enabled enabled 2>&1)
    fi
    WIFI_DISABLED_BY_US=0
    log "event=RESTORE action=enable_wifi result=${r:-ok}"
  fi
  save_state
}

# ---------------- 冷却与断开流程 ----------------
wait_cooldown() {
  local st2
  get_now
  COOLDOWN_UNTIL=$((NOW + COOLDOWN))
  PHASE="COOLDOWN"
  save_state
  log "event=COOLDOWN_START seconds=$COOLDOWN phase=$PHASE"
  write_status "$COOLDOWN"

  local rem st rr
  while true; do
    get_now
    [ "$NOW" -ge "$COOLDOWN_UNTIL" ] && break
    rem=$((COOLDOWN_UNTIL - NOW))
    if [ "$RECONNECT_GUARD" = "1" ] && [ "$RESTRICT_ACTIVE" = "1" ]; then
      st="$RECONNECT_CHECK_INTERVAL"
      [ "$st" -gt "$rem" ] && st="$rem"
      [ "$st" -lt 1 ] && st=1
      sleep "$st"
      get_now
      if [ "$NOW" -lt "$COOLDOWN_UNTIL" ] && link_connected_quick; then
        M_GUARD=$((M_GUARD + 1))
        rr=$(cmd wifi start-restricting-auto-join-to-subscription-id "$RESTRICTED_SUB" 2>&1)
        log "event=RECONNECT_GUARD action=restrict_again sub=$RESTRICTED_SUB output=${rr:-ok}"
        save_metrics
      fi
    else
      # 无防重连检查时也分段 sleep，保证 stop/TERM 能在数秒内触发 trap 恢复
      st2=5
      [ "$rem" -lt "$st2" ] && st2="$rem"
      sleep "$st2"
    fi
  done
  COOLDOWN_UNTIL=0

  # 冷却结束恢复
  if [ "$RESTRICT_ACTIVE" = "1" ]; then
    rr=$(cmd wifi stop-restricting-auto-join-to-subscription-id 2>&1)
    RESTRICT_ACTIVE=0
    RESTRICTED_SUB=""
    log "event=COOLDOWN_END action=stop-restricting result=${rr:-ok}"
    if [ "$REJOIN_SCAN" = "1" ]; then
      cmd wifi start-scan >/dev/null 2>&1
      log "event=REJOIN_SCAN action=start-scan"
    fi
  elif [ "$WIFI_DISABLED_BY_US" = "1" ]; then
    rr="skipped"
    if [ "$TOGGLE_REENABLE" = "1" ]; then
      rr=$(cmd wifi set-wifi-enabled enabled 2>&1)
    fi
    WIFI_DISABLED_BY_US=0
    log "event=COOLDOWN_END action=enable_wifi result=${rr:-ok}"
  else
    log "event=COOLDOWN_END action=none mode=$MODE"
  fi
  save_state
  save_metrics
}

do_action_flow() {
  local reason="$1" md=0 r rc sub rr ws dev2 wlink sw

  if [ "$MODE" = "monitor" ]; then
    M_WOULD=$((M_WOULD + 1))
    if mobile_data_enabled; then md=1; fi
    log "event=WOULD_DISCONNECT reason=$reason mode=monitor ssid=\"$W_SSID\" rssi=$W_RSSI band=$W_BAND txrate=${W_TXRATE:-NA} gw=${Q_GW:-NA} loss=${Q_LOSS:-NA} rtt=${Q_RTT:-NA} inet=${Q_INET:-NA} q_status=$Q_STATUS mobile_data=$md weak_elapsed=${WEAK_ELAPSED}s"
    save_metrics
    wait_cooldown
    PHASE="OK"
    WEAK_START=0
    WEAK_ELAPSED=0
    LAST_Q_PROBE=0
    if screen_is_on; then write_status "$INTERVAL_SCREEN_ON"; else write_status "$INTERVAL_SCREEN_OFF"; fi
    return 0
  fi

  if [ "$MODE" = "disabled" ]; then
    return 0
  fi

  # 断开前检查移动数据(只读，不修改任何设置)
  if mobile_data_enabled; then md=1; fi
  if [ "$REQUIRE_MOBILE_DATA" = "1" ] && [ "$md" = "0" ]; then
    M_SKIPPED=$((M_SKIPPED + 1))
    log "event=DISCONNECT_SKIPPED reason=mobile_data_disabled ssid=\"$W_SSID\" rssi=$W_RSSI band=$W_BAND weak_elapsed=${WEAK_ELAPSED}s"
    save_metrics
    WEAK_START=$NOW
    WEAK_ELAPSED=0
    return 0
  fi

  M_DISCONNECTS=$((M_DISCONNECTS + 1))
  if [ "$reason" = "fast_rssi_link_bad" ]; then M_FAST=$((M_FAST + 1)); else M_WEAK=$((M_WEAK + 1)); fi
  log "event=DISCONNECT reason=$reason method=$DISCONNECT_METHOD ssid=\"$W_SSID\" bssid=$W_BSSID rssi=$W_RSSI band=$W_BAND freq=${W_FREQ:-NA} txrate=${W_TXRATE:-NA} gw=${Q_GW:-NA} loss=${Q_LOSS:-NA} rtt=${Q_RTT:-NA} inet=${Q_INET:-NA} q_status=$Q_STATUS mobile_data=$md screen=${SCR:-?}"

  case "$DISCONNECT_METHOD" in
    toggle)
      r=$(cmd wifi set-wifi-enabled disabled 2>&1)
      rc=$?
      WIFI_DISABLED_BY_US=1
      log "event=DISCONNECT_RESULT method=toggle cmd=set-wifi-enabled-disabled rc=$rc output=${r:-ok}"
      ;;
    *)
      sub="$RESTRICT_SUB_ID"
      if [ "$sub" = "auto" ]; then sub=$(active_sub_id); fi
      r=$(cmd wifi start-restricting-auto-join-to-subscription-id "$sub" 2>&1)
      rc=$?
      if [ "$rc" = "0" ] && ! printf '%s' "$r" | grep -qiE 'error|invalid|unknown|exception'; then
        RESTRICT_ACTIVE=1
        RESTRICTED_SUB="$sub"
        log "event=DISCONNECT_RESULT method=restrict sub=$sub cmd=start-restricting-auto-join rc=$rc output=${r:-ok}"
      else
        log "event=DISCONNECT_FALLBACK method=restrict sub=$sub rc=$rc output=${r:-fail} -> toggle"
        r=$(cmd wifi set-wifi-enabled disabled 2>&1)
        rc=$?
        WIFI_DISABLED_BY_US=1
        log "event=DISCONNECT_RESULT method=toggle reason=restrict_failed rc=$rc output=${r:-ok}"
      fi
      ;;
  esac
  save_state

  # 校验默认网络是否切换(只读)
  sleep "$SWITCH_VERIFY_WAIT"
  get_now
  dev2=$(default_dev)
  if link_connected_quick; then wlink=connected; else wlink=disconnected; fi
  if [ -n "$dev2" ] && [ "$dev2" != "$WLAN_IF" ]; then
    M_SWITCH_OK=$((M_SWITCH_OK + 1))
    sw=ok
  else
    M_SWITCH_FAIL=$((M_SWITCH_FAIL + 1))
    sw=fail
  fi
  ws=$(cmd wifi status 2>/dev/null | head -n 1 | tr -d '\r')
  log "event=POST_DISCONNECT reason=$reason default_dev=${dev2:-none} switch_result=$sw wifi_link=$wlink wifi_status=\"${ws:-unknown}\" mobile_data=$md"
  save_metrics

  wait_cooldown
  PHASE="OK"
  WEAK_START=0
  WEAK_ELAPSED=0
  LAST_Q_PROBE=0
  LAST_W_CONN=-1
  save_state
  if screen_is_on; then write_status "$INTERVAL_SCREEN_ON"; else write_status "$INTERVAL_SCREEN_OFF"; fi
  return 0
}

# ---------------- 调试/自测入口 ----------------
probe_once() {
  load_config
  get_now
  read_wifi
  set_band
  local scr="off" dev mob=0
  screen_is_on && scr="on"
  dev=$(default_dev)
  mobile_data_enabled && mob=1
  printf 'connected=%s ssid="%s" bssid=%s rssi=%s band=%s freq=%s txrate=%s rxrate=%s default_dev=%s screen=%s mobile_data=%s src=%s\n' \
    "$W_CONN" "$W_SSID" "${W_BSSID:-NA}" "${W_RSSI:-NA}" "${W_BAND:-?}" "${W_FREQ:-NA}" "${W_TXRATE:-NA}" "${W_RXRATE:-NA}" "${dev:-none}" "$scr" "$mob" "$W_SRC"
  exit 0
}

quality_once() {
  load_config
  get_now
  read_wifi
  set_band
  if [ "$W_CONN" != "1" ]; then
    printf 'connected=0 quality=unknown\n'
    exit 0
  fi
  probe_quality
  printf 'connected=1 rssi=%s band=%s txrate=%s gw=%s loss=%s rtt=%s link_bad=%s status=%s inet=%s\n' \
    "$W_RSSI" "$W_BAND" "${W_TXRATE:-NA}" "${Q_GW:-NA}" "${Q_LOSS:-NA}" "${Q_RTT:-NA}" "$Q_LINK_BAD" "$Q_STATUS" "$Q_INET"
  exit 0
}

# ---------------- 主循环 ----------------
cleanup() {
  # 被 kill/停止时恢复 Wi-Fi 状态，避免遗留受限制/关闭
  if [ "$RESTRICT_ACTIVE" = "1" ] || [ "$WIFI_DISABLED_BY_US" = "1" ]; then
    restore_wifi 0
  fi
  save_metrics
  rm -f "$PIDFILE" 2>/dev/null
  log "event=DAEMON_STOP pid=$$ phase=$PHASE"
  exit 0
}

escape_cgroup() {
  [ -w /sys/fs/cgroup/cgroup.procs ] && echo $$ > /sys/fs/cgroup/cgroup.procs 2>/dev/null
  for f in /dev/freezer/*/tasks; do
    [ -w "$f" ] && echo $$ > "$f" 2>/dev/null
  done
  [ -w /dev/cpuctl/top-app/tasks ] && echo $$ > /dev/cpuctl/top-app/tasks 2>/dev/null
  return 0
}

main() {
  load_config
  load_metrics
  mkdir -p "$RUN_DIR"
  escape_cgroup

  # 单实例保护：已有存活守护进程时退出，避免重复进程
  if [ -f "$PIDFILE" ]; then
    local old
    old=$(cat "$PIDFILE" 2>/dev/null)
    if [ -n "$old" ] && [ "$old" != "$$" ] && kill -0 "$old" 2>/dev/null; then
      if grep -q wifi_guardd "/proc/$old/cmdline" 2>/dev/null; then
        log "event=DAEMON_DUPLICATE pid=$$ old_pid=$old action=exit"
        exit 1
      fi
    fi
  fi
  echo $$ > "$PIDFILE"

  load_state
  PHASE="OK"
  WEAK_START=0
  WEAK_ELAPSED=0
  LAST_Q_PROBE=0
  LAST_W_CONN="-1"
  LAST_Q_SIG=""
  LAST_HB=0

  get_now
  LAST_HB=$NOW
  M_RESTARTS=$((M_RESTARTS + 1))
  save_metrics
  save_state

  log "event=DAEMON_START pid=$$ ver=2.0.2 mode=$MODE cfg[observe=$RSSI_OBSERVE fast=$RSSI_FAST recover=$RSSI_RECOVER weak_duration=$WEAK_DURATION cooldown=$COOLDOWN method=$DISCONNECT_METHOD fast_quality=$FAST_QUALITY gw_loss_bad=$GW_LOSS_BAD gw_rtt_bad=$GW_RTT_BAD rate_min=$LINK_RATE_MIN inet_check=$INTERNET_CHECK intervals=${INTERVAL_SCREEN_ON}/${INTERVAL_SCREEN_OFF}/${INTERVAL_WEAK} quality_stable=${QUALITY_STABLE_INTERVAL} quality_weak=${QUALITY_WEAK_INTERVAL}]"

  # 致命命令缺失检查(只记录，不退出)
  command -v iw >/dev/null 2>&1 || log "event=WARN cmd=iw missing fallback=cmd_wifi_status"

  if [ "$MODE" = "disabled" ]; then
    log "event=DAEMON_EXIT mode=disabled"
    rm -f "$PIDFILE" 2>/dev/null
    exit 0
  fi

  trap 'cleanup' TERM INT HUP

  local interval rssi fast qbad
  SCR="?"

  while true; do
    get_now
    M_CYCLES=$((M_CYCLES + 1))

    read_wifi
    set_band

    if screen_is_on; then SCR="on"; else SCR="off"; fi

    if [ "$PHASE" = "OBSERVE" ]; then
      interval="$INTERVAL_WEAK"
    elif [ "$SCR" = "on" ]; then
      interval="$INTERVAL_SCREEN_ON"
    else
      interval="$INTERVAL_SCREEN_OFF"
    fi

    # ---------- 未连接 Wi-Fi ----------
    if [ "$W_CONN" != "1" ] || [ -z "$W_RSSI" ]; then
      if [ "$LAST_W_CONN" != "0" ]; then
        log "event=WIFI_DISCONNECTED phase=$PHASE last_rssi=${W_RSSI:-NA} default_dev=$(default_dev)"
        LAST_W_CONN=0
      fi
      if [ "$PHASE" = "OBSERVE" ]; then
        log "event=STATE_CHANGE from=OBSERVE to=OK reason=wifi_lost elapsed=$((NOW - WEAK_START))s"
        PHASE="OK"
        WEAK_START=0
        WEAK_ELAPSED=0
      fi
      write_status "$interval"
      if [ "$HEARTBEAT_SECONDS" -gt 0 ] && [ $((NOW - LAST_HB)) -ge "$HEARTBEAT_SECONDS" ]; then
        log "event=HEARTBEAT state=DISCONNECTED default_dev=$(default_dev) screen=$SCR cycles=$M_CYCLES probes=$M_PROBES disconnects=$M_DISCONNECTS"
        LAST_HB=$NOW
      fi
      save_metrics_maybe
      sleep "$interval"
      continue
    fi

    if [ "$LAST_W_CONN" != "1" ]; then
      log "event=WIFI_CONNECTED ssid=\"$W_SSID\" bssid=${W_BSSID:-NA} rssi=$W_RSSI band=$W_BAND freq=${W_FREQ:-NA} txrate=${W_TXRATE:-NA} rxrate=${W_RXRATE:-NA} src=$W_SRC"
      LAST_W_CONN=1
    fi

    rssi="$W_RSSI"
    is_int "$rssi" || rssi=0

    # 稳定态低频质量抽样(仅亮屏，避免息屏额外唤醒)
    if [ "$PHASE" = "OK" ] && [ "$QUALITY_STABLE_INTERVAL" -gt 0 ] && [ "$SCR" = "on" ] && [ $((NOW - LAST_Q_PROBE)) -ge "$QUALITY_STABLE_INTERVAL" ]; then
      probe_quality
      LAST_Q_PROBE=$NOW
      log_quality_if_changed
    fi

    # OK -> OBSERVE
    if [ "$PHASE" = "OK" ] && [ "$rssi" -le "$RSSI_OBSERVE" ]; then
      PHASE="OBSERVE"
      WEAK_START=$NOW
      WEAK_ELAPSED=0
      LAST_Q_PROBE=0
      log "event=STATE_CHANGE from=OK to=OBSERVE ssid=\"$W_SSID\" rssi=$rssi band=$W_BAND txrate=${W_TXRATE:-NA} observe=$RSSI_OBSERVE screen=$SCR"
    fi

    if [ "$PHASE" = "OBSERVE" ]; then
      if [ "$rssi" -ge "$RSSI_RECOVER" ]; then
        log "event=STATE_CHANGE from=OBSERVE to=OK reason=recovered rssi=$rssi recover=$RSSI_RECOVER elapsed=$((NOW - WEAK_START))s"
        PHASE="OK"
        WEAK_START=0
        WEAK_ELAPSED=0
      else
        # 弱信号下按 QUALITY_WEAK_INTERVAL 做低频质量探测；刚进入观察时立即探测一次
        if [ "$LAST_Q_PROBE" -eq 0 ] || [ $((NOW - LAST_Q_PROBE)) -ge "$QUALITY_WEAK_INTERVAL" ]; then
          probe_quality
          LAST_Q_PROBE=$NOW
          log_quality_if_changed
        fi
        WEAK_ELAPSED=$((NOW - WEAK_START))

        fast=0
        qbad=0
        if [ "$Q_LINK_BAD" = "1" ] || [ "$Q_STATUS" = "link_down" ] || [ "$Q_STATUS" = "link_bad" ]; then qbad=1; fi
        if [ "$INTERNET_DOWN_DISCONNECT" = "1" ] && [ "$Q_INET" = "unreachable" ]; then qbad=1; fi
        if [ "$rssi" -lt "$RSSI_FAST" ]; then
          if [ "$FAST_QUALITY" = "0" ] || [ "$qbad" = "1" ]; then fast=1; fi
        fi

        if [ "$fast" = "1" ]; then
          log "event=FAST_TRIGGER ssid=\"$W_SSID\" rssi=$rssi fast=$RSSI_FAST qbad=$qbad q_status=$Q_STATUS gw=${Q_GW:-NA} loss=${Q_LOSS:-NA} rtt=${Q_RTT:-NA} rate=${W_TXRATE:-NA} band=$W_BAND elapsed=${WEAK_ELAPSED}s"
          do_action_flow "fast_rssi_link_bad"
          continue
        fi
        if [ "$WEAK_ELAPSED" -ge "$WEAK_DURATION" ]; then
          log "event=WEAK_CONFIRMED ssid=\"$W_SSID\" rssi=$rssi threshold=$RSSI_OBSERVE elapsed=${WEAK_ELAPSED}s delay=$WEAK_DURATION q_status=$Q_STATUS gw=${Q_GW:-NA} loss=${Q_LOSS:-NA} rtt=${Q_RTT:-NA} inet=${Q_INET:-NA} band=$W_BAND txrate=${W_TXRATE:-NA}"
          do_action_flow "weak_sustained"
          continue
        fi
      fi
    fi

    # 计算下一轮间隔
    if [ "$PHASE" = "OBSERVE" ]; then
      interval="$INTERVAL_WEAK"
    elif [ "$SCR" = "on" ]; then
      interval="$INTERVAL_SCREEN_ON"
    else
      interval="$INTERVAL_SCREEN_OFF"
    fi
    write_status "$interval"

    # 低频心跳(避免每轮写日志)
    if [ "$HEARTBEAT_SECONDS" -gt 0 ] && [ $((NOW - LAST_HB)) -ge "$HEARTBEAT_SECONDS" ]; then
      log "event=HEARTBEAT state=$PHASE ssid=\"$W_SSID\" rssi=$rssi band=$W_BAND txrate=${W_TXRATE:-NA} q=$Q_STATUS gw=${Q_GW:-NA} loss=${Q_LOSS:-NA} rtt=${Q_RTT:-NA} inet=${Q_INET:-NA} default_dev=$(default_dev) screen=$SCR cycles=$M_CYCLES probes=$M_PROBES disconnects=$M_DISCONNECTS"
      LAST_HB=$NOW
    fi
    save_metrics_maybe

    sleep "$interval"
  done
}

case "$1" in
  --probe) probe_once ;;
  --quality) quality_once ;;
  *) main ;;
esac