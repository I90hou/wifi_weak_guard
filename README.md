# WiFi 弱信号守护 v2（KernelSU Shell 模块）

纯 KernelSU Shell 模块：解决手机处于弱 Wi-Fi 环境时，Android 仍坚持连接 Wi-Fi、不及时切换移动数据的问题。

> **免责声明与许可证（请务必阅读）**
> - **本项目按 GNU General Public License v3.0（GPL-3.0）发布**（完整许可证见 `LICENSE`）。GPL-3.0 允许包括商业用途在内的使用、修改与再分发，但分发本项目或其衍生作品时须遵守 GPL-3.0 的义务（提供对应源代码、保留版权与许可声明、附上许可证文本等）。
> - 本项目按“现状”提供，**不保证可用**，不保证兼容任何设备、Android 版本、ROM 或 KernelSU 版本，也不提供任何明示或暗示的稳定性、安全性或适用性保证。模块会改变 Wi-Fi 连接行为并调用系统 `cmd wifi` 命令，可能造成 Wi-Fi 断开、无法重连、移动数据切换异常或额外耗电等网络相关问题。使用风险自负；作者与贡献者不对任何直接或间接损失、设备故障、数据丢失、网络/账号问题或法律责任负责（以 GPL-3.0 及适用法律为准）。请自行确认当地法律法规与运营商条款。上述说明不构成对 GPL-3.0 许可范围的额外限制。

- v2.0.2 在 v2.0.0 基础上修复/增强 WebUI 配置页面加载稳定性，保持原有状态机、断开策略、移动网络保护、日志与指标能力。
- 只读采集系统信息；只操作 Wi-Fi（优先断开当前关联而**不关射频**）；不修改系统分区、Framework、内核、SIM/移动数据设置、APN、路由表、rmnet 接口、Clash/TPROXY 规则。
- 所有阈值、检测间隔与行为均可在配置文件中调整。

---

## 1. 文件结构

| 文件 | 说明 |
|---|---|
| `module.prop` | 模块信息（id=wifi_weak_guard，v2.0.2 / versionCode 201） |
| `config.conf` | 默认配置模板（首次安装复制到 `/data/adb/wifi_weak_guard/config.conf`） |
| `service.sh` | 开机 late_start 服务：等 `sys.boot_completed` 后调用 `wifi_guard.sh start` |
| `action.sh` | KernelSU 模块卡片“执行”按钮：显示状态与最近日志 |
| `uninstall.sh` | 卸载前停止守护进程、恢复 Wi-Fi 状态、清理持久数据 |
| `bin/wifi_guardd.sh` | 单实例守护进程（状态机、探测、断开、冷却、日志、指标） |
| `bin/wifi_guard.sh` | 控制脚本 / WebUI 后端（start/stop/status/set-config/metrics…） |
| `webroot/index.html` | KernelSU WebUI 页面（状态、配置、日志、指标） |
| `build.sh` | 宿主机打包脚本：`./build.sh` 生成 `dist/wifi_weak_guard-v2.0.2.zip`；可选 `ADB_DEVICE=<序列号> ./build.sh install` |
| `LICENSE` | GNU GPL-3.0 许可证全文 |

运行时数据目录 `/data/adb/wifi_weak_guard/`：`config.conf`、`wifi_guard.log`(.1/.2)、`status`、`state`、`metrics`、`run/guard.pid`、`disabled`、`config.conf.v1.bak`（升级备份）。

---

## 2. 兼容性与系统命令说明

模块依赖以下系统能力；**不同 Android/ROM 版本的命令支持与输出格式可能不同，不要假设全部通用**。首次使用请先执行 `sh wifi_guard.sh test` 核对当前设备结果：

