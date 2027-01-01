#!/system/bin/sh
# AutoPurge Pro 卸载清理脚本 (v5.4.1)
# 停止模块自身所有守护进程与活动清理任务；保留用户配置与历史记录。
PATH="/system/bin:/system/xbin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:$PATH"
export PATH

SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)"
CONFIG_DIR="${AUTOPURGE_CONFIG_DIR:-/data/media/0/Android/Clear/清理垃圾}"
PRIV_DIR="${AUTOPURGE_PRIV_DIR:-/data/adb/autopurge}"

stop_pid_if_match() {
    local pid="$1" pat="$2" cmd n
    pid=$(printf '%s' "$pid" | tr -d ' \r\n')
    case "$pid" in ''|*[!0-9]*) return 0 ;; esac
    [ "$pid" = "$$" ] && return 0
    [ -r "/proc/$pid/cmdline" ] || return 0
    cmd=$(tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
    case "$cmd" in
        *"$pat"*) ;;
        *) return 0 ;;
    esac
    kill "$pid" 2>/dev/null
    n=0
    while [ "$n" -lt 4 ] && kill -0 "$pid" 2>/dev/null; do
        sleep 1
        n=$((n + 1))
    done
    if [ -r "/proc/$pid/cmdline" ]; then
        cmd=$(tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
        case "$cmd" in
            *"$pat"*) kill -9 "$pid" 2>/dev/null ;;
        esac
    fi
}

for base in "$SELF_DIR" /data/adb/modules/Clear_Rubbish /data/adb/ksu/modules/Clear_Rubbish; do
    [ -n "$base" ] && [ -d "$base" ] || continue
    [ -x "$base/bin/Timing_Settings.sh" ] && /system/bin/sh "$base/bin/Timing_Settings.sh" stop >/dev/null 2>&1
    rm -f "$base/cron.starttime" "$base/cron.starttime.tmp"
    [ -x "$base/bin/interval_daemon.sh" ] && /system/bin/sh "$base/bin/interval_daemon.sh" stop >/dev/null 2>&1
    [ -x "$base/bin/auto_trigger.sh" ] && /system/bin/sh "$base/bin/auto_trigger.sh" stop >/dev/null 2>&1
    for p in /proc/[0-9]*; do
        pid="${p#/proc/}"
        stop_pid_if_match "$pid" "$base/bin/autopurge_ctl.sh"
        stop_pid_if_match "$pid" "$base/engine/autopurge_scan"
    done
done

# 清理锁与运行期状态文件（拒绝跟随符号链接）
for dir in "$PRIV_DIR" "$CONFIG_DIR"; do
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    for item in .cleanup.lock .cleanup-task.lock .cleanup.lock.recover .cleanup-task.lock.recover Cleanup.pid Cleanup.state Cleanup.lock; do
        p="$dir/$item"
        [ -e "$p" ] && [ ! -L "$p" ] || continue
        if [ -d "$p" ]; then rm -rf "$p" 2>/dev/null; else rm -f "$p" 2>/dev/null; fi
    done
done
exit 0
