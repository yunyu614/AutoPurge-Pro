#!/system/bin/sh
# AutoPurge Pro 定时/自动清理统一入口 (v5.3.1)
PATH="/system/bin:/system/xbin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:$PATH"
export PATH

MODDIR="${AUTOPURGE_MODDIR:-${0%/*}}"
[ -x "$MODDIR/bin/autopurge_ctl.sh" ] || exit 1
exec /system/bin/sh "$MODDIR/bin/autopurge_ctl.sh" clean auto