| 命令 / 接口 | 用途 | 兼容策略 |
|---|---|---|
| `iw dev wlan0 link` | 读取连接状态、SSID、RSSI、频段、频率、TX/RX 速率 | 主路径；`iw` 缺失或异常时回退 `cmd wifi status`，再回退 `dumpsys wifi` |
| `cmd wifi status` | 回退读取连接/RSSI/频率/速率；断开后校验射频是否仍开启 | 仅主路径失败时调用，避免每轮启动 Java 命令 |
| `ip route show table wlan0` / `ip route get <IP>` | 取网关；判断默认网络是否切到移动数据 | 只读 |
| `ping -I wlan0 -c N -W s -i i` | 弱信号/低频抽样时检测网关丢包、RTT 及国内目标可达性 | 绑定 `wlan0`，不探测境外站点，不持续 ping |
| sysfs 亮度 `/sys/class/backlight/*/brightness` | 判断亮屏/息屏（0 fork） | 失败回退 `dumpsys power` |
| `settings list global` / `dumpsys telephony.registry` | 只读检查移动数据是否启用（兼容双卡 `mobile_data1..4`） | 不修改任何 SIM/APN/数据设置 |
| `cmd wifi start-restricting-auto-join-to-subscription-id <subId>` | `restrict` 方式断开当前关联、不关射频 | 需系统支持；失败时按配置回退 `toggle` 并记录 `DISCONNECT_FALLBACK` |
| `cmd wifi stop-restricting-auto-join-to-subscription-id` + `cmd wifi start-scan` | 冷却结束解除限制并触发一次重连扫描 | 仅冷却结束时调用 |
| `cmd wifi set-wifi-enabled disabled/enabled` | `toggle` 兼容方式 | 非默认；会关闭整个 Wi-Fi |
| `iw dev wlan0 disconnect` / `wpa_cli` | — | 在部分系统上被 SELinux 拒绝或不可用，不采用 |

> `restrict` 子命令并非所有 Android 版本都提供。若 `wifi_guard.sh test` 显示不可用，可将 `DISCONNECT_METHOD` 改为 `toggle`（兼容旧方式，但会关射频），或使用 `MODE=monitor` 仅观察。

---

## 3. 状态机与判断逻辑

```
                RSSI <= OBSERVE(-78) 进入观察(每 5s 采样 + 每 10s 按需质量探测)
        ┌────────────────────────────────────────────────────────────┐
        │                                                            ▼
      [ OK ] ──(RSSI >= RECOVER(-72))──┐                       [ OBSERVE ]
        ▲                              │                        │   │
        │                              └────────────────────────┘   │ RSSI < FAST(-83) 且 链路质量差
        │                                                           │   → 立即断开（快速）
        │                                                           │ 或 弱信号持续 >= WEAK_DURATION(20s)
        │                                                           ▼
        │                                                      DISCONNECT
        │                                                   (restrict 优先 / toggle)
        │                                                           │ 等待 SWITCH_VERIFY_WAIT(4s) 校验默认网络
        │                                                           ▼
        └──────────────── 冷却结束(COOLDOWN=90s) 解除限制 + 扫描重连 ── [ COOLDOWN ]
```

- **链路质量差**（`Q_LINK_BAD=1`）：无法取得网关或网关 ping 100% 丢包（`link_down`）；网关丢包 ≥ `GW_LOSS_BAD`；平均 RTT ≥ `GW_RTT_BAD`；当前 TX 链路速率 < `LINK_RATE_MIN`（0=忽略）。
- **互联网不可达**：网关正常但 `INET_TARGETS`（默认阿里/腾讯 DNS，均国内可直连）全部不可达。探测绑定 `-I wlan0`，不会绕到移动数据或代理；不探测境外站点，避免把内地无法直连的站点误判为 Wi-Fi 故障。默认仅记录 `inet=unreachable`，不单独触发断开；`INTERNET_DOWN_DISCONNECT=1` 时才计入快速断开的“链路质量差”。
- **滞回与防抖**：进入 OBSERVE 后只有 RSSI ≥ `RSSI_RECOVER`(-72) 才清零计时；-78 ~ -72 之间保持观察不重置计时。断开后进入冷却，冷却期间不重复断开，并通过 `RECONNECT_GUARD` 防止系统在冷却内自动连回。
- **断线检测**：未连接 Wi-Fi 时进入低速轮询（亮屏 20s / 息屏 90s），不 ping、不扫描。
- **震动/状态无耦合**：本模块不涉及录音或按键逻辑。

---

## 4. 配置项（`/data/adb/wifi_weak_guard/config.conf`）

所有阈值/节奏均在配置文件中，WebUI 与 `set-config` 使用同一份校验规则；改完无需手动重启守护进程（`set-config` 自动重启）。

