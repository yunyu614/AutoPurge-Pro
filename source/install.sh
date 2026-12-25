##########################################################################################
# AutoPurge Pro v5.1.1 安装脚本
# Author: liancan
##########################################################################################
SKIPMOUNT=false
PROPFILE=true
POSTFSDATA=false
LATESTARTSERVICE=true

# ---------------------------------------------------------------- 音量键向导
# 修复：旧实现 getevent -c 1 只读一条事件即返回，而一次物理按压会产生
# DOWN/SYN/UP/SYN 多条事件；同一次按压的残留事件会被下一个问题立即消费，
# 造成"按一次键，前两个问题同时被作答"。
# 新实现：等待一次完整按压（按下 -> 消费到松开事件）才返回一次选择。

read_key_event() {
    # 读取一条输入事件，仅输出 EV_KEY 行（形如 "KEY_VOLUMEUP DOWN"），其余行为空
    # GETEVENT_TIMEOUT 非 0 时最多等这么多秒，避免用户不在场时安装无限期卡住
    local line
    if [ -n "${GETEVENT_TIMEOUT:-}" ]; then
        line=$(timeout "$GETEVENT_TIMEOUT" getevent -qlc 1 2>/dev/null) || return 1
    else
        line=$(getevent -qlc 1 2>/dev/null) || return 1
    fi
    set -- $line
    [ "$2" = "EV_KEY" ] || return 0
    printf '%s %s\n' "$3" "$4"
}

wait_volume_key() {
    # 阻塞直到一次完整的音量键按压结束；音量+ 返回 0，音量- 返回 1，
    # 读不到音量键（环境不支持或连续超时）返回 2，调用方应采用模板默认值
    local pressed="" ev fails=0
    GETEVENT_TIMEOUT=20
    while [ -z "$pressed" ]; do
        ev=$(read_key_event) || {
            fails=$((fails + 1))
            if [ "$fails" -ge 3 ]; then
                ui_print " - 音量键读取失败，采用模板默认配置"
                return 2
            fi
            sleep 1
            continue
        }
        set -- $ev
        case "$1" in
            KEY_VOLUMEUP)   pressed="up" ;;
            KEY_VOLUMEDOWN) pressed="down" ;;
        esac
    done
    # 消费本次按压剩余事件（含松开/REPEAT），保证一次按压只回答一个问题
    GETEVENT_TIMEOUT=""
    while :; do
        ev=$(read_key_event) || break
        set -- $ev
        [ -n "$1" ] || continue
        case "$2" in
            UP)
                case "$1" in KEY_VOLUMEUP|KEY_VOLUMEDOWN) break ;; esac
                ;;
            DOWN)
                # 按住期间另一枚音量键按下（极少见），以最后按下的为准
                case "$1" in
                    KEY_VOLUMEUP)   pressed="up" ;;
                    KEY_VOLUMEDOWN) pressed="down" ;;
                esac
                ;;
        esac
    done
    [ "$pressed" = "up" ] && return 0
    return 1
}

choose_key() {
    # 环境不支持 getevent 时直接采用模板默认值，避免安装卡死
    if ! command -v getevent >/dev/null 2>&1; then
        ui_print " - 当前环境不支持音量键选择，采用默认配置"
        return 2
    fi
    wait_volume_key
}

ask_feature() {
    # $1=序号 $2=功能名 $3=说明；输出到全局 ASK_RESULT
    ui_print ""
    ui_print ">> [$1] 是否开启【$2】？"
    ui_print "      $3"
    # 读不到音量键时保持模板默认值（开启），不能把全部功能都关掉。
    choose_key
    case $? in
        0)
        ui_print "      -> 状态: [开启]"
        ASK_RESULT="true"
        ;;
        2)
        ui_print "      -> 状态: [开启]（默认）"
        ASK_RESULT="true"
        ;;
        *)
        ui_print "      -> 状态: [关闭]"
        ASK_RESULT="false"
        ;;
    esac
}

print_modname() {
    ui_print "===================================================="
    ui_print "   AutoPurge Pro v5.1.1"
    ui_print "   模块作者: liancan"
    ui_print "===================================================="
    ui_print " - 一键清理: 先显示可清理大小，清理后按类别显示结果"
    ui_print " - 分档清理: 基础清理、深度清理，以及需要手动勾选的专项清理"
    ui_print " - 自动清理: 定时、熄屏 10 分钟后、可用空间不足时"
    ui_print " - 名单预览: 黑名单和 MT 名单由引擎逐条检查后执行"
    ui_print " - 安装完成后可在 WebUI 的首页和“我的”页面调整各个开关"
    ui_print "===================================================="
}

