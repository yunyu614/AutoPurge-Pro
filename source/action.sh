#!/system/bin/sh
# AutoPurge Pro 模块快捷清理入口 (v5.4.0)
PATH="/system/bin:/system/xbin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:$PATH"
export PATH

MODDIR="${0%/*}"
echo "- AutoPurge Pro: 开始执行一键清理..."
out=$(/system/bin/sh "$MODDIR/bin/autopurge_ctl.sh" clean manual 2>&1)
rc=$?
case "$out" in
    *'"status":"already_running"'*)
        echo "- 已有清理任务正在运行，本次未重复执行。"
        exit 0
        ;;
esac
if [ "$rc" -ne 0 ]; then
    echo "- 清理执行失败（退出码 $rc）：$out" >&2
    exit "$rc"
fi
echo "- 清理完成！"