| 键 | 默认 | 说明 |
|---|---|---|
| `MODE` | enabled | enabled 启用 / monitor 仅监控（只记 `WOULD_DISCONNECT`，不断开）/ disabled 禁用（不启动） |
| `RSSI_OBSERVE` | -78 | ≤ 此值进入观察 |
| `RSSI_FAST` | -83 | < 此值且链路质量差 → 立即断开（必须 < OBSERVE） |
| `RSSI_RECOVER` | -72 | ≥ 此值清除弱信号计时（必须 > OBSERVE） |
| `WEAK_DURATION` | 20 | 一般弱信号持续多少秒后断开 |
| `COOLDOWN` | 90 | 断开后冷却秒数 |
| `FAST_QUALITY` | 1 | 1=快速断开必须同时链路差；0=仅 RSSI<FAST |
| `GW_LOSS_BAD` | 50 | 网关丢包 ≥ % 判链路差 |
| `GW_RTT_BAD` | 200 | 网关平均 RTT ≥ ms 判链路差 |
| `LINK_RATE_MIN` | 6 | TX 速率 < Mbps 判链路差；0=忽略 |
| `PING_COUNT` / `PING_TIMEOUT` / `PING_INTERVAL` | 3 / 1 / 0.3 | 每次质量探测的 ping 包数/超时/间隔（仅探测期间） |
| `QUALITY_STABLE_INTERVAL` | 120 | 稳定态低频质量抽样间隔，仅亮屏执行；0=关闭 |
| `QUALITY_WEAK_INTERVAL` | 10 | 弱信号观察态质量探测最小间隔 |
| `INTERNET_CHECK` | 1 | 是否检测国内目标（区分链路故障/互联网不可达） |
| `INET_TARGETS` | `223.5.5.5 119.29.29.29` | 国内目标，空格分隔，仅 IP/域名 |
| `INTERNET_DOWN_DISCONNECT` | 0 | 1=互联网不可达也计入快速断开的链路差 |
| `INTERVAL_SCREEN_ON` | 20 | 亮屏·稳定检测间隔 |
| `INTERVAL_SCREEN_OFF` | 90 | 息屏·稳定检测间隔 |
| `INTERVAL_WEAK` | 5 | 弱信号观察检测间隔 |
| `INTERVAL_TRANSITION` | 2 | 预留（切换验证/恢复期临时间隔） |
| `HEARTBEAT_SECONDS` | 600 | 稳定态心跳日志间隔（0=关），避免每轮写日志/写 flash |
| `DISCONNECT_METHOD` | restrict | restrict=断当前关联不关射频；toggle=关闭整个 Wi-Fi（旧行为，兼容 v1 `iw` 键自动映射为 restrict） |
| `RESTRICT_SUB_ID` | auto | restrict 使用的数据卡 subId；auto=读取 `mActiveDataSubId` |
| `REJOIN_SCAN` | 1 | 冷却结束 stop-restricting 后执行一次 `start-scan` 触发重连 |
| `TOGGLE_REENABLE` | 1 | toggle 方式冷却结束后重新开 Wi-Fi |
| `RECONNECT_GUARD` | 1 | 冷却期间若被系统自动重连，再次执行 restrict |
| `RECONNECT_CHECK_INTERVAL` | 10 | 防重连检查间隔 |
| `REQUIRE_MOBILE_DATA` | 1 | 断开前要求移动数据已启用，否则跳过并记 `DISCONNECT_SKIPPED` |
| `SWITCH_VERIFY_WAIT` | 4 | 断开后等待多久校验默认网络（只读） |
| `SCREEN_SOURCE` | auto | auto=先读 sysfs 亮度，失败回退 dumpsys power；可强制 sysfs/dumpsys |
| `MAX_LOG_KB` / `LOG_BACKUPS` | 256 / 2 | 单日志上限与轮转备份份数（`.1/.2`） |

兼容旧键：`RSSI_DISCONNECT`→`RSSI_OBSERVE`、`CHECK_INTERVAL`→`INTERVAL_SCREEN_ON`、`DISCONNECT_DELAY`→`WEAK_DURATION`、`DISCONNECT_METHOD=iw`→`restrict`。

---

## 5. 移动网络保护与安全边界

- 断开前只读检查移动数据：读 `settings list global`，匹配 `mobile_data[1-4]=1`（双卡机型 `mobile_data` 可能为 0，需要识别 `mobile_data1..4`），否则兜底看 `dumpsys telephony.registry` 的 `mDataConnectionState=2`。**不修改任何 SIM/数据开关/APN**。
- 断开后等待 `SWITCH_VERIFY_WAIT` 秒，读 `ip route get <检测目标>` 的 `dev` 判断默认网络是否切到非 `wlan0`，记录 `switch_result=ok/fail` 与 `cmd wifi status` 首行（如 `Wifi is enabled`）。**不修改路由表/rmnet**。
- 不触碰 Clash/TPROXY：所有探测绑定 `-I wlan0`，不做任何 iptables/路由调整。
- restrict 方式只限制自动回连到当前数据卡订阅，Wi-Fi 射频与扫描保持可用；`toggle` 仅在启动 restrict 失败或用户显式配置时作为兜底。

