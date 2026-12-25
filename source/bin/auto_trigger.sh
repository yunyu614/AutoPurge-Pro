#!/system/bin/sh
# AutoPurge Pro - 自动触发守护
#
# 手机熄屏一段时间后，或可用空间低于设定比例时，执行一次自动清理。
# 这样清理发生在用户没有使用手机的时候，感觉不到任何卡顿。
# 守护每分钟醒来一次，只读一次屏幕状态和一次磁盘剩余空间，开销可以忽略。
#
# 用法：
#   auto_trigger.sh run     前台运行（由 apply_services 在后台拉起）
#   auto_trigger.sh stop    停止
#   auto_trigger.sh status  输出 JSON 状态

MODDIR="${AUTOPURGE_MODDIR:-$(CDPATH= cd -- "$(dirname -- "$0")/.." 2>/dev/null && pwd)}"
[ -d "$MODDIR/bin" ] || MODDIR="$(dirname -- "$(dirname -- "$0")")"
CONFIG_DIR="${AUTOPURGE_CONFIG_DIR:-/data/media/0/Android/Clear/清理垃圾}"
MAIN_CONF="$CONFIG_DIR/配置.conf"
LAST_AUTO="$CONFIG_DIR/Last_auto_clean"
PID_FILE="$MODDIR/auto_trigger.pid"
START_FILE="$MODDIR/auto_trigger.starttime"
LOCK_DIR="$MODDIR/.auto_trigger.lock"
SCRIPT_PATH="$MODDIR/bin/auto_trigger.sh"

OFF_DELAY=600            # 熄屏满 10 分钟后才清理
OFF_INTERVAL=21600       # 熄屏触发的清理至少间隔 6 小时
LOW_INTERVAL=3600        # 空间不足触发的清理至少间隔 1 小时

getv() {
    sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$2" 2>/dev/null | tail -n1 | tr -d ' \r\t'
}

proc_start_time() {
    local pid="$1"
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    [ -r "/proc/$pid/stat" ] || return 1
    sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | awk '{ if ($20 ~ /^[0-9]+$/) print $20; else exit 1 }'
}

pid_is_daemon() {
    local pid="$1" cmd="" expected_start="" actual_start=""
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$pid" 2>/dev/null || return 1
    [ -r "/proc/$pid/cmdline" ] || return 1
    cmd="$(tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)"
    case "$cmd" in *"$SCRIPT_PATH"*) ;; *) return 1 ;; esac
    expected_start="$(cat "$START_FILE" 2>/dev/null | tr -d ' \r\n')"
    actual_start="$(proc_start_time "$pid" 2>/dev/null)"
    [ -n "$actual_start" ] || return 1
    [ -z "$expected_start" ] || [ "$actual_start" = "$expected_start" ]
}

read_pid() {
    [ -f "$PID_FILE" ] || return 1
    cat "$PID_FILE" 2>/dev/null | tr -d ' \r\n'
}

write_pid() {
    printf '%s\n' "$$" > "$PID_FILE" 2>/dev/null || return 1
    proc_start_time "$$" > "$START_FILE.tmp" 2>/dev/null || :
    [ ! -s "$START_FILE.tmp" ] || mv -f "$START_FILE.tmp" "$START_FILE"
    chmod 600 "$PID_FILE" "$START_FILE" 2>/dev/null
    return 0
}

stop_daemon() {
    local pid child cmd
    pid="$(read_pid)"
    if pid_is_daemon "$pid" && [ "$pid" != "$$" ]; then
        # 先结束 sleep 子进程，让守护进程立即从等待中返回
        for child in $(cat "/proc/$pid/task/$pid/children" 2>/dev/null); do
            case "$child" in ''|*[!0-9]*) continue ;; esac
            cmd="$(tr '\000' ' ' < "/proc/$child/cmdline" 2>/dev/null)"
            case "$cmd" in *sleep*) kill "$child" 2>/dev/null ;; esac
        done
        kill "$pid" 2>/dev/null
        local n=0
        while [ "$n" -lt 5 ] && kill -0 "$pid" 2>/dev/null; do
            sleep 1
            n=$((n + 1))
        done
        kill -9 "$pid" 2>/dev/null
    fi
    rm -f "$PID_FILE" "$START_FILE" "$START_FILE.tmp"
    rm -f "$LOCK_DIR/pid" 2>/dev/null
    rmdir "$LOCK_DIR" 2>/dev/null
}

enabled_now() {
    [ "$(getv master_switch "$MAIN_CONF")" != "false" ] && [ "$(getv screen_off_cleaning "$MAIN_CONF" "true")" != "false" ]
}

screen_state() {
    # 输出 Awake / Asleep / Dozing；读不到时输出空，此时不触发熄屏清理
    dumpsys power 2>/dev/null | grep -m1 -o 'mWakefulness=[A-Za-z]*' | cut -d= -f2
}

free_percent() {
    # 输出 /data 可用空间百分比；读不到时输出空
    df -k /data 2>/dev/null | awk 'NR == 2 { if ($2 + 0 > 0) printf "%d", $4 * 100 / $2 }'
}

