#!/system/bin/sh
# AutoPurge Pro 自动触发守护进程 (v5.4.2)
# 支持：
#   1. 熄屏持续 10 分钟后自动清理（两次至少间隔 6 小时）
#   2. 可用空间低于 low_storage_percent 时在熄屏期触发（独立于熄屏开关，两次至少间隔 1 小时）
#   3. 电量低于 min_battery_percent 或电池温度高于 max_temp_c 时自动顺延，保护续航与温控

PATH="/system/bin:/system/xbin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:$PATH"
export PATH
# 用 BusyBox ash 执行本脚本：同机实测 mksh 每次 fork+exec 约 12ms，ash 约 3ms。
if [ -n "${KSH_VERSION:-}" ] && command -v busybox >/dev/null 2>&1; then
    exec busybox sh "$0" "$@"
fi

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)"
MODDIR="${AUTOPURGE_MODDIR:-$(dirname -- "$SCRIPT_DIR")}"
CONFIG_DIR="${AUTOPURGE_CONFIG_DIR:-/data/media/0/Android/Clear/清理垃圾}"
MAIN_CONF="$CONFIG_DIR/配置.conf"
PID_FILE="$MODDIR/auto_trigger.pid"
START_FILE="$MODDIR/auto_trigger.starttime"
LOCK_DIR="$MODDIR/.auto_trigger.lock"
STATE_FILE="$MODDIR/auto_trigger.state"
LOW_STATE_FILE="$MODDIR/auto_trigger_low.state"
LAST_AUTO_FILE="$CONFIG_DIR/Last_auto_clean"
LOG_FILE="$MODDIR/auto_trigger.log"

SCREEN_OFF_WAIT=600
SCREEN_OFF_COOLDOWN=21600
LOW_STORAGE_COOLDOWN=3600

getv() {
    local v
    [ -f "$2" ] || { printf '%s' "${3:-}"; return 0; }
    v=$(sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$2" 2>/dev/null | tail -n1 | tr -d ' \r\t')
    [ -n "$v" ] && printf '%s' "$v" || printf '%s' "${3:-}"
}

log_line() {
    local sz=0
    [ -f "$LOG_FILE" ] || : > "$LOG_FILE" 2>/dev/null
    sz=$(wc -c < "$LOG_FILE" 2>/dev/null | tr -d ' ')
    case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
    [ "$sz" -gt 1048576 ] && mv -f "$LOG_FILE" "$LOG_FILE.1" 2>/dev/null && : > "$LOG_FILE"
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG_FILE" 2>/dev/null
}

proc_start_time() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ -r "/proc/$1/stat" ] || return 1
    sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null | awk '{ if ($20 ~ /^[0-9]+$/) print $20; else exit 1 }'
}

read_pid() {
    [ -f "$PID_FILE" ] && cat "$PID_FILE" 2>/dev/null | tr -d ' \r\n'
}

pid_is_daemon() {
    local pid="$1" cmd expected actual
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$pid" 2>/dev/null || return 1
    [ -r "/proc/$pid/cmdline" ] || return 1
    cmd=$(tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
    case "$cmd" in *auto_trigger.sh*run*) ;; *) return 1 ;; esac
    expected=$(cat "$START_FILE" 2>/dev/null | tr -d ' \r\n')
    actual=$(proc_start_time "$pid" 2>/dev/null)
    [ -n "$actual" ] || return 1
    [ -z "$expected" ] || [ "$actual" = "$expected" ]
}

stop_daemon() {
    local pid stopped=0
    pid="$(read_pid)"
    if pid_is_daemon "$pid"; then
        kill "$pid" 2>/dev/null
        while [ "$stopped" -lt 5 ] && kill -0 "$pid" 2>/dev/null; do
            sleep 1
            stopped=$((stopped + 1))
        done
        if pid_is_daemon "$pid"; then
            kill -9 "$pid" 2>/dev/null
        fi
    fi
    if [ "$(read_pid)" = "$pid" ]; then
        rm -f "$PID_FILE" "$START_FILE"
        rm -rf "$LOCK_DIR" 2>/dev/null
    fi
}

enabled_now() {
    local master sw low
    master="$(getv master_switch "$MAIN_CONF" "true")"
    [ "$master" = "false" ] && return 1
    sw="$(getv screen_off_cleaning "$MAIN_CONF" "true")"
    low="$(getv low_storage_percent "$MAIN_CONF" "10")"
    case "$low" in ''|*[!0-9]*) low=0 ;; esac
    [ "$sw" != "false" ] || [ "$low" -gt 0 ]
}