---

## 6. 低功耗设计

- **单一长期守护进程**：`guard.pid` + 启动时单实例检查；无额外 App、无 cron/循环外后台任务。
- **无高频轮询**：单循环 `sleep`，时钟用 `/proc/uptime`（无 fork）；屏幕状态读 sysfs 亮度（无 fork）。
- **稳定态不 ping、不扫描**：每轮仅 1 次 `iw link` + 1 次 `awk` + 1 次状态文件原子写；`QUALITY_STABLE_INTERVAL` 默认仅亮屏每 120s 做一次 3 包网关 ping + 国内目标探测；息屏不做周期质量探测。
- **只在弱信号观察时提速**：`INTERVAL_WEAK=5`，质量探测至少间隔 `QUALITY_WEAK_INTERVAL=10`；持续弱信号 20s 即断开，不会长时间高速探测。
- **事件驱动日志 + 心跳**：只在事件/状态切换/质量变化时写日志（+ 600s 心跳），带大小轮转，避免稳定态频繁写 flash。
- 不使用 WakeLock、不常驻 ping、不触发 `start-scan` 除非冷却结束重连（每次断开最多 1 次）。

建议监控频率（初始设计参数，可配置）：

| 状态 | 检测间隔 |
|---|---|
| 屏幕亮起、网络稳定 | 20s（建议范围 15–30s） |
| 屏幕关闭、网络稳定 | 90s（建议范围 60–120s） |
| 弱信号观察 | 5s |
| 断开校验/冷却期间 | `RECONNECT_CHECK_INTERVAL=10s` 轻量 `iw link` 检查（不 ping） |
| 恢复稳定 | 回到 20/90s |

---

## 7. 安装、升级、卸载

### 安装 / 升级（KernelSU 管理器刷入 ZIP，或手动）
1. 下载 Release 中的 `wifi_weak_guard-v2.0.2.zip`。
2. 在 KernelSU 管理器中安装该 ZIP 并重启；或解压后手动复制到 `/data/adb/modules/wifi_weak_guard/`（保持 `service.sh`、`action.sh`、`uninstall.sh`、`bin/*.sh` 可执行，`webroot/index.html` 可读）。
3. 首次安装写入默认配置到 `/data/adb/wifi_weak_guard/config.conf`；从 v2 升级会保留已有 v2 配置；若检测到无 `MODE=` 的 v1 配置，会备份为 `config.conf.v1.bak` 后写入 v2 默认配置。

### 打包（可选）
```sh
./build.sh                              # 生成 dist/wifi_weak_guard-v2.0.2.zip
ADB_DEVICE=<设备序列号> ./build.sh install  # 通过 adb 安装并重启守护进程（需 root）
```
> 所有操作均需自行确认环境与风险；`ADB_DEVICE` 为运行命令时传入，脚本不内置任何设备信息。

### 卸载
- KernelSU 管理器移除模块（自动执行 `uninstall.sh`：停止守护进程 → 解除 restrict / 恢复 Wi-Fi 开关 → 触发一次 scan → 删除 `/data/adb/wifi_weak_guard`）。
- 或命令行：`sh /data/adb/modules/wifi_weak_guard/bin/wifi_guard.sh uninstall`，然后删除模块目录并重启。

---

## 8. 使用命令

```sh
G=/data/adb/modules/wifi_weak_guard/bin/wifi_guard.sh
sh $G start | stop | restart
sh $G enable | disable                # disable 写入 disabled 标记，开机不再自启，并停止/恢复 Wi-Fi
sh $G mode enabled|monitor|disabled   # 切换运行模式
sh $G status                          # 状态摘要 + 实时探测 + 最近日志
sh $G status-json                     # WebUI/脚本用 JSON
sh $G test                            # 探测 + 质量测试 + 命令可用性检查
sh $G metrics                         # 模块内部指标 + 系统侧功耗对比指标
sh $G log [行数]
sh $G get-config
sh $G set-config RSSI_OBSERVE=-80 WEAK_DURATION=15 ...   # 校验并保存，自动重启
sh $G uninstall
```
示例：只看不断开 → `sh $G set-config MODE=monitor`；调回启用 → `sh $G set-config MODE=enabled`。