on_install() {
    ui_print "- 正在解压模块核心文件..."
    unzip -o "$ZIPFILE" -x "META-INF/*" -x "install.sh" -d "$MODPATH" >/dev/null 2>&1
    if [ ! -f "$MODPATH/webroot/index.html" ] || [ ! -f "$MODPATH/bin/autopurge_ctl.sh" ] || [ ! -f "$MODPATH/bin/interval_daemon.sh" ]; then
        abort "- 模块文件解压失败，请重新下载完整的 ZIP 安装包"
    fi

    TARGET_DIR="/data/media/0/Android/Clear/清理垃圾"
    mkdir -p "$TARGET_DIR/名单配置" "$TARGET_DIR/自定义定时设置"

    ui_print ""
    ui_print "------------- [ 自动清理向导 ] -------------"
    ui_print "  按 [音量+] = 开启，按 [音量-] = 关闭"
    ui_print "  每按一次对应一个问题，安装后可在 WebUI 修改"
    ui_print "---------------------------------------------"

    ask_feature "1/5" "自动清理总开关" \
        "关闭后所有自动任务都不会执行，手动清理不受影响"
    SET_MASTER="$ASK_RESULT"

    ask_feature "2/5" "定时清理" \
        "按设定的时间自动清理，默认每天 00:00 和 12:00 各一次"
    SET_TIMED="$ASK_RESULT"

    ask_feature "3/5" "APK 安装包清理" \
        "仅清理配置下载目录内 2 层以内的 APK / XAPK / APKS / APKM，不触碰其他目录"
    SET_APK="$ASK_RESULT"

    ask_feature "4/5" "模块残留清理" \
        "仅清理本模块目录内明确的 .bak / .backup 备份"
    SET_MOD_RESIDUE="$ASK_RESULT"

    ask_feature "5/5" "深度清理" \
        "清理可重新下载的应用缓存（网页、广告、插件与离线资源），应用会按需重新下载"
    SET_DEEP="$ASK_RESULT"

    ui_print "---------------------------------------------"
    ui_print "  向导完成，后续可在 WebUI 概览页随时调整"
    ui_print ""

    CONFIG_WAS_PRESENT=false
    if [ -f "$TARGET_DIR/配置.conf" ]; then
        CONFIG_WAS_PRESENT=true
    else
        cp -f "$MODPATH/Configuration_File/配置.conf" "$TARGET_DIR/配置.conf"
    fi

    set_conf() {
        local k="$1" v="$2" f="$3"
        if grep -q "^[[:space:]]*${k}[[:space:]]*=" "$f" 2>/dev/null; then
            sed -i "s|^[[:space:]]*${k}[[:space:]]*=.*|${k}=${v}|g" "$f"
        else
            echo "${k}=${v}" >> "$f"
        fi
    }
    # 首次安装应用向导选择；升级时绝不覆盖用户已保存的开关配置。
    if [ "$CONFIG_WAS_PRESENT" = "false" ]; then
        set_conf "master_switch" "$SET_MASTER" "$TARGET_DIR/配置.conf"
        set_conf "timed_cleaning" "$SET_TIMED" "$TARGET_DIR/配置.conf"
        set_conf "apk_cleaning" "$SET_APK" "$TARGET_DIR/配置.conf"
        set_conf "module_residue_cleaning" "$SET_MOD_RESIDUE" "$TARGET_DIR/配置.conf"
        set_conf "deep_cleaning" "$SET_DEEP" "$TARGET_DIR/配置.conf"
    fi

    if [ ! -f "$TARGET_DIR/名单配置/黑名单.conf" ]; then
        cp -f "$MODPATH/Configuration_File/名单配置/黑名单.conf" "$TARGET_DIR/名单配置/黑名单.conf"
    fi
    if [ ! -f "$TARGET_DIR/名单配置/白名单.conf" ]; then
        cp -f "$MODPATH/Configuration_File/名单配置/白名单.conf" "$TARGET_DIR/名单配置/白名单.conf"
    fi
    if [ ! -f "$TARGET_DIR/名单配置/MT.conf" ]; then
        cp -f "$MODPATH/Configuration_File/名单配置/MT.conf" "$TARGET_DIR/名单配置/MT.conf"
    fi
    if [ ! -f "$TARGET_DIR/自定义定时设置/定时设置.conf" ]; then
        cp -f "$MODPATH/Configuration_File/自定义定时设置/定时设置.conf" "$TARGET_DIR/自定义定时设置/定时设置.conf"
    fi

    # 定时脚本随模块安装、只从模块目录执行。旧版本放在共享存储上的那一份不再使用，升级时移除。
    rm -f "$TARGET_DIR/自定义定时设置/Timing_Settings.sh"

    # 升级旧版配置：补齐间隔调度字段，不覆盖用户已设置的每天时间
    TIMING_CONF="$TARGET_DIR/自定义定时设置/定时设置.conf"
    if [ -f "$TIMING_CONF" ]; then
        if ! grep -qE "^[[:space:]]*Set_Mode[[:space:]]*=" "$TIMING_CONF" 2>/dev/null; then
            printf '\n# 执行方式：daily=每天固定时间；interval=按间隔\nSet_Mode=daily\n' >> "$TIMING_CONF"
        fi
        if ! grep -qE "^[[:space:]]*Set_Interval[[:space:]]*=" "$TIMING_CONF" 2>/dev/null; then
            printf 'Set_Interval=6\n' >> "$TIMING_CONF"
        fi
        if ! grep -qE "^[[:space:]]*Set_Interval_Unit[[:space:]]*=" "$TIMING_CONF" 2>/dev/null; then
            printf 'Set_Interval_Unit=hour\n' >> "$TIMING_CONF"
        fi
    fi

    [ -f "$TARGET_DIR/Counter" ] || printf "目录=0\n文件=0\n" > "$TARGET_DIR/Counter"
    [ -f "$TARGET_DIR/Clear.log" ] || : > "$TARGET_DIR/Clear.log"
    [ -f "$TARGET_DIR/History_Files.log" ] || : > "$TARGET_DIR/History_Files.log"

    # 升级迁移：移除名单中的高风险规则并写入日志，包括会误删 .transforms 及过宽通配符的 MT 规则、
    # 指向用户数据目录的 MT 规则、落在白名单路径下的规则，以及指向系统关键目录和共享存储根目录的黑名单规则。
    AUTOPURGE_MODDIR="$MODPATH" AUTOPURGE_CONFIG_DIR="$TARGET_DIR" \
        sh "$MODPATH/bin/autopurge_ctl.sh" sanitize_rules >/dev/null 2>&1 || true

    rm -rf "$MODPATH/Configuration_File"
    ui_print "- 正在配置执行权限..."
}

