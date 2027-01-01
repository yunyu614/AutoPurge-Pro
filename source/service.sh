#!/system/bin/sh
# AutoPurge Pro 开机启动脚本 (v5.4.0)
PATH="/system/bin:/system/xbin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:$PATH"
export PATH

MODDIR="${0%/*}"
[ -n "$MODDIR" ] || exit 1

# 有界等待系统启动与共享存储就绪（避免在无 bootanim 的 GSI/ROM 上死等）
waited=0
while [ "$waited" -lt 120 ]; do
    boot_ok="$(getprop sys.boot_completed 2>/dev/null)"
    anim="$(getprop init.svc.bootanim 2>/dev/null)"
    if [ "$boot_ok" = "1" ] && { [ -z "$anim" ] || [ "$anim" = "stopped" ]; }; then
        break
    fi
    sleep 2
    waited=$((waited + 2))
done

waited=0
while [ "$waited" -lt 60 ]; do
    if [ -d "/data/media/0/Android" ] || [ -d "/sdcard/Android" ]; then
        break
    fi
    sleep 2
    waited=$((waited + 2))
done

chmod 0755 "$MODDIR/Main.sh" "$MODDIR/action.sh" "$MODDIR/bin/autopurge_ctl.sh" \
    "$MODDIR/bin/Timing_Settings.sh" "$MODDIR/bin/interval_daemon.sh" \
    "$MODDIR/bin/auto_trigger.sh" "$MODDIR/bin/MTClear" \
    "$MODDIR/engine/autopurge_scan" 2>/dev/null

# 统一由控制脚本初始化环境、同步状态并按开关启动调度与自动触发守护进程
/system/bin/sh "$MODDIR/bin/autopurge_ctl.sh" init >/dev/null 2>&1
/system/bin/sh "$MODDIR/bin/autopurge_ctl.sh" apply >/dev/null 2>&1