日志事件一览：`DAEMON_START/STOP`、`WIFI_CONNECTED/DISCONNECTED`、`STATE_CHANGE`、`QUALITY`、`FAST_TRIGGER`、`WEAK_CONFIRMED`、`WOULD_DISCONNECT`、`DISCONNECT_SKIPPED`、`DISCONNECT`、`DISCONNECT_RESULT`、`DISCONNECT_FALLBACK`、`POST_DISCONNECT`、`COOLDOWN_START/END`、`RECONNECT_GUARD`、`REJOIN_SCAN`、`RESTORE`、`RECOVER_ON_START`、`HEARTBEAT`。每次断开记录：原因、SSID/BSSID、RSSI、频段/频率、链路速率、网关/丢包/RTT、互联网状态、移动数据状态、屏幕状态、校验结果。

指标文件 `/data/adb/wifi_weak_guard/metrics`：`CYCLES / QUALITY_PROBES / DISCONNECTS / WOULD_DISCONNECTS / DISCONNECT_SKIPPED / SWITCH_OK / SWITCH_FAIL / RECONNECT_GUARDS / FAST_DISCONNECTS / WEAK_DISCONNECTS / DAEMON_RESTARTS`。

---

## 9. 功耗指标采集

`sh wifi_guard.sh metrics` 会输出：
- 模块内部指标（上面的 counters）；
- 系统侧：`dumpsys battery` 电量/状态/温度、`dumpsys wifi` 的 `mWifiLogProto.numScans`、`dumpsys batterystats` 的 `UID 0:` CPU 时间、`dumpsys power` 的 `mWakefulness`、`/proc/stat` 首行；
- 守护进程：`/proc/<pid>/stat` 的 utime/stime/starttime/minflt、`voluntary_ctxt_switches`、`/proc/<pid>/wchan`。

对比测试建议（A/B/C/D/E 五场景：模块关闭、模块开启正常 Wi-Fi、模块开启弱信号未断开、模块开启已断开用移动数据、模块开启息屏长期待机）：在相同屏幕/网络/亮度/时长下前后各执行一次 `metrics`，重点比较模块进程 CPU ticks 差值、上下文切换/唤醒次数差值、系统 `numScans` 差值；电池百分比仅作参考，不单独作为结论。短时采样不能替代 1–2 小时（待机 6–8 小时）长时功耗验收。

---

## 10. WebUI 说明与故障排查

- 从 KernelSU 管理器 → 模块 → “WiFi 弱信号守护 v2” → WebUI 打开；页面支持状态查看、阈值/模式配置、重启、日志与指标查看。
- v2.0.2 修复/增强：
  - 增加 `Cache-Control: no-store` 与内联 favicon，避免 WebView 缓存旧页面或 favicon 请求失败；
  - `status-json` 改为单次 awk 生成（显著减少子进程 fork），并将 WebUI 轮询改为 10s/30s、防重叠、页面不可见时暂停；
  - 命令执行增加 12s 超时保护与页面错误提示条，初始化失败/读取失败会明确显示原因而不是一直“读取中”。
- 如果仍出现空白页：先完全关闭 KernelSU 管理器（或强行停止）再重新打开该模块 WebUI；这通常是管理器 WebView 复用了旧的 WebUI 任务/缓存。也可先通过命令行 `sh $G status` 确认模块本身正常。

---

## 11. 测试说明与已知限制

- 已在具备 KernelSU root 的测试设备上验证：模拟弱信号观察→持续断开、`MODE=monitor` 仅记录、`GUARD_SIM_MOBILE_DATA=0` 跳过断开、`MODE=disabled` 不驻留、restrict 真实断开与冷却重连、断开后 `kill -9` 守护进程的启动恢复、配置校验、`status-json` 解析、启停脚本单实例与停止恢复。
- 短时采样显示：稳定息屏周期内模块进程几乎无 CPU 占用、无 ping/scan 调用；弱信号观察态是模块自身开销最高的状态；更长时长的 A/B 功耗对比需按第 9 节方法自行采集。
- 已知限制：
  - 不同 Android/ROM 的 `cmd wifi` 子命令与 `iw` 输出可能不同；模块会回退并在 `test`/日志中记录。
  - `INTERNET_DOWN_DISCONNECT=0` 时互联网不可达仅记录，不单独触发断开，避免把内地目标偶发不可达误判为链路故障。
  - 模拟钩子 `GUARD_SIM_RSSI / GUARD_SIM_MOBILE_DATA / GUARD_SIM_SSID / GUARD_SIM_FREQ / GUARD_SIM_TXRATE` 仅在显式设置环境变量时生效，正常开机 service 不设置它们。
  - `toggle` 兼容方式会关闭整个 Wi-Fi，非默认；仅当 `restrict` 命令报错时自动兜底并记录 `DISCONNECT_FALLBACK`。