run_cleanup_now() {
    AUTOPURGE_MODDIR="$MODDIR" AUTOPURGE_CONFIG_DIR="$CONFIG_DIR" \
        /system/bin/sh "$MODDIR/Main.sh" >> "$MODDIR/auto_trigger.log" 2>&1
    date +%s > "$LAST_AUTO" 2>/dev/null
    chmod 644 "$LAST_AUTO" 2>/dev/null
}

acquire_daemon_lock() {
    local owner
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null || {
            rmdir "$LOCK_DIR" 2>/dev/null
            return 1
        }
        return 0
    fi
    owner=$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -d ' \r\n')
    if pid_is_daemon "$owner"; then
        return 1
    fi
    rm -f "$LOCK_DIR/pid" 2>/dev/null
    rmdir "$LOCK_DIR" 2>/dev/null
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null || {
            rmdir "$LOCK_DIR" 2>/dev/null
            return 1
        }
        return 0
    fi
    return 1
}

release_daemon_lock() {
    local owner
    owner=$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -d ' \r\n')
    if [ "$owner" = "$$" ]; then
        rm -f "$LOCK_DIR/pid" 2>/dev/null
        rmdir "$LOCK_DIR" 2>/dev/null
    fi
}

run_loop() {
    local off_since="" last_auto now state low_pct pct sleep_pid cleaned_this_tick

    if ! acquire_daemon_lock; then
        exit 0
    fi
    if ! write_pid; then
        release_daemon_lock
        exit 1
    fi
    RUNNING=1
    trap 'RUNNING=0' TERM INT HUP
    trap 'kill ${sleep_pid:-0} 2>/dev/null; release_daemon_lock; exit 0' EXIT

    while [ "$RUNNING" = 1 ]; do
        # 用 wait 等待子进程：收到停止信号时 trap 会立即执行，不必等 sleep 结束。
        sleep 60 &
        sleep_pid=$!
        wait "$sleep_pid"
        if [ "$RUNNING" != 1 ]; then
            kill "$sleep_pid" 2>/dev/null
            break
        fi
        if ! enabled_now; then
            log_line "总开关或熄屏清理已关闭，守护进程退出"
            break
        fi
        now=$(date +%s)
        state=$(screen_state)
        case "$state" in
            Asleep|Dozing) [ -n "$off_since" ] || off_since="$now" ;;
            *) off_since="" ;;
        esac
        last_auto=$(cat "$LAST_AUTO" 2>/dev/null | tr -d ' \r\n')
        case "$last_auto" in ''|*[!0-9]*) last_auto=0 ;; esac

        cleaned_this_tick=0
        if [ -n "$off_since" ] && [ $((now - off_since)) -ge "$OFF_DELAY" ] && \
           [ $((now - last_auto)) -ge "$OFF_INTERVAL" ]; then
            log_line "手机已熄屏一段时间，开始自动清理"
            run_cleanup_now
            off_since=""
            cleaned_this_tick=1
        fi

        # 仅在熄屏/待机状态检查低空间触发，避免用户正在使用手机时引发卡顿
        if [ "$cleaned_this_tick" -eq 0 ] && [ -n "$off_since" ]; then
            low_pct=$(getv low_storage_percent "$MAIN_CONF" "10")
            case "$low_pct" in ''|*[!0-9]*) low_pct=10 ;; esac
            if [ "$low_pct" -gt 0 ]; then
                pct=$(free_percent)
                if [ -n "$pct" ] && [ "$pct" -lt "$low_pct" ] && [ $((now - last_auto)) -ge "$LOW_INTERVAL" ]; then
                    log_line "熄屏且可用空间低于 ${low_pct}%（当前 ${pct}%），开始自动清理"
                    run_cleanup_now
                fi
            fi
        fi
    done

    if [ "$(read_pid)" = "$$" ]; then
        rm -f "$PID_FILE" "$START_FILE"
    fi
    release_daemon_lock
    log_line "自动触发守护已退出"
}

log_line() {
    local log="$MODDIR/auto_trigger.log" size
    [ -f "$log" ] || : > "$log" 2>/dev/null
    size=$(wc -c < "$log" 2>/dev/null | tr -d ' ')
    case "$size" in ''|*[!0-9]*) size=0 ;; esac
    if [ "$size" -gt 1048576 ]; then
        mv -f "$log" "$log.1" 2>/dev/null && : > "$log"
    fi
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$log" 2>/dev/null
    chmod 600 "$log" 2>/dev/null
}

show_status() {
    local pid running=false last
    pid="$(read_pid)"
    if pid_is_daemon "$pid"; then running=true; else pid=""; fi
    last=$(cat "$LAST_AUTO" 2>/dev/null | tr -d ' \r\n')
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    printf '{"running":%s,"pid":"%s","last_auto_epoch":%s,"screen_off_cleaning":"%s","low_storage_percent":"%s"}\n' \
        "$running" "$pid" "$last" \
        "$(getv screen_off_cleaning "$MAIN_CONF" "true")" \
        "$(getv low_storage_percent "$MAIN_CONF" "10")"
}

case "$1" in
    run) run_loop ;;
    stop) stop_daemon; echo '{"status":"stopped"}' ;;
    status) show_status ;;
    *) echo "Usage: $0 {run|stop|status}"; exit 2 ;;
esac