set_permissions() {
    # KernelSU 安装时会自行设置 webroot 的权限和 SELinux 上下文，这里不覆盖它。
    for entry in "$MODPATH"/* "$MODPATH"/.[!.]*; do
        [ -e "$entry" ] || continue
        [ "${entry##*/}" = "webroot" ] && continue
        if [ -d "$entry" ]; then
            set_perm_recursive "$entry" 0 0 0755 0644
        else
            set_perm "$entry" 0 0 0644
        fi
    done
    set_perm_recursive "$MODPATH/bin" 0 0 0755 0755
    set_perm_recursive "$MODPATH/engine" 0 0 0755 0755
    set_perm_recursive "$MODPATH/Service_Config" 0 0 0755 0755
    set_perm "$MODPATH/Main.sh" 0 0 0755
    set_perm "$MODPATH/bin/interval_daemon.sh" 0 0 0755
    set_perm "$MODPATH/bin/Timing_Settings.sh" 0 0 0755
    set_perm "$MODPATH/bin/auto_trigger.sh" 0 0 0755
    set_perm "$MODPATH/action.sh" 0 0 0755
    set_perm "$MODPATH/service.sh" 0 0 0755
    set_perm "$MODPATH/uninstall.sh" 0 0 0755
    chmod 2770 "$TARGET_DIR/名单配置" 2>/dev/null
    chmod 2770 "$TARGET_DIR/自定义定时设置" 2>/dev/null
    chmod 0755 "$TARGET_DIR/自定义定时设置/Timing_Settings.sh" 2>/dev/null
    find "$TARGET_DIR/" -type f -name "*.conf" -exec chmod 644 {} + 2>/dev/null
    ui_print "- 安装完成！请在 KernelSU / APatch / MMRL 中打开 WebUI 使用。"
}