screen_state() {
    local bl bl_cur bl_max out bl_nodes=0 any_on=0
    # 背光节点在部分 ROM 上不随屏幕亮灭变化，也可能同时存在键盘灯等多个节点。
    # 先汇总所有可读节点：任一节点明显点亮即视为亮屏，全部为 0/极暗才视为熄屏；
    # 节点缺失或读数异常时再使用 dumpsys power，避免只看第一个节点造成误判。
    for bl in /sys/class/backlight/*/brightness; do
        [ -r "$bl" ] || continue
        bl_cur=$(cat "$bl" 2>/dev/null | tr -d ' \r\n')
        case "$bl_cur" in ''|*[!0-9]*) continue ;; esac
        bl_nodes=$((bl_nodes + 1))
        [ "$bl_cur" -gt 0 ] || continue
        bl_max=$(cat "${bl%brightness}max_brightness" 2>/dev/null | tr -d ' \r\n')
        case "$bl_max" in ''|*[!0-9]*|0) bl_max=255 ;; esac
        if [ $((bl_cur * 100 / bl_max)) -gt 8 ]; then
            any_on=1
        fi
    done
    if [ "$any_on" -eq 1 ]; then
        echo "on"
        return 0
    fi
    if [ "$bl_nodes" -gt 0 ]; then
        echo "off"
        return 0
    fi
    out=$(dumpsys power 2>/dev/null | grep -m1 -E 'mWakefulness=|Display power: state=|Display Power: state=')
    case "$out" in
        *Awake*|*state=ON*) echo "on" ;;
        *Asleep*|*Dozing*|*state=OFF*|*state=DOZE*) echo "off" ;;
        *) echo "unknown" ;;
    esac
}

free_percent() {
    df -Pk /data 2>/dev/null | awk 'NR==2 && $2+0 > 0 { printf "%d", int(($4 * 100) / $2) }'
}

battery_ok() {
    local min_bat max_temp cap temp
    min_bat="$(getv min_battery_percent "$MAIN_CONF" "20")"
    max_temp="$(getv max_temp_c "$MAIN_CONF" "42")"
    case "$min_bat" in ''|*[!0-9]*) min_bat=0 ;; esac
    case "$max_temp" in ''|*[!0-9]*) max_temp=0 ;; esac
    if [ "$min_bat" -gt 0 ] && [ -r /sys/class/power_supply/battery/capacity ]; then
        cap=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null | tr -d ' \r\n')
        case "$cap" in ''|*[!0-9]*) ;; *)
            if [ "$cap" -lt "$min_bat" ]; then
                log_line "当前电量 ${cap}% 低于阈值 ${min_bat}%，顺延本次自动清理"
                return 1
            fi
            ;;
        esac
    fi
    if [ "$max_temp" -gt 0 ]; then
        local tpath
        temp=""
        for tpath in \
            /sys/class/power_supply/battery/temp \
            /sys/class/power_supply/bms/temp \
            /sys/class/oplus_chg/battery/temp \
            /sys/class/cms_class/battery_temp; do
            if [ -r "$tpath" ]; then
                temp=$(cat "$tpath" 2>/dev/null | tr -d ' \r\n')
                [ -n "$temp" ] && break
            fi
        done
        case "$temp" in ''|*[!0-9]*) ;; *)
            # Android battery/temp 单位为 0.1℃（部分内核报 0.001℃）
            [ "$temp" -gt 2000 ] && temp=$((temp / 100))
            if [ "$temp" -gt $((max_temp * 10)) ]; then
                log_line "当前电池温度 $((temp / 10))℃ 高于阈值 ${max_temp}℃，顺延本次自动清理"
                return 1
            fi
            ;;
        esac
    fi
    return 0
}

trigger_clean() {
    local reason="$1" out rc
    log_line "触发自动清理：$reason"
    out=$(/system/bin/sh "$MODDIR/Main.sh" 2>&1)
    rc=$?
    [ -n "$out" ] && printf '%s\n' "$out" >> "$LOG_FILE" 2>/dev/null
    case "$out" in
        *'"status":"deferred"'*)
            # 电量/温控或总开关在清理入口再次检查后顺延，不消耗冷却时间。
            return 0
            ;;
    esac
    # 真实执行过（成功、部分完成或失败）都写入冷却时间，避免失败时每分钟重试。
    # 两个时间戳分开保存：熄屏至少 6 小时，低空间至少 1 小时；任一触发时同步刷新，
    # 避免同一轮熄屏清理后紧接着因为空间仍低而再次清理。
    date +%s > "$STATE_FILE" 2>/dev/null
    date +%s > "$LAST_AUTO_FILE" 2>/dev/null
    date +%s > "$LOW_STATE_FILE" 2>/dev/null
    return 0
}

acquire_daemon_lock() {
    local owner
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null
        return 0
    fi
    owner=$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -d ' \r\n')
    if [ -n "$owner" ] && pid_is_daemon "$owner"; then
        return 1
    fi
    rm -rf "$LOCK_DIR" 2>/dev/null
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null
        return 0
    fi
    return 1
}

release_daemon_lock() {
    local owner
    owner=$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -d ' \r\n')
    [ "$owner" = "$$" ] && rm -rf "$LOCK_DIR" 2>/dev/null
    [ "$(read_pid)" = "$$" ] && rm -f "$PID_FILE" "$START_FILE"
}

write_pid() {
    printf '%s\n' "$$" > "$PID_FILE" 2>/dev/null || return 1
    proc_start_time "$$" > "$START_FILE.tmp" 2>/dev/null || :
    [ ! -s "$START_FILE.tmp" ] || mv -f "$START_FILE.tmp" "$START_FILE"
    chmod 600 "$PID_FILE" "$START_FILE" 2>/dev/null
    return 0
}

run_loop() {
    local off_since="" last_auto last_low now state low_pct pct sleep_pid="" screen_sw
    if ! acquire_daemon_lock; then
        exit 0
    fi
    if ! write_pid; then
        release_daemon_lock
        exit 1
    fi
    RUNNING=1
    trap '' HUP
    trap 'RUNNING=0' TERM INT
    trap '[ -n "$sleep_pid" ] && kill "$sleep_pid" 2>/dev/null; release_daemon_lock; exit 0' EXIT

    log_line "自动触发守护已启动（PID $$）"
    while [ "$RUNNING" = 1 ]; do
        sleep 60 &
        sleep_pid=$!
        wait "$sleep_pid"
        sleep_pid=""
        [ "$RUNNING" = 1 ] || break
        if ! enabled_now; then
            log_line "自动触发开关均已关闭，守护进程退出"
            break
        fi
        now=$(date +%s)
        state=$(screen_state)
        last_auto=$(cat "$STATE_FILE" 2>/dev/null | tr -d ' \r\n')
        case "$last_auto" in ''|*[!0-9]*) last_auto=0 ;; esac
        last_low=$(cat "$LOW_STATE_FILE" 2>/dev/null | tr -d ' \r\n')
        case "$last_low" in ''|*[!0-9]*) last_low=0 ;; esac

        if [ "$state" = "off" ]; then
            [ -n "$off_since" ] || off_since="$now"
        else
            off_since=""
        fi
        screen_sw="$(getv screen_off_cleaning "$MAIN_CONF" "true")"
        low_pct="$(getv low_storage_percent "$MAIN_CONF" "10")"
        case "$low_pct" in ''|*[!0-9]*) low_pct=0 ;; esac

        if [ "$state" = "off" ] && [ "$screen_sw" != "false" ] &&
           [ $((now - off_since)) -ge "$SCREEN_OFF_WAIT" ] &&
           [ $((now - last_auto)) -ge "$SCREEN_OFF_COOLDOWN" ]; then
            if battery_ok; then
                trigger_clean "熄屏自动清理"
                now=$(date +%s)
                last_auto="$now"
                last_low="$now"
            fi
        elif [ "$low_pct" -gt 0 ] && [ $((now - last_low)) -ge "$LOW_STORAGE_COOLDOWN" ]; then
            # 低空间触发独立于熄屏开关和屏幕状态，亮屏时也按 1 小时间隔检查。
            pct=$(free_percent)
            case "$pct" in ''|*[!0-9]*) pct=100 ;; esac
            if [ "$pct" -lt "$low_pct" ] && battery_ok; then
                trigger_clean "空间不足（可用 ${pct}% < ${low_pct}%）"
                now=$(date +%s)
                last_auto="$now"
                last_low="$now"
            fi
        fi
    done
    release_daemon_lock
    log_line "自动触发守护已退出"
}

show_status() {
    local pid last last_low running=false sw low min_bat max_temp
    pid="$(read_pid)"
    if pid_is_daemon "$pid"; then running=true; else pid=""; fi
    last=$(cat "$STATE_FILE" 2>/dev/null | tr -d ' \r\n')
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    last_low=$(cat "$LOW_STATE_FILE" 2>/dev/null | tr -d ' \r\n')
    case "$last_low" in ''|*[!0-9]*) last_low=0 ;; esac
    sw="$(getv screen_off_cleaning "$MAIN_CONF" "true")"
    case "$sw" in true|false) ;; *) sw="true" ;; esac
    low="$(getv low_storage_percent "$MAIN_CONF" "10")"
    case "$low" in ''|*[!0-9]*) low="10" ;; esac
    min_bat="$(getv min_battery_percent "$MAIN_CONF" "20")"
    case "$min_bat" in ''|*[!0-9]*) min_bat="20" ;; esac
    max_temp="$(getv max_temp_c "$MAIN_CONF" "42")"
    case "$max_temp" in ''|*[!0-9]*) max_temp="42" ;; esac
    printf '{"running":%s,"pid":"%s","last_auto_epoch":%s,"last_low_epoch":%s,"screen_off_cleaning":"%s","low_storage_percent":"%s","min_battery_percent":"%s","max_temp_c":"%s"}\n' \
        "$running" "$pid" "$last" "$last_low" "$sw" "$low" "$min_bat" "$max_temp"
}

case "$1" in
    run) run_loop ;;
    stop) stop_daemon; echo '{"status":"stopped"}' ;;
    status) show_status ;;
    *)
        echo "Usage: $0 {run|stop|status}"
        exit 2
        ;;
esac