---

## 12. 异常情况恢复方案

| 异常 | 模块行为 | 手动兜底 |
|---|---|---|
| 守护进程被 `kill -9`/崩溃 | `state` 中保留 `RESTRICT_ACTIVE=1` 或 `WIFI_DISABLED_BY_US=1`；下次 `start`（含开机 `service.sh`）会先自动 `stop-restricting`（或开 Wi-Fi）并 `start-scan` | `cmd wifi stop-restricting-auto-join-to-subscription-id`；`cmd wifi set-wifi-enabled enabled`；`cmd wifi start-scan` |
| 正常 `stop`/`restart`/卸载 | `trap TERM` 或 `guard.sh stop/uninstall` 立即恢复 Wi-Fi 并清 state；冷却等待分段 sleep 保证及时响应 | 同上 |
| 断网后一直无法切移动数据（`switch_result=fail`） | 仍进入冷却并在结束后解除限制/重连 Wi-Fi，不会把设备留在无网络状态 | 检查移动数据是否开启，或 `sh wifi_guard.sh disable` |
| 误触发/配置错误 | 立即 `sh wifi_guard.sh disable`（停止+恢复，开机不自启）或 `set-config MODE=monitor` 只观察不断开 | 删除 `/data/adb/wifi_weak_guard/config.conf` 后 `restart` 会回落到内置默认值；或还原 `config.conf.v1.bak` |
| 卸载 | `uninstall.sh` / `guard.sh uninstall` 停止进程、恢复 Wi-Fi、删除数据目录 | 手动 `cmd wifi stop-restricting...` + `cmd wifi set-wifi-enabled enabled` |

---

## 13. 变更日志

**v2.0.2**
- 修复/增强 WebUI 配置界面加载：增加禁止缓存 meta、内联 favicon、顶层错误/加载提示、命令执行超时保护、轮询防重叠与页面隐藏暂停；`status-json` 改为单次 awk 生成，消除每次轮询 4~5 秒的卡顿与大量子进程。
- 模块更名去除设备型号后缀，作者改为通用贡献者标识，版本号升级到 v2.0.2 / versionCode 201；补充免责声明与宿主机打包脚本。

**v2.0.0**
- 新增：频段(2.4/5/6GHz)、频率、TX/RX 链路速率读取；`cmd wifi status` 回退；sysfs 亮度判断屏幕状态（0 fork）。
- 新增：网关连通性/丢包/平均 RTT/链路速率综合判断链路质量；`ping -I wlan0` 绑定 Wi-Fi 的国内目标可达性检测，区分“链路故障”与“互联网不可达”。
- 新增：-78dBm 观察 / <-83dBm 且链路差快速断开 / 持续 20s 断开 / 90s 冷却 / -72dBm 滞回的状态机。
- 新增：`DISCONNECT_METHOD=restrict`（断当前关联不关射频），冷却结束 `stop-restricting` + `start-scan`，冷却期防自动重连。
- 新增：断开前只读检查移动数据（兼容双卡 `mobile_data1..4`），断开后校验默认网络切换并记录 `switch_result`。
- 新增：`MODE=enabled|monitor|disabled`；`enable/disable/mode` 子命令与 `disabled` 标记；全部阈值可配置并强校验；日志轮转；`metrics` 指标采集；`status-json`；WebUI。

---

## 14. License

本项目采用 **GNU General Public License v3.0（GPL-3.0）**，完整未经修改的许可证文本见 `LICENSE`。

- 允许包括商业用途在内的使用、修改与再分发；分发衍生作品或二进制时须遵守 GPL-3.0 的相应义务，包括向接收者提供对应源代码、保留版权与许可声明、附带许可证文本等。
- 本项目按“现状”提供，不附带任何明示或默示的担保；使用风险自负。
- 源代码、构建脚本与安装包通过本仓库及对应的 GitHub Release 提供。
