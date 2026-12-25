#!/system/bin/sh
# AutoPurge Pro 安装脚本（KernelSU、Magisk、APatch 通用）
#
# 这些管理器安装模块时只运行本文件，不运行 install.sh。以前仓库里只有 install.sh，
# 安装时的初始化实际上从未执行过。这里不询问任何问题，全部采用默认设置；
# 各项开关安装后可以在 WebUI 里修改。
SKIPMOUNT=true

ui_print "===================================================="
ui_print "   AutoPurge Pro"
ui_print "   作者: liancan"
ui_print "===================================================="

# 解压不完整时直接中止，并说明缺了什么，避免装上一个不能运行的模块。
for f in module.prop bin/autopurge_ctl.sh engine/autopurge_scan webroot/index.html; do
    if [ ! -e "$MODPATH/$f" ]; then
        abort "! 安装包不完整，缺少 $f，请重新下载后再安装"
    fi
done

ui_print "- 正在初始化配置目录..."
TARGET_DIR="/data/media/0/Android/Clear/清理垃圾"
if ! mkdir -p "$TARGET_DIR/名单配置" "$TARGET_DIR/自定义定时设置" 2>/dev/null; then
    ui_print "! 无法创建配置目录，稍后会在开机时重试"
fi
if [ -d "$TARGET_DIR" ]; then
    # 只在文件不存在时复制模板；升级时保留用户已有的配置和名单。
    if [ ! -f "$TARGET_DIR/配置.conf" ]; then
        cp -f "$MODPATH/Configuration_File/配置.conf" "$TARGET_DIR/配置.conf" 2>/dev/null
    fi
    if [ ! -f "$TARGET_DIR/名单配置/黑名单.conf" ]; then
        cp -f "$MODPATH/Configuration_File/名单配置/黑名单.conf" "$TARGET_DIR/名单配置/黑名单.conf" 2>/dev/null
    fi
    if [ ! -f "$TARGET_DIR/名单配置/白名单.conf" ]; then
        cp -f "$MODPATH/Configuration_File/名单配置/白名单.conf" "$TARGET_DIR/名单配置/白名单.conf" 2>/dev/null
    fi
    if [ ! -f "$TARGET_DIR/名单配置/MT.conf" ]; then
        cp -f "$MODPATH/Configuration_File/名单配置/MT.conf" "$TARGET_DIR/名单配置/MT.conf" 2>/dev/null
    fi
    if [ ! -f "$TARGET_DIR/自定义定时设置/定时设置.conf" ]; then
        cp -f "$MODPATH/Configuration_File/自定义定时设置/定时设置.conf" "$TARGET_DIR/自定义定时设置/定时设置.conf" 2>/dev/null
    fi
    chmod 755 "$TARGET_DIR" "$TARGET_DIR/名单配置" "$TARGET_DIR/自定义定时设置" 2>/dev/null
    find "$TARGET_DIR" -type f -name "*.conf" -exec chmod 644 {} + 2>/dev/null
fi

ui_print "- 正在配置执行权限..."
# 管理器默认把文件设为 0644；脚本和引擎必须可执行，否则开机前无法使用。
set_perm_recursive "$MODPATH/bin" 0 0 0755 0755
set_perm_recursive "$MODPATH/engine" 0 0 0755 0755
set_perm_recursive "$MODPATH/Service_Config" 0 0 0755 0755
set_perm_recursive "$MODPATH/lib" 0 0 0755 0644
for f in service.sh uninstall.sh action.sh Main.sh post-fs-data.sh boot-completed.sh; do
    if [ -e "$MODPATH/$f" ]; then
        set_perm "$MODPATH/$f" 0 0 0755
    fi
done

# 模板已经复制完毕，模块目录里不再保留。install.sh 不会被任何管理器执行，一并移除。
rm -rf "$MODPATH/Configuration_File" 2>/dev/null
rm -f "$MODPATH/install.sh" 2>/dev/null

ui_print "- 安装完成。重启后在 KernelSU 管理器里打开 WebUI 使用。"
ui_print "- 默认设置可以直接使用；强力模式、聊天媒体自动清理等选项在 WebUI 里开启。"
