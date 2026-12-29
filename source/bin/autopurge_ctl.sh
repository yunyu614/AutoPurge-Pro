#!/system/bin/sh
# AutoPurge Pro 核心控制与统计引擎
# Author: liancan
#
# 设计要点：
# - 所有命令输出 JSON 或简短文本，供 WebUI / action.sh / Main.sh 消费；
# - 清理任务通过状态文件 + PID 文件后台执行，支持重复触发保护；
# - run_cleanup 使用目录锁避免 cron 与手动清理并发导致的计数竞争。

PATH="/system/bin:/system/xbin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:$PATH"
export PATH

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)"
SCRIPT_PATH="$SCRIPT_DIR/autopurge_ctl.sh"
MODDIR="${AUTOPURGE_MODDIR:-$(dirname -- "$SCRIPT_DIR")}"
[ -d "$MODDIR" ] || MODDIR="/data/adb/modules/Clear_Rubbish"
[ -d "$MODDIR" ] || MODDIR="/data/adb/ksu/modules/Clear_Rubbish"
CONFIG_DIR="${AUTOPURGE_CONFIG_DIR:-/data/media/0/Android/Clear/清理垃圾}"
PRIV_DIR="${AUTOPURGE_PRIV_DIR:-/data/adb/autopurge}"
QUARANTINE_DIR="${AUTOPURGE_QUARANTINE_DIR:-/data/media/0/.autopurge_quarantine}"
LIST_DIR="$CONFIG_DIR/名单配置"
TIMING_DIR="$CONFIG_DIR/自定义定时设置"

MAIN_CONF="$CONFIG_DIR/配置.conf"
TIMING_CONF="$TIMING_DIR/定时设置.conf"
BLACKLIST="$LIST_DIR/黑名单.conf"
WHITELIST="$LIST_DIR/白名单.conf"
MTLIST="$LIST_DIR/MT.conf"

CLEAR_LOG="$CONFIG_DIR/Clear.log"
HISTORY_LOG="$CONFIG_DIR/History_Files.log"
TREND_FILE="$CONFIG_DIR/Trend.jsonl"
FILE_PATHS_CONF="$CONFIG_DIR/FilePaths.conf"
CAT_STATS="$CONFIG_DIR/CategoryStats.conf"
CLEAN_SUMMARY="$CONFIG_DIR/Cleanup_summary.json"
COUNTER_FILE="$CONFIG_DIR/Counter"
STATS_JSON="$CONFIG_DIR/Stats.json"
CLEAN_STATE="$CONFIG_DIR/Cleanup.state"
CLEAN_PID="$CONFIG_DIR/Cleanup.pid"
CLEAN_WORKER_LOG="$CONFIG_DIR/Cleanup_worker.log"
CLEAN_LOCK="$CONFIG_DIR/.cleanup.lock"
CLEAN_TASK_LOCK="$CONFIG_DIR/.cleanup-task.lock"

ENGINE="$MODDIR/engine/autopurge_scan"
DEEP_RULES="$MODDIR/engine/rules/deep_paths.conf"
RUN_FREED_BYTES=0
RUN_REMOVED=0
RUN_REMOVED_DIRS=0
RUN_BEFORE_LINES=0
RUN_RESULT_FILES=0
RUN_RESULT_DIRS=0
RUN_RESULT_FREED_KB=0

# ---------------------------------------------------------------- 基础工具

json_escape() {
    printf '%s' "$1" | tr '\r\n\t' '   ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# Android mksh 的 $(( )) 为 32 位有符号整数，累计字节超过 2 GiB 会溢出成负数。
# 统一使用 awk 64 位浮点整数格式（%.0f）做无符号大数累加与下界比较。
sum_uint() {
    awk -v a="${1:-0}" -v b="${2:-0}" 'BEGIN { printf "%.0f", a + b }'
}

max_uint() {
    awk -v a="${1:-0}" -v b="${2:-0}" 'BEGIN { printf "%.0f", (a > b ? a : b) }'
}

stats_field_is_negative() {
    grep -Eq "\"$1\"[[:space:]]*:[[:space:]]*-[0-9]+" "$STATS_JSON" 2>/dev/null
}

get_conf_val() {
    # $1=key $2=file $3=default
    local val
    val=$(grep -E "^[[:space:]]*$1[[:space:]]*=" "$2" 2>/dev/null | tail -n1 | cut -d'=' -f2- | tr -d ' \r\t')
    [ -z "$val" ] && val="$3"
    printf '%s' "$val"
}

path_is_child_of() {
    # $1=候选路径 $2=允许的根目录；不接受根目录本身或根目录之外的路径。
    case "$1" in "$2"/*) return 0 ;; *) return 1 ;; esac
}

path_has_symlink_component() {
    # $1=候选路径 $2=可信根目录；检查根目录以下每一级，防止词法子路径经符号链接逃逸。
    local candidate="$1" root="$2" relative component current
    path_is_child_of "$candidate" "$root" || return 1
    relative=${candidate#"$root"/}
    current="$root"
    while [ -n "$relative" ]; do
        component=${relative%%/*}
        if [ "$relative" = "$component" ]; then
            relative=""
        else
            relative=${relative#*/}
        fi
        [ -n "$component" ] || continue
        current="$current/$component"
        [ ! -L "$current" ] || return 0
    done
    return 1
}

is_protected_system_path() {
    case "$1" in
        /data/media/0|/data/media/0/*)
            return 1 ;;
        /|/data|/data/*|/system|/system/*|/vendor|/vendor/*|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/apex|/apex/*|/metadata|/metadata/*)
            return 0 ;;
        *) return 1 ;;
    esac
}

get_path_val() {
    # 读取 FilePaths.conf 中的路径并做安全校验，非法值回退默认。
    local key="$1" default_val="$2" val
    val=$(sed -n "s/^${key}=//p" "$FILE_PATHS_CONF" 2>/dev/null | tail -n1 | tr -d '\r')
    [ -z "$val" ] && val="$default_val"
    case "$val" in
        /*) ;;
        *) val="$default_val" ;;
    esac
    case "$val" in
        *..*|*'"'*|*"'"*|*'$'*|*'`'*|*'|'*|*';'*|*'&'*|*'<'*|*'>'*|*'\'*) val="$default_val" ;;
    esac
    # 输出带换行：既支持 $( ) 取值（自动去尾换行），也支持逐行收集来源目录
    printf '%s\n' "$val"
}

set_conf_val() {
    # $1=key $2=value $3=file；仅允许白名单键和值，临时文件替换避免半写入。
    local key="$1" value="$2" file="$3" tmp
    case "$key" in
        master_switch|timed_cleaning|mt_cleaning|log_cleaning|apk_cleaning|module_residue_cleaning|blacklist_cleaning|deep_cleaning|engine_lists|screen_off_cleaning)
            case "$value" in true|false) ;; *) return 1 ;; esac
            ;;
        log_purge_size)
            case "$value" in 512K|1M|2M|5M|10M) ;; *) return 1 ;; esac
            ;;
        low_storage_percent)
            case "$value" in 0|5|10|15|20|30|40|50) ;; *) return 1 ;; esac
            ;;
        data_saver_mode|quarantine_enabled|charge_only_deep)
            case "$value" in true|false) ;; *) return 1 ;; esac
            ;;
        quarantine_days)
            case "$value" in 1|3|7|14|30) ;; *) return 1 ;; esac
            ;;
        min_battery_percent)
            case "$value" in 0|10|15|20|30|40|50) ;; *) return 1 ;; esac
            ;;
        max_temp_c)
            case "$value" in 0|38|40|42|45|48) ;; *) return 1 ;; esac
            ;;
        *) return 1 ;;
    esac
    tmp="$file.tmp.$$"
    awk -v key="$key" -v value="$value" '
        BEGIN { updated = 0 }
        $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
            if (!updated) { print key "=" value; updated = 1 }
            next
        }
        { print }
        END { if (!updated) print key "=" value }
    ' "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
    chmod 644 "$tmp" 2>/dev/null
    mv -f "$tmp" "$file"
}

set_config_cmd() {
    init_env
    local tmp key value changed=0
    [ "$#" -ge 3 ] || { echo '{"status":"error","message":"missing key/value"}'; return 2; }
    shift
    tmp="$MAIN_CONF.batch.$$"
    cp "$MAIN_CONF" "$tmp" 2>/dev/null || { echo '{"status":"error","message":"cannot stage config"}'; return 1; }
    while [ "$#" -ge 2 ]; do
        key="$1"
        value="$2"
        shift 2
        set_conf_val "$key" "$value" "$tmp" || {
            rm -f "$tmp"
            echo '{"status":"error","message":"invalid config key/value"}'
            return 2
        }
        changed=1
    done
    [ "$#" -eq 0 ] && [ "$changed" -eq 1 ] || {
        rm -f "$tmp"
        echo '{"status":"error","message":"invalid config arguments"}'
        return 2
    }
    chmod 644 "$tmp" 2>/dev/null
    mv -f "$tmp" "$MAIN_CONF" || {
        rm -f "$tmp"
        echo '{"status":"error","message":"config replace failed"}'
        return 1
    }
    sync_module_prop
    echo '{"status":"ok"}'
}

counter_get() {
    # $1=目录|文件，输出计数值（缺省 0）
    local v
    v=$(grep -E "^$1=" "$COUNTER_FILE" 2>/dev/null | tail -n1 | cut -d'=' -f2 | tr -d ' \r')
    case "$v" in ''|*[!0-9]*) v=0 ;; esac
    printf '%s' "$v"
}

counter_set() {
    local tmp="$COUNTER_FILE.tmp.$$"
    printf '目录=%d\n文件=%d\n' "$1" "$2" > "$tmp" || { rm -f "$tmp"; return 1; }
    chmod 644 "$tmp" 2>/dev/null
    mv -f "$tmp" "$COUNTER_FILE"
}

stats_field() {
    # $1=Stats.json 数字字段名 $2=默认值
    local v
    v=$(grep -o "\"$1\"[[:space:]]*:[[:space:]]*[0-9]*" "$STATS_JSON" 2>/dev/null | tail -n1 | tr -d ' ":' | sed "s/^$1//")
    case "$v" in ''|*[!0-9]*) v="$2" ;; esac
    printf '%s' "$v"
}

stats_has_field() {
    # 区分“字段缺失”和合法的 0。旧版 Stats.json 没有字节字段，升级时需要迁移。
    grep -q "\"$1\"[[:space:]]*:[[:space:]]*[0-9]" "$STATS_JSON" 2>/dev/null
}

cat_stats_total_bytes() {
    # CategoryStats.conf 每项为 类别=累计字节:累计条目；仅在旧 Stats 缺少字节字段时用于迁移。
    local total
    [ -f "$CAT_STATS" ] || { printf '0'; return 0; }
    total=$(awk -F'[=:]' '$2 ~ /^[0-9]+$/ { sum += $2 } END { printf "%.0f", sum + 0 }' "$CAT_STATS" 2>/dev/null)
    case "$total" in ''|*[!0-9]*) total=0 ;; esac
    printf '%s' "$total"
}

stats_time_field() {
    local v
    v=$(grep -o '"last_clean_time"[[:space:]]*:[[:space:]]*"[^"]*"' "$STATS_JSON" 2>/dev/null | tail -n1 | cut -d'"' -f4)
    [ -z "$v" ] && v="$1"
    printf '%s' "$v"
}

log_event() {
    # $1=日志文件 $2=行内容
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$2" >> "$1"
}

# 规则是否指向共享存储根目录本身，包括 /* 和 /.* 这类根级通配。
rule_is_storage_root_wide() {
    local base="${1%/}" root
    base="${base%\*}"
    base="${base%\.}"
    base="${base%/}"
    [ -z "$base" ] && return 0
    for root in /data/media/0 /storage/emulated/0 /sdcard; do
        [ "$base" = "$root" ] && return 0
    done
    return 1
}

# 把 /sdcard、/storage/emulated/0 前缀统一成物理路径 /data/media/0，结果放在 NORMALIZED_PATH。
normalize_storage_path() {
    case "$1" in
        /sdcard/*) NORMALIZED_PATH="/data/media/0/${1#/sdcard/}" ;;
        /sdcard) NORMALIZED_PATH="/data/media/0" ;;
        /storage/emulated/0/*) NORMALIZED_PATH="/data/media/0/${1#/storage/emulated/0/}" ;;
        /storage/emulated/0) NORMALIZED_PATH="/data/media/0" ;;
        *) NORMALIZED_PATH="$1" ;;
    esac
}

# 带通配符的规则（* 只匹配一级）与路径 $2 的关系。
# 规则匹配 $2 本身或它的上级目录时返回 0。
glob_rule_hits_path() {
    local rule="${1#/}" path="${2#/}" rc pc
    rule="${rule%/}"
    path="${path%/}"
    [ -n "$rule" ] && [ -n "$path" ] || return 1
    while :; do
        rc="${rule%%/*}"
        pc="${path%%/*}"
        # shellcheck disable=SC2254  # 规则里的 * 需要按通配符匹配
        case "$pc" in
            $rc) ;;
            *) return 1 ;;
        esac
        # 规则先比较完：它命中了该路径本身或它的上级目录
        [ "$rc" = "$rule" ] && return 0
        # 路径先比较完：规则只是通过通配符替换才落到该路径内部，不算命中
        [ "$pc" = "$path" ] && return 1
        rule="${rule#*/}"
        path="${path#*/}"
    done
}

# 白名单的路径型条目，每行一条：去掉通配符及其后的内容、行尾斜杠和空白，
# 统一成物理路径。只剩 / 的过宽条目丢弃。
load_whitelist_paths() {
    local raw entry normalized=""
    WHITELIST_PATHS=""
    [ -f "$WHITELIST" ] || return 0
    raw=$(tr -d '\r' < "$WHITELIST" 2>/dev/null |
        sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/\*.*$//' -e 's#/$##' |
        grep '^/[^/]')
    [ -n "$raw" ] || return 0
    while IFS= read -r entry || [ -n "$entry" ]; do
        normalize_storage_path "$entry"
        normalized="$normalized$NORMALIZED_PATH
"
    done <<EOF
$raw
EOF
    WHITELIST_PATHS="$normalized"
}

# 规则是否与白名单冲突：落在白名单路径之内、覆盖白名单路径的上级目录，
# 或者通配符能匹配到白名单路径。白名单写明这些路径永远不会被清理，而旧版 MT 与
# 黑名单组件不读取白名单，所以冲突规则在迁移阶段移除并写入日志。
# $1=已规范化的规则
rule_conflicts_whitelist() {
    local rule="$1" entry oldifs="$IFS"
    [ -n "$WHITELIST_PATHS" ] || return 1
    IFS='
'
    set -f
    for entry in $WHITELIST_PATHS; do
        case "$rule" in
            "$entry"|"$entry"/*) set +f; IFS="$oldifs"; return 0 ;;
        esac
        case "$entry" in
            "$rule"/*) set +f; IFS="$oldifs"; return 0 ;;
        esac
        case "$rule" in
            *\**) glob_rule_hits_path "$rule" "$entry" && { set +f; IFS="$oldifs"; return 0; } ;;
        esac
    done
    set +f
    IFS="$oldifs"
    return 1
}

mt_rule_is_protected() {
    # MT 名单由历史 MTClear 二进制按 glob 直接删除，不读取白名单；执行前拦截会命中
    # 共享存储根目录、系统媒体 .transforms 目录或过宽隐藏通配符的旧规则。
    case "$1" in
        ""|\#*) return 1 ;;
        /data/media/0|/data/media/0/|/data/media/0/\*|/data/media/0/\.\*|/data/media/0/\.transforms*|/data/media/0/Download/\.\*|/data/media/0/Pictures/\.\*)
            return 0 ;;
    esac
    return 1
}

mt_rule_is_user_data() {
    # v5.0.4 起默认 MT 名单不再包含用户数据目录；升级时从旧名单中移除这些条目。
    local rule="${1%/}"
    case "$rule" in
        /data/media/0/TWRP|/data/media/0/Recordings|/data/media/0/Alarms|/data/media/0/Ringtones|/data/media/0/Audiobooks|/data/media/0/Podcasts|/data/media/0/Subtitles|/data/media/0/backups|"/data/media/0/com.*")
            return 0 ;;
    esac
    return 1
}

mt_rule_remove_reason() {
    local rule="$1"
    RULE_REASON=""
    normalize_storage_path "$rule"
    rule="${NORMALIZED_PATH%/}"
    mt_rule_is_protected "$rule" && { RULE_REASON="受保护路径"; return 0; }
    mt_rule_is_user_data "$rule" && { RULE_REASON="用户数据目录"; return 0; }
    rule_conflicts_whitelist "$rule" && { RULE_REASON="白名单路径"; return 0; }
    return 1
}

# 黑名单由历史 TimingClear 二进制执行，命中即删且不读取白名单。
# 系统关键目录、共享存储根目录本身和白名单路径下的规则不再保留。
blacklist_rule_remove_reason() {
    local rule="$1" prefix rest top
    RULE_REASON=""
    case "$rule" in ''|\#*) return 1 ;; esac
    case "$rule" in /*) ;; *) return 1 ;; esac
    normalize_storage_path "$rule"
    rule="${NORMALIZED_PATH%/}"
    rule_is_storage_root_wide "$rule" && { RULE_REASON="共享存储根目录"; return 0; }
    # 根目录下以两个点开头的隐藏文件通配，范围过宽，界面也会拒绝保存这一条
    # 引号里的模式按字面比较：只匹配这两条规则本身，不会连带其它以点开头的路径。
    case "$rule" in
        '/data/media/0/..*'|'/data/media/0/.*') RULE_REASON="过宽的隐藏文件通配"; return 0 ;;
    esac
    case "$rule" in
        /system|/system/*|/vendor|/vendor/*|/product|/product/*|/odm|/odm/*|/oem|/oem/*|\
/apex|/apex/*|/metadata|/metadata/*|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|\
/data/adb|/data/adb/*|/data/system|/data/system/*|/data/misc|/data/misc/*|\
/data/app|/data/app/*|/data/dalvik-cache|/data/dalvik-cache/*)
            RULE_REASON="系统关键目录"
            return 0 ;;
    esac
    # 通配符位于前三段内的规则可能整体命中系统关键目录（命中目录本身或它的上级），逐个比较。
    # 只是通过通配符替换才落到目录内部的规则（如 /data/data/*/cache/*）保留，否则通用的缓存规则会失效。
    rest="${rule#/*/*/*/}"
    if [ "$rest" = "$rule" ]; then top="$rule"; else top="${rule%"$rest"}"; fi
    case "$top" in
        *\**)
            for prefix in /system /vendor /product /odm /oem /apex /metadata /proc /sys /dev \
                    /data/adb /data/system /data/misc /data/app /data/dalvik-cache; do
                glob_rule_hits_path "$rule" "$prefix" && { RULE_REASON="系统关键目录 $prefix"; return 0; }
            done
            ;;
        esac
    rule_conflicts_whitelist "$rule" && { RULE_REASON="白名单路径"; return 0; }
    return 1
}

# $1=名单文件 $2=判定函数 $3=日志标签。判定函数把原因写入 RULE_REASON，返回 0 表示移除该行。
# 只有确实移除了规则时才改写名单，其余规则和原有的换行保持不变。
sanitize_rule_file() {
    local file="$1" judge="$2" tag="$3" tmp line trimmed removed=0 kept=""
    [ -f "$file" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        # 兼容 Android mksh：不能在参数展开中使用 [[:space:]]
        trimmed=$(printf '%s' "$line" | tr -d '\r' | sed -e 's/^[ 	]*//' -e 's/[ 	]*$//')
        RULE_REASON=""
        if "$judge" "$trimmed"; then
            removed=1
            if [ -f "$CLEAR_LOG" ]; then
                log_event "$CLEAR_LOG" "[$tag] 已移除规则（${RULE_REASON:-受保护}）: $trimmed"
            fi
            continue
        fi
        kept="$kept$line
"
    done < "$file"
    [ "$removed" -eq 1 ] || return 0
    tmp="$file.sanitize.$$"
    printf '%s' "$kept" > "$tmp" || { rm -f "$tmp"; return 1; }
    chmod 644 "$tmp" 2>/dev/null
    mv -f "$tmp" "$file" || { rm -f "$tmp"; return 1; }
    return 0
}

sanitize_mt_list() {
    sanitize_rule_file "$MTLIST" mt_rule_remove_reason "MT清理"
}

sanitize_black_list() {
    sanitize_rule_file "$BLACKLIST" blacklist_rule_remove_reason "黑名单"
}

# 旧版默认白名单把微信、QQ、Telegram 的整个数据目录列为不清理，深度清理对这些应用就会失效。
# 聊天数据库现在由引擎直接保护，所以升级时移除这几条来自旧模板的条目；用户自己添加的条目不动。
migrate_whitelist_once() {
    local stamp="$CONFIG_DIR/.whitelist_migrate.stamp" line entry kept="" changed=0 tmp
    [ -f "$WHITELIST" ] || return 0
    [ -f "$stamp" ] && return 0
    while IFS= read -r line || [ -n "$line" ]; do
        entry=$(printf '%s' "$line" | tr -d ' \t\r')
        entry="${entry%/}"
        case "$entry" in
            /data/data/com.tencent.mm/MicroMsg|/data/data/com.tencent.mm/databases|/data/data/com.tencent.mm/shared_prefs|\
/data/data/com.tencent.mobileqq|/data/data/org.telegram.messenger|/data/data/com.whatsapp)
                log_event "$CLEAR_LOG" "[白名单] 已移除旧模板条目（聊天数据库由引擎直接保护）: $line"
                changed=1
                continue ;;
        esac
        kept="$kept$line
"
    done < "$WHITELIST"
    printf 'done\n' > "$stamp" 2>/dev/null
    [ "$changed" -eq 1 ] || return 0
    tmp="$WHITELIST.migrate.$$"
    printf '%s' "$kept" > "$tmp" || { rm -f "$tmp"; return 1; }
    chmod 644 "$tmp" 2>/dev/null
    mv -f "$tmp" "$WHITELIST" || rm -f "$tmp"
    load_whitelist_paths
    return 0
}

# 名单和白名单自上次迁移后都没有变化时跳过逐行比较，避免每条命令都做完整扫描。
sanitize_rule_lists() {
    local stamp="$CONFIG_DIR/.rule_sanitize.stamp" current
    current=$(stat -c '%n %Y %s' "$MTLIST" "$BLACKLIST" "$WHITELIST" 2>/dev/null | tr -d '\r')
    if [ -n "$current" ] && [ "$(cat "$stamp" 2>/dev/null | tr -d '\r')" = "$current" ]; then
        return 0
    fi
    sanitize_mt_list
    sanitize_black_list
    printf '%s\n' "$current" > "$stamp" 2>/dev/null
}

process_starttime() {
    # /proc/<pid>/stat 第 22 字段；comm 可能含空格和右括号，先剥离。
    sed 's/^.*) //' "/proc/${1:-$$}/stat" 2>/dev/null | awk '{print $20}'
}

write_clean_lock_owner() {
    local pid="$$" start tmp
    start=$(process_starttime "$pid")
    case "$start" in ''|*[!0-9]*) return 1 ;; esac
    tmp="$CLEAN_LOCK/owner.tmp.$$"
    printf '%s\n' "$pid" > "$tmp" || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$CLEAN_LOCK/pid" || { rm -f "$tmp"; return 1; }
    printf '%s\n' "$start" > "$tmp" || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$CLEAN_LOCK/starttime" || { rm -f "$tmp"; return 1; }
}

task_owner_alive() {
    local pid="$1" marker="$2" expected_start="${3:-}" cmd="" actual_start=""
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$pid" 2>/dev/null || return 1
    if [ -n "$expected_start" ]; then
        actual_start=$(process_starttime "$pid")
        # /proc 不可读时宁可保留锁，也不冒险误回收活锁。
        [ -n "$actual_start" ] || return 0
        [ "$actual_start" = "$expected_start" ] || return 1
    fi
    [ -r "/proc/$pid/cmdline" ] || return 0
    cmd=$(tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
    case "$cmd" in *"$SCRIPT_PATH"*"$marker"*) return 0 ;; *) return 1 ;; esac
}

reclaim_stale_task_lock() {
    # $1=锁目录 $2=进程命令行标记；用独立恢复锁串行化陈旧锁回收。
    local lock="$1" marker="$2" recovery="${1}.recover" owner current owner_start current_start stale_dir
    mkdir "$recovery" 2>/dev/null || return 1
    owner=$(cat "$lock/pid" 2>/dev/null | tr -d ' \r\n')
    owner_start=$(cat "$lock/starttime" 2>/dev/null | tr -d ' \r\n')
    case "$owner_start" in ''|*[!0-9]*) owner_start="" ;; esac
    case "$owner" in ''|*[!0-9]*) rmdir "$recovery" 2>/dev/null; return 1 ;; esac
    if task_owner_alive "$owner" "$marker" "$owner_start"; then
        rmdir "$recovery" 2>/dev/null
        return 1
    fi
    current=$(cat "$lock/pid" 2>/dev/null | tr -d ' \r\n')
    current_start=$(cat "$lock/starttime" 2>/dev/null | tr -d ' \r\n')
    if [ "$current" != "$owner" ] || { [ -n "$owner_start" ] && [ "$current_start" != "$owner_start" ]; }; then
        rmdir "$recovery" 2>/dev/null
        return 1
    fi
    stale_dir="$lock.stale.$$"
    if [ -e "$stale_dir" ] || ! mv "$lock" "$stale_dir" 2>/dev/null; then
        rmdir "$recovery" 2>/dev/null
        return 1
    fi
    rm -f "$stale_dir/pid" "$stale_dir/starttime" 2>/dev/null
    rmdir "$stale_dir" 2>/dev/null
    rmdir "$recovery" 2>/dev/null
    return 0
}

rotate_log_file() {
    # $1=日志路径 $2=最大字节数；仅保留一个轮转副本，限制长期增长。
    local file="$1" limit="$2" size
    [ -f "$file" ] || return 0
    size=$(wc -c < "$file" 2>/dev/null | tr -d ' ')
    case "$size" in ''|*[!0-9]*) return 0 ;; esac
    [ "$size" -gt "$limit" ] || return 0
    mv -f "$file" "$file.1" 2>/dev/null || return 1
    : > "$file"
    chmod 644 "$file" 2>/dev/null
}


# ---------------------------------------------------------------- 环境初始化

ensure_timing_conf() {
    # 旧版本只有每天时间；升级后补齐“执行方式 / 间隔”字段。
    if [ ! -f "$TIMING_CONF" ]; then
        cat > "$TIMING_CONF" <<'EOF_TIMING'
# AutoPurge Pro 定时清理配置 (Author: liancan)
# 【Set_Mode】执行方式：daily=每天固定时间，interval=按间隔执行
# 【Set_Interval】间隔数值；【Set_Interval_Unit】单位 minute/hour/day
#   分钟 10-1440，小时 1-720，天 1-30
# 每天时间：【Set_Time1】0-23，【Set_minute1】0-59，【Set_weekday1】1-7 或 *
# 可通过 WebUI 直接修改并立即生效，也可手动修改后执行 Timing_Settings.sh

Set_Mode=daily
Set_Interval=6
Set_Interval_Unit=hour

Set_Time1=0
Set_minute1=00
Set_weekday1=*

# 兼容旧版字段
Set_Time2=12
Set_minute2=00
Set_weekday2=*
EOF_TIMING
        chmod 644 "$TIMING_CONF" 2>/dev/null
        return 0
    fi
    if ! grep -qE "^[[:space:]]*Set_Mode[[:space:]]*=" "$TIMING_CONF" 2>/dev/null; then
        printf '\n# 执行方式：daily=每天固定时间；interval=按间隔\nSet_Mode=daily\n' >> "$TIMING_CONF"
    fi
    if ! grep -qE "^[[:space:]]*Set_Interval[[:space:]]*=" "$TIMING_CONF" 2>/dev/null; then
        printf 'Set_Interval=6\n' >> "$TIMING_CONF"
    fi
    if ! grep -qE "^[[:space:]]*Set_Interval_Unit[[:space:]]*=" "$TIMING_CONF" 2>/dev/null; then
        printf 'Set_Interval_Unit=hour\n' >> "$TIMING_CONF"
    fi
}

init_env() {
    local init_tmp
    mkdir -p "$LIST_DIR" "$TIMING_DIR" "$MODDIR/cron.d"

    # 缺失配置通过临时文件初始化，避免断电留下半截文件。
    if [ ! -f "$MAIN_CONF" ]; then
        init_tmp="$MAIN_CONF.init.$$"
        cat > "$init_tmp" <<'EOF_MAINCONF'
# AutoPurge Pro 全局配置文件
# 每一项写成“名称=值”，开关填 true 或 false。安装后可以在 WebUI 里修改。
# 以 # 开头的行是说明。

# 总开关。关闭后所有自动清理都不执行，手动清理不受影响。
master_switch=true

# 定时清理。按“自定义定时设置/定时设置.conf”里的时间执行。
timed_cleaning=true

# MT 名单清理。自动清理时处理 MT 名单；打开 MT 管理器时也会执行一次。
mt_cleaning=true

# 日志维护。Clear.log 超过下面设定的大小时清理。
log_cleaning=true

# 日志大小阈值，可选 512K / 1M / 2M / 5M / 10M
log_purge_size=2M

# 安装包清理。只处理 FilePaths.conf 中 download 指定的目录里两层以内的
# APK / XAPK / APKS / APKM 文件。
apk_cleaning=true

# 模块残留清理。只删除模块自身目录里的 .bak 和 .backup 文件。
module_residue_cleaning=true

# 黑名单清理。自动清理时处理黑名单。
blacklist_cleaning=true

# 深度清理。处理可以重新下载的应用缓存，例如网页缓存、广告缓存、插件和离线资源。
# 应用会在需要时重新下载。自动清理中每天最多执行一次。
deep_cleaning=true

# 用引擎执行黑名单和 MT 名单：每条规则先展开，逐条通过保护检查后再删除。
# 设为 false 则改用旧版程序，旧版程序直接按名单删除，不读取白名单。
engine_lists=true

# 熄屏自动清理。手机熄屏 10 分钟后执行一次，两次至少间隔 6 小时。
screen_off_cleaning=true

# 可用空间低于这个百分比时执行一次自动清理，两次至少间隔 1 小时。0 表示关闭。
low_storage_percent=10
EOF_MAINCONF
        chmod 644 "$init_tmp" 2>/dev/null
        mv -f "$init_tmp" "$MAIN_CONF" || rm -f "$init_tmp"
    fi
    if ! grep -qE "^[[:space:]]*master_switch[[:space:]]*=" "$MAIN_CONF" 2>/dev/null; then
        set_conf_val master_switch true "$MAIN_CONF" || echo "master_switch=true" >> "$MAIN_CONF"
    fi
    # 升级后补齐新增的开关；已有配置不覆盖。
    local new_key
    for new_key in deep_cleaning engine_lists screen_off_cleaning low_storage_percent; do
        if ! grep -qE "^[[:space:]]*$new_key[[:space:]]*=" "$MAIN_CONF" 2>/dev/null; then
            new_value=true
            [ "$new_key" = "low_storage_percent" ] && new_value=10
            set_conf_val "$new_key" "$new_value" "$MAIN_CONF" || echo "$new_key=$new_value" >> "$MAIN_CONF"
        fi
    done

    if [ ! -f "$COUNTER_FILE" ]; then
        init_tmp="$COUNTER_FILE.init.$$"
        printf "目录=0\n文件=0\n" > "$init_tmp" && mv -f "$init_tmp" "$COUNTER_FILE" || rm -f "$init_tmp"
    fi
    [ -f "$CLEAR_LOG" ] || : > "$CLEAR_LOG"
    [ -f "$HISTORY_LOG" ] || : > "$HISTORY_LOG"

    if [ ! -f "$FILE_PATHS_CONF" ]; then
        init_tmp="$FILE_PATHS_CONF.init.$$"
        cat > "$init_tmp" <<'EOF_PATHS'
storage_root=/storage/emulated/0
download=/storage/emulated/0/Download
bluetooth=/storage/emulated/0/Bluetooth
images=/storage/emulated/0/Pictures/AutoPurge
videos=/storage/emulated/0/Movies/AutoPurge
audio=/storage/emulated/0/Music/AutoPurge
apks=/storage/emulated/0/安装包/AutoPurge
modules=/storage/emulated/0/模块安装包/AutoPurge
EOF_PATHS
        chmod 600 "$init_tmp" 2>/dev/null
        mv -f "$init_tmp" "$FILE_PATHS_CONF" || rm -f "$init_tmp"
    fi

    ensure_timing_conf
    load_whitelist_paths
    sanitize_rule_lists
    migrate_whitelist_once

    if [ ! -f "$STATS_JSON" ]; then
        init_tmp="$STATS_JSON.init.$$"
        cat > "$init_tmp" <<'EOF_STATS'
{
  "total_files": 0,
  "total_dirs": 0,
  "total_runs": 0,
  "total_freed_kb": 0,
  "total_freed_bytes": 0,
  "observed_space_increase_kb": 0,
  "last_run_files": 0,
  "last_run_dirs": 0,
  "last_run_freed_kb": 0,
  "last_run_freed_bytes": 0,
  "last_run_space_delta_kb": 0,
  "space_metric": "engine_reported_bytes",
  "last_clean_time": "尚未执行"
}
EOF_STATS
        chmod 644 "$init_tmp" 2>/dev/null
        mv -f "$init_tmp" "$STATS_JSON" || rm -f "$init_tmp"
    fi
}

# ---------------------------------------------------------------- 引擎清理
# 引擎负责应用缓存、系统垃圾和深度规则库的扫描与删除，并按类别汇报实际释放的字节数。
# 统计不再依赖 df 差值：那个数值会把其它应用的活动也算进来。

engine_tiers() {
    # 一键清理处理到哪一档。$1=auto 表示定时任务：深度清理每天最多自动执行一次，
    # 否则应用就要反复重新下载被清掉的资源。手动清理不受这个限制。
    local deep today last
    deep=$(get_conf_val deep_cleaning "$MAIN_CONF" "true")
    [ "$deep" = "true" ] || { printf 'basic'; return 0; }
    if [ "${1:-}" = "auto" ]; then
        today=$(date '+%Y-%m-%d')
        last=$(cat "$CONFIG_DIR/Last_deep_run" 2>/dev/null | tr -d ' \r\n')
        [ "$last" = "$today" ] && { printf 'basic'; return 0; }
    fi
    printf 'basic,deep'
}

json_num() {
    # $1=JSON 文本 $2=数值字段名：取最后一次出现的值，没有则输出 0
    local v
    v=$(printf '%s' "$1" | tr '\n' ' ' | sed -n "s/.*\"$2\":\([0-9][0-9]*\).*/\1/p" | tail -n1)
    case "$v" in ''|*[!0-9]*) v=0 ;; esac
    printf '%s' "$v"
}

cat_stat_add() {
    # $1=类别 $2=字节 $3=条目数：按类别累计，文件格式 类别=字节:条目
    local tmp="$CAT_STATS.tmp.$$"
    awk -v c="$1" -v b="$2" -v n="$3" -F= '
        BEGIN { found = 0 }
        NF >= 2 && $1 == c {
            split($2, a, ":")
            if (a[1] !~ /^[0-9]+$/) a[1] = 0
            if (a[2] !~ /^[0-9]+$/) a[2] = 0
            printf "%s=%d:%d\n", $1, a[1] + b, a[2] + n
            found = 1
            next
        }
        NF >= 2 { print }
        END { if (!found) printf "%s=%d:%d\n", c, b, n }
    ' "$CAT_STATS" > "$tmp" 2>/dev/null || : > "$tmp"
    chmod 644 "$tmp" 2>/dev/null
    mv -f "$tmp" "$CAT_STATS"
}

cat_stats_apply() {
    # $1=引擎输出的 JSON 摘要 $2=日志标签：把各类别的结果写入累计统计和 Clear.log
    local json="$1" tag="$2" entry cat bytes count failed
    printf '%s' "$json" | grep -o '{"category":"[^"]*","label":"[^"]*","size":[0-9]*,"count":[0-9]*,"failed":[0-9]*}' |
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        cat=$(printf '%s' "$entry" | sed -n 's/.*"category":"\([^"]*\)".*/\1/p')
        bytes=$(json_num "$entry" size)
        count=$(json_num "$entry" count)
        failed=$(json_num "$entry" failed)
        [ "$count" -gt 0 ] || continue
        cat_stat_add "$cat" "$bytes" "$count"
        log_event "$CLEAR_LOG" "[$tag] ${cat}: ${count} 项, ${bytes} 字节, 失败 ${failed}"
    done
}

cat_stats_json() {
    # 把按类别的累计统计输出成 JSON 对象
    local first=1 line cat bytes
    printf '{'
    [ -f "$CAT_STATS" ] || : > "$CAT_STATS"
    cat "$CAT_STATS" 2>/dev/null | while IFS= read -r line; do
        case "$line" in ''|*[!a-z_=0-9:]*) continue ;; esac
        cat=${line%%=*}
        bytes=${line#*=}
        bytes=${bytes%%:*}
        case "$cat" in ''|*[!a-z_]*) continue ;; esac
        case "$bytes" in ''|*[!0-9]*) continue ;; esac
        [ "$first" -eq 1 ] || printf ','
        first=0
        printf '"%s":%s' "$cat" "$bytes"
    done < "$CAT_STATS" 2>/dev/null
    printf '}'
}

engine_runclean() {
    # $1=apply 时真正清理，否则只统计可清理的大小；$2=auto 表示来自定时任务。
    local flag="" tiers rc ds_flag="" ds_sw charge_sw bat_status
    [ "$1" = "apply" ] && flag="--apply"
    if [ ! -x "$ENGINE" ]; then
        echo '{"ok":false,"error":"engine_missing"}'
        return 1
    fi
    tiers=$(engine_tiers "${2:-}")
    ds_sw=$(get_conf_val "data_saver_mode" "$MAIN_CONF" "false")
    [ "$ds_sw" = "true" ] && ds_flag="--data-saver"
    if [ "${2:-}" = "auto" ] && [ "$tiers" = "basic,deep" ]; then
        charge_sw=$(get_conf_val "charge_only_deep" "$MAIN_CONF" "false")
        if [ "$charge_sw" = "true" ] && [ -r /sys/class/power_supply/battery/status ]; then
            bat_status=$(cat /sys/class/power_supply/battery/status 2>/dev/null | tr -d ' \r\n')
            case "$bat_status" in
                Charging|Full) ;;
                *) tiers="basic" ;;
            esac
        fi
    fi
    "$ENGINE" runclean $flag $ds_flag --tier "$tiers" --deep-rules "$DEEP_RULES" \
        --rules "$MODDIR/engine/rules/system_paths.conf" --whitelist "$WHITELIST"
    rc=$?
    if [ "$1" = "apply" ] && [ $rc -eq 0 ] && [ "$tiers" = "basic,deep" ]; then
        date '+%Y-%m-%d' > "$CONFIG_DIR/Last_deep_run" 2>/dev/null
    fi
    return $rc
}

engine_lists() {
    # $1=apply|dry $2=blacklist|mtlist：用引擎预演或执行一份用户名单
    local flag="" list category
    [ "$1" = "apply" ] && flag="--apply"
    if [ "$2" = "mtlist" ]; then list="$MTLIST"; category="mtlist"; else list="$BLACKLIST"; category="blacklist"; fi
    if [ ! -f "$list" ] || [ ! -x "$ENGINE" ]; then
        echo "{\"ok\":true,\"dry_run\":true,\"total_size\":0,\"freed_size\":0,\"removed\":0,\"failed\":0,\"blocked\":0,\"categories\":[]}"
        return 0
    fi
    "$ENGINE" lists --list "$list" --category "$category" $flag --whitelist "$WHITELIST" --limit 200
}

sync_module_status() {
    # 管理器里显示的模块说明：KernelSU 用官方的配置项覆盖说明，不再改写 module.prop 文件。
    local master dirs files last_time status_tag desc ksud
    master=$(get_conf_val "master_switch" "$MAIN_CONF" "true")
    dirs=$(counter_get "目录")
    files=$(counter_get "文件")
    last_time=$(stats_time_field "等待首次清理")
    case "$last_time" in
        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*|等待首次清理|尚未执行|已重置) ;;
        *) last_time="等待首次清理" ;;
    esac
    last_time=$(printf '%s' "$last_time" | tr -d '\r\n\\')
    status_tag="🟢运行中"
    [ "$master" = "false" ] && status_tag="⏸️已暂停"
    desc="[$status_tag] 累计清理: ${files}个文件 / ${dirs}个目录 | 上次清理: ${last_time} | 作者: liancan"
    ksud=/data/adb/ksu/bin/ksud
    if [ -x "$ksud" ] && KSU_MODULE=Clear_Rubbish "$ksud" module config list >/dev/null 2>&1; then
        KSU_MODULE=Clear_Rubbish "$ksud" module config set override.description "$desc" >/dev/null 2>&1
        return 0
    fi
    # 不是 KernelSU 时沿用旧办法：通过 ENVIRON 传递避免 awk -v 解释转义序列
    local prop="$MODDIR/module.prop"
    [ -f "$prop" ] || return 0
    AP_DESC="$desc" awk '
        BEGIN { d = ENVIRON["AP_DESC"] }
        /^description=/ { if (!done) print "description=" d; done = 1; next }
        { print }
        END { if (!done) print "description=" d }
    ' "$prop" > "$prop.tmp.$$" 2>/dev/null && mv -f "$prop.tmp.$$" "$prop" || rm -f "$prop.tmp.$$"
}

# 兼容旧名字
sync_module_prop() { sync_module_status; }


# ---------------------------------------------------------------- 清理 helpers

clean_apk_packages() {
    local sw now_str p download_path storage_root
    sw=$(get_conf_val "apk_cleaning" "$MAIN_CONF" "false")
    [ "$sw" = "true" ] || return 0

    # 仅清理用户明确配置的下载目录；不扫描其他应用私有缓存/数据目录。
    storage_root=$(get_path_val storage_root "/storage/emulated/0")
    [ -d "$storage_root" ] || storage_root="/sdcard"
    if is_protected_system_path "$storage_root"; then
        log_event "$CLEAR_LOG" "[APK清理] 跳过受保护的存储根目录: $storage_root"
        return 0
    fi
    download_path=$(get_path_val download "$storage_root/Download")
    if ! path_is_child_of "$download_path" "$storage_root" || path_has_symlink_component "$download_path" "$storage_root"; then
        log_event "$CLEAR_LOG" "[APK清理] 跳过不在存储根目录内的下载路径: $download_path"
        return 0
    fi
    [ -d "$download_path" ] || return 0
    [ ! -L "$download_path" ] || {
        log_event "$CLEAR_LOG" "[APK清理] 跳过符号链接目录: $download_path"
        return 0
    }

    now_str=$(date '+%Y-%m-%d %H:%M:%S')
    find "$download_path" -maxdepth 2 -type f \( -iname "*.apk" -o -iname "*.xapk" -o -iname "*.apks" -o -iname "*.apkm" \) -print 2>/dev/null |
    while IFS= read -r apk; do
        [ -f "$apk" ] && [ ! -L "$apk" ] || continue
        case "$apk" in "$download_path"/*) ;; *) continue ;; esac
        path_has_symlink_component "$apk" "$storage_root" && continue
        if rule_conflicts_whitelist "$apk"; then
            printf '%s %s\n' "$now_str" "[APK清理] 跳过白名单路径: $apk" >> "$CLEAR_LOG"
            continue
        fi
        if rm -f "$apk" 2>/dev/null; then
            printf '%s %s\n' "$now_str" "[APK清理] 删除安装包: $apk" >> "$CLEAR_LOG"
            printf '%s | APK清理 | %s\n' "$now_str" "$apk" >> "$HISTORY_LOG"
        fi
    done
}


clean_module_residues() {
    local sw now_str stale
    sw=$(get_conf_val "module_residue_cleaning" "$MAIN_CONF" "false")
    [ "$sw" = "true" ] || return 0

    # 安全边界：只处理当前 AutoPurge-Pro 模块自身目录。
    # 不扫描其他模块目录，也不触碰 modules_update / service.d / post-fs-data.d。
    [ -n "$MODDIR" ] && [ -d "$MODDIR" ] && [ ! -L "$MODDIR" ] || {
        log_event "$CLEAR_LOG" "[模块残留] 跳过：模块目录无效或为符号链接"
        return 0
    }

    now_str=$(date '+%Y-%m-%d %H:%M:%S')
    find "$MODDIR" -type f \( -name "*.bak" -o -name "*.backup" \) -print 2>/dev/null |
    while IFS= read -r stale; do
        [ -f "$stale" ] && [ ! -L "$stale" ] || continue
        case "$stale" in
            "$MODDIR"/*) ;;
            *) continue ;;
        esac
        if rm -f "$stale" 2>/dev/null; then
            printf '%s %s\n' "$now_str" "[模块残留] 删除本模块备份文件: $stale" >> "$CLEAR_LOG"
            printf '%s | 模块残留 | %s\n' "$now_str" "$stale" >> "$HISTORY_LOG"
        fi
    done
}

log_mt_output() {
    # 解析 MTClear 输出中 "已清理:" 的行并写入日志；$2=是否同时写 CLEAR_LOG
    local mt_out="$1" with_clear="$2" now_str cleaned_path
    [ -n "$mt_out" ] || return 0
    now_str=$(date '+%Y-%m-%d %H:%M:%S')
    printf '%s\n' "$mt_out" | while IFS= read -r line; do
        case "$line" in
            *"已清理:"*)
                cleaned_path=$(printf '%s' "$line" | sed 's/.*已清理:[[:space:]]*//')
                if [ "$with_clear" = "1" ]; then
                    printf '%s [MT清理] 删除路径: %s\n' "$now_str" "$cleaned_path" >> "$CLEAR_LOG"
                fi
                printf '%s | MT清理 | %s\n' "$now_str" "$cleaned_path" >> "$HISTORY_LOG"
                ;;
        esac
    done
}

# ---------------------------------------------------------------- 清理主流程

acquire_clean_lock() {
    local owner stale_dir
    if mkdir "$CLEAN_LOCK" 2>/dev/null; then
        write_clean_lock_owner || {
            rm -f "$CLEAN_LOCK/pid" "$CLEAN_LOCK/starttime" "$CLEAN_LOCK/owner.tmp.$$" 2>/dev/null
            rmdir "$CLEAN_LOCK" 2>/dev/null
            return 1
        }
        return 0
    fi

    owner=$(cat "$CLEAN_LOCK/pid" 2>/dev/null | tr -d ' \r\n')
    # 空锁目录可能正处于初始化窗口；必须保守拒绝回收。
    case "$owner" in ''|*[!0-9]*) return 1 ;; esac
    if reclaim_stale_task_lock "$CLEAN_LOCK" ""; then
        if mkdir "$CLEAN_LOCK" 2>/dev/null; then
            write_clean_lock_owner || {
                rm -f "$CLEAN_LOCK/pid" "$CLEAN_LOCK/starttime" "$CLEAN_LOCK/owner.tmp.$$" 2>/dev/null
                rmdir "$CLEAN_LOCK" 2>/dev/null
                return 1
            }
            return 0
        fi
    fi
    return 1
}

release_clean_lock() {
    local owner owner_start current_start
    owner=$(cat "$CLEAN_LOCK/pid" 2>/dev/null | tr -d ' \r\n')
    [ "$owner" = "$$" ] || return 0
    owner_start=$(cat "$CLEAN_LOCK/starttime" 2>/dev/null | tr -d ' \r\n')
    current_start=$(process_starttime "$$")
    # 只释放本进程创建的锁，避免异常竞争时误删其他任务的锁。
    [ -n "$owner_start" ] && [ "$owner_start" = "$current_start" ] || return 0
    rm -f "$CLEAN_LOCK/pid" "$CLEAN_LOCK/starttime" 2>/dev/null
    rmdir "$CLEAN_LOCK" 2>/dev/null
}

do_cleanup() {
    local mode="${1:-all}"

    # 直接执行 clean（如开机/定时入口）时也确保旧 MT 规则和黑名单规则先被过滤。
    load_whitelist_paths
    sanitize_rule_lists

    if [ "$mode" = "auto" ]; then
        local master
        master=$(get_conf_val "master_switch" "$MAIN_CONF" "true")
        if [ "$master" = "false" ]; then
            echo "模块总开关已关闭，跳过本次自动清理"
            return 0
        fi
    fi

    local blacklist_sw mt_sw log_sw q_days
    blacklist_sw=$(get_conf_val "blacklist_cleaning" "$MAIN_CONF" "true")
    mt_sw=$(get_conf_val "mt_cleaning" "$MAIN_CONF" "true")
    log_sw=$(get_conf_val "log_cleaning" "$MAIN_CONF" "true")
    q_days=$(get_conf_val "quarantine_days" "$MAIN_CONF" "3")
    case "$q_days" in ''|*[!0-9]*) q_days=3 ;; esac

    local before_dirs before_files before_avail
    before_dirs=$(counter_get "目录")
    before_files=$(counter_get "文件")
    before_avail=$(df -Pk /data 2>/dev/null | awk 'NR==2{print $4}')
    case "$before_avail" in ''|*[!0-9]*) before_avail=0 ;; esac

    local result
    RUN_FREED_BYTES=0
    RUN_REMOVED=0
    RUN_REMOVED_DIRS=0

    chmod 755 "$ENGINE" "$MODDIR/bin/MTClear" 2>/dev/null

    if [ "$mode" = "mt" ]; then
        result=$(engine_lists apply mtlist) && engine_accumulate "$result" "MT名单"
    else
        # v5.3.0：黑名单与 MT 名单全部由原生引擎逐条过保护规则后执行
        if [ "$blacklist_sw" = "true" ]; then
            result=$(engine_lists apply blacklist) && engine_accumulate "$result" "黑名单"
        fi
        if [ "$mode" = "manual" ] || [ "$mt_sw" = "true" ]; then
            result=$(engine_lists apply mtlist) && engine_accumulate "$result" "MT名单"
        fi
        # 应用缓存、系统垃圾和深度规则库由引擎一并处理
        if [ "$mode" = "auto" ]; then
            result=$(engine_runclean apply auto) && engine_accumulate "$result" "引擎清理"
        else
            result=$(engine_runclean apply) && engine_accumulate "$result" "引擎清理"
        fi
        [ ! -L "$CLEAN_SUMMARY" ] && printf '%s\n' "$result" > "$CLEAN_SUMMARY" 2>/dev/null
    fi

    # 自动清理过期隔离区条目
    if [ -x "$ENGINE" ] && [ -d "$QUARANTINE_DIR" ]; then
        "$ENGINE" quarantine purge --dir "$QUARANTINE_DIR" --days "$q_days" >/dev/null 2>&1
    fi

    # 原生安全日志轮转（替代旧版 578 KB LogClear）
    if [ "$log_sw" = "true" ] && [ -x "$ENGINE" ]; then
        local log_mb
        log_mb=$(get_conf_val "log_purge_size" "$MAIN_CONF" "5MB" | tr -dc '0-9')
        case "$log_mb" in ''|0) log_mb=5 ;; esac
        "$ENGINE" rotate-log "$CLEAR_LOG" --max-mb "$log_mb" >/dev/null 2>&1
        "$ENGINE" rotate-log "$HISTORY_LOG" --max-mb "$log_mb" >/dev/null 2>&1
    fi

    # 记录空间趋势快照（供首页 7/30 天折线图使用）
    record_trend_snapshot

    clean_apk_packages
    clean_module_residues

    # 把本轮 Clear.log 新增的删除记录同步到历史明细
    local before_lines after_lines
    before_lines="${RUN_BEFORE_LINES:-0}"
    after_lines=$(wc -l < "$CLEAR_LOG" 2>/dev/null | tr -d ' ')
    case "$after_lines" in ''|*[!0-9]*) after_lines=0 ;; esac
    if [ "$after_lines" -gt "$before_lines" ]; then
        local diff_lines=$((after_lines - before_lines))
        tail -n "$diff_lines" "$CLEAR_LOG" 2>/dev/null | while IFS= read -r logline; do
            case "$logline" in
                *"删除文件"*|*"删除目录"*)
                    local ts action_type target_p
                    ts=$(printf '%s' "$logline" | awk '{print $1, $2}')
                    action_type="删除文件"
                    case "$logline" in *"删除目录"*) action_type="删除目录" ;; esac
                    target_p=$(printf '%s' "$logline" | sed -E 's/^[0-9-]+ [0-9:]+ 删除(文件|目录):?[[:space:]]*//')
                    printf '%s | %s | %s\n' "$ts" "$action_type" "$target_p" >> "$HISTORY_LOG"
                    ;;
            esac
        done
    fi

    local now_str
    now_str=$(date '+%Y-%m-%d %H:%M:%S')
    update_stats_from_run "$before_dirs" "$before_files" "$before_avail" "$now_str"
    chmod 644 "$HISTORY_LOG" "$COUNTER_FILE" "$CLEAR_LOG" 2>/dev/null
    # 清理完成并同步历史明细后再轮转，避免影响本轮日志差量解析；按 log_purge_size 配置决定阈值。
    local log_limit_bytes=5242880
    case "$(get_conf_val "log_purge_size" "$MAIN_CONF" "5MB" | tr '[:lower:]' '[:upper:]')" in
        512K|512KB) log_limit_bytes=524288 ;;
        1M|1MB)     log_limit_bytes=1048576 ;;
        2M|2MB)     log_limit_bytes=2097152 ;;
        5M|5MB)     log_limit_bytes=5242880 ;;
        10M|10MB)   log_limit_bytes=10485760 ;;
    esac
    rotate_log_file "$CLEAR_LOG" "$log_limit_bytes"
    rotate_log_file "$HISTORY_LOG" "$log_limit_bytes"
    sync_module_status
    printf '{"status":"ok","run_files":%s,"run_dirs":%s,"freed_bytes":%s,"freed_kb":%s,"time":"%s"}\n' "$RUN_RESULT_FILES" "$RUN_RESULT_DIRS" "$RUN_FREED_BYTES" "$RUN_RESULT_FREED_KB" "$now_str"
}

run_cleanup() {
    if ! acquire_clean_lock; then
        echo '{"status":"already_running"}'
        return 0
    fi
    trap 'release_clean_lock' EXIT
    trap 'release_clean_lock; exit 130' HUP INT TERM
    # 记录清理前的日志行数，供历史明细同步使用
    RUN_BEFORE_LINES=$(wc -l < "$CLEAR_LOG" 2>/dev/null | tr -d ' ')
    case "$RUN_BEFORE_LINES" in ''|*[!0-9]*) RUN_BEFORE_LINES=0 ;; esac
    do_cleanup "${1:-all}"
    local rc=$?
    release_clean_lock
    trap - EXIT HUP INT TERM
    return $rc
}

# 把引擎的一次结果计入本轮统计：$1=JSON $2=日志标签
engine_accumulate() {
    [ -n "$1" ] || return 0
    case "$1" in *'"dry_run":true'*) return 0 ;; esac
    cat_stats_apply "$1" "$2"
    local freed_size total_bytes freed
    freed_size=$(json_num "$1" freed_size)
    total_bytes=$(json_num "$1" total_bytes)
    freed=$(json_num "$1" freed_bytes)
    if ! printf '%s' "$1" | grep -q '"freed_bytes"[[:space:]]*:[[:space:]]*[0-9]'; then
        # 兼容尚未升级的引擎：名单摘要用 freed_size，一键清理摘要用 total_bytes。
        if printf '%s' "$1" | grep -q '"total_bytes"[[:space:]]*:[[:space:]]*[0-9]'; then
            freed="$total_bytes"
        else
            freed="$freed_size"
        fi
    fi
    RUN_FREED_BYTES=$(sum_uint "$RUN_FREED_BYTES" "$freed")
    RUN_REMOVED=$((RUN_REMOVED + $(json_num "$1" removed)))
    RUN_REMOVED_DIRS=$((RUN_REMOVED_DIRS + $(json_num "$1" removed_dirs)))
    return 0
}

# 把一轮引擎清理的增量写入累计统计。调用方负责持锁，并先把结果计入 RUN_*。
# $1=清理前目录累计 $2=清理前文件累计 $3=清理前可用 KB $4=完成时间
update_stats_from_run() {
    local before_dirs="$1" before_files="$2" before_avail="$3" now_str="$4"
    local mid_dirs mid_files after_dirs after_files run_dirs run_files
    # 每个 Counter 字段独立校验；缺失、非数字或损坏时回退对应清理前值。
    if [ -s "$COUNTER_FILE" ] && grep -Eq '^目录=[0-9]+[[:space:]]*$' "$COUNTER_FILE" 2>/dev/null; then
        mid_dirs=$(counter_get "目录")
    else
        mid_dirs="$before_dirs"
    fi
    if [ -s "$COUNTER_FILE" ] && grep -Eq '^文件=[0-9]+[[:space:]]*$' "$COUNTER_FILE" 2>/dev/null; then
        mid_files=$(counter_get "文件")
    else
        mid_files="$before_files"
    fi
    after_dirs=$((mid_dirs + RUN_REMOVED_DIRS))
    after_files=$((mid_files + RUN_REMOVED))
    if [ "$RUN_REMOVED_DIRS" -gt 0 ] || [ "$RUN_REMOVED" -gt 0 ]; then
        counter_set "$after_dirs" "$after_files"
    fi
    run_dirs=$((after_dirs - before_dirs))
    run_files=$((after_files - before_files))
    [ "$run_dirs" -lt 0 ] && run_dirs=0
    [ "$run_files" -lt 0 ] && run_files=0
    RUN_RESULT_DIRS="$run_dirs"
    RUN_RESULT_FILES="$run_files"

    local after_avail freed_kb
    after_avail=$(df -Pk /data 2>/dev/null | awk 'NR==2{print $4}')
    case "$after_avail" in ''|*[!0-9]*) after_avail="$before_avail" ;; esac
    # df 只用于观察空间趋势，不归因、不计入实际释放量。
    freed_kb=$((after_avail - before_avail))
    [ "$freed_kb" -lt 0 ] && freed_kb=0
    RUN_RESULT_FREED_KB="$freed_kb"

    local prev_runs prev_freed prev_bytes total_runs total_freed_kb total_bytes
    prev_runs=$(stats_field "total_runs" 0)
    prev_freed=$(stats_field "total_freed_kb" 0)
    if stats_has_field "total_freed_bytes" && ! stats_field_is_negative "total_freed_bytes"; then
        prev_bytes=$(stats_field "total_freed_bytes" 0)
    else
        # 旧版文件缺少字节字段，或旧版 mksh 32 位算术曾溢出为负数时，从类别累计恢复真实历史。
        prev_bytes=$(cat_stats_total_bytes)
    fi
    total_runs=$((prev_runs + 1))
    total_freed_kb=$(sum_uint "$prev_freed" "$freed_kb")
    total_bytes=$(sum_uint "$prev_bytes" "$RUN_FREED_BYTES")

    local stats_tmp="$STATS_JSON.tmp.$$"
    cat > "$stats_tmp" <<EOF_STATS2
{
  "total_files": $after_files,
  "total_dirs": $after_dirs,
  "total_runs": $total_runs,
  "total_freed_kb": $total_freed_kb,
  "total_freed_bytes": $total_bytes,
  "observed_space_increase_kb": $total_freed_kb,
  "last_run_files": $run_files,
  "last_run_dirs": $run_dirs,
  "last_run_freed_kb": $freed_kb,
  "last_run_freed_bytes": $RUN_FREED_BYTES,
  "last_run_space_delta_kb": $freed_kb,
  "space_metric": "engine_reported_bytes",
  "last_clean_time": "$now_str"
}
EOF_STATS2
    if [ -s "$stats_tmp" ]; then
        chmod 644 "$stats_tmp" 2>/dev/null
        mv -f "$stats_tmp" "$STATS_JSON" || rm -f "$stats_tmp"
    else
        rm -f "$stats_tmp"
    fi
}

# 重新应用定时设置（WebUI 保存定时后调用）：执行模块目录里的调度脚本。
apply_schedule_cmd() {
    local out rc
    out=$(AUTOPURGE_MODDIR="$MODDIR" /system/bin/sh "$MODDIR/bin/Timing_Settings.sh" 2>&1)
    rc=$?
    if [ $rc -eq 0 ]; then
        printf '{"status":"ok","message":"%s"}\n' "$(json_escape "$(printf '%s' "$out" | tail -n1)")"
    else
        printf '{"status":"error","message":"%s"}\n' "$(json_escape "$(printf '%s' "$out" | tail -n1)")"
    fi
    return $rc
}

# MT 管理器进入前台时由 MTClear 入口调用：用引擎执行 MT 名单。
mt_list_engine() {
    local result before_dirs before_files before_avail now_str
    init_env
    if ! acquire_clean_lock; then
        echo '{"ok":false,"error":"already_running"}'
        return 0
    fi
    trap 'release_clean_lock' EXIT
    trap 'release_clean_lock; exit 130' HUP INT TERM
    before_dirs=$(counter_get "目录")
    before_files=$(counter_get "文件")
    before_avail=$(df -Pk /data 2>/dev/null | awk 'NR==2{print $4}')
    case "$before_avail" in ''|*[!0-9]*) before_avail=0 ;; esac
    RUN_FREED_BYTES=0
    RUN_REMOVED=0
    RUN_REMOVED_DIRS=0
    result=$(engine_lists apply mtlist)
    printf '%s\n' "$result"
    case "$result" in
        *'"ok":true'*'"dry_run":false'*)
            engine_accumulate "$result" "MT名单"
            now_str=$(date '+%Y-%m-%d %H:%M:%S')
            update_stats_from_run "$before_dirs" "$before_files" "$before_avail" "$now_str"
            sync_module_status
            ;;
    esac
    release_clean_lock
    trap - EXIT HUP INT TERM
    return 0
}

# 一键清理的预览（WebUI 使用）：只统计各类别可清理的大小，不删除任何东西。
run_clean_cmd() {
    init_env
    if ! acquire_clean_lock; then
        echo '{"ok":false,"error":"already_running"}'
        return 0
    fi
    trap 'release_clean_lock' EXIT
    trap 'release_clean_lock; exit 130' HUP INT TERM
    local rc
    engine_runclean dry
    rc=$?
    release_clean_lock
    trap - EXIT HUP INT TERM
    return $rc
}


# ---------------------------------------------------------------- 服务编排

wait_daemon() {
    # $1=程序路径。MainControl 也会按配置拉起 SmartClear 和 LogClear；
    # 先等它最多 3 秒，避免两边同时启动而出现两个相同的进程。
    local n=0
    while [ "$n" -lt 3 ] && ! pgrep -f "$1" >/dev/null 2>&1; do
        sleep 1
        n=$((n + 1))
    done
    pgrep -f "$1" >/dev/null 2>&1
}

apply_services() {
    init_env
    local master timed screenoff lowpct
    master=$(get_conf_val "master_switch" "$MAIN_CONF" "true")
    timed=$(get_conf_val "timed_cleaning" "$MAIN_CONF" "true")
    screenoff=$(get_conf_val "screen_off_cleaning" "$MAIN_CONF" "true")
    lowpct=$(get_conf_val "low_storage_percent" "$MAIN_CONF" "10")
    case "$lowpct" in ''|*[!0-9]*) lowpct=0 ;; esac

    if [ "$master" = "false" ]; then
        AUTOPURGE_MODDIR="$MODDIR" AUTOPURGE_CONFIG_DIR="$CONFIG_DIR" /system/bin/sh "$MODDIR/bin/auto_trigger.sh" stop >/dev/null 2>&1
        AUTOPURGE_MODDIR="$MODDIR" AUTOPURGE_CONFIG_DIR="$CONFIG_DIR" /system/bin/sh "$MODDIR/bin/Timing_Settings.sh" stop >/dev/null 2>&1
    else
        if [ "$timed" = "true" ]; then
            AUTOPURGE_MODDIR="$MODDIR" AUTOPURGE_CONFIG_DIR="$CONFIG_DIR" /system/bin/sh "$MODDIR/bin/Timing_Settings.sh" >/dev/null 2>&1
        else
            AUTOPURGE_MODDIR="$MODDIR" AUTOPURGE_CONFIG_DIR="$CONFIG_DIR" /system/bin/sh "$MODDIR/bin/Timing_Settings.sh" stop >/dev/null 2>&1
        fi
        # 熄屏清理或低空间清理任一开启即启动轻量守护进程（两者解耦）
        if { [ "$screenoff" != "false" ] || [ "$lowpct" -gt 0 ]; } && [ -f "$MODDIR/bin/auto_trigger.sh" ]; then
            if ! AUTOPURGE_MODDIR="$MODDIR" AUTOPURGE_CONFIG_DIR="$CONFIG_DIR" /system/bin/sh "$MODDIR/bin/auto_trigger.sh" status 2>/dev/null | grep -q '^{"running":true,'; then
                (trap '' HUP; AUTOPURGE_MODDIR="$MODDIR" AUTOPURGE_CONFIG_DIR="$CONFIG_DIR" exec /system/bin/sh "$MODDIR/bin/auto_trigger.sh" run </dev/null >/dev/null 2>&1) &
            fi
        else
            AUTOPURGE_MODDIR="$MODDIR" AUTOPURGE_CONFIG_DIR="$CONFIG_DIR" /system/bin/sh "$MODDIR/bin/auto_trigger.sh" stop >/dev/null 2>&1
        fi
    fi
    sync_module_status
    echo '{"status":"ok"}'
}

# ---------------------------------------------------------------- 状态查询

# 一次扫描完成三个守护进程检测，避免多次 pgrep 全表扫描拖慢状态读取。
daemons_scan() {
    DAEMON_MAIN=false
    DAEMON_SMART=false
    DAEMON_LOG=false
    local pids="" p cmd
    if command -v pgrep >/dev/null 2>&1; then
        pids=$(pgrep -f "$MODDIR/bin/" 2>/dev/null)
        for p in $pids; do
            [ -r "/proc/$p/cmdline" ] || continue
            cmd=$(tr '\000' ' ' < "/proc/$p/cmdline" 2>/dev/null)
            case "$cmd" in
                *"$MODDIR/bin/MainControl"*) DAEMON_MAIN=true ;;
                *"$MODDIR/bin/SmartClear"*) DAEMON_SMART=true ;;
                *"$MODDIR/bin/LogClear"*) DAEMON_LOG=true ;;
            esac
        done
    else
        for p in /proc/[0-9]*; do
            [ -r "$p/cmdline" ] || continue
            cmd=$(tr '\000' ' ' < "$p/cmdline" 2>/dev/null)
            case "$cmd" in
                *"$MODDIR/bin/MainControl"*) DAEMON_MAIN=true ;;
                *"$MODDIR/bin/SmartClear"*) DAEMON_SMART=true ;;
                *"$MODDIR/bin/LogClear"*) DAEMON_LOG=true ;;
            esac
        done
    fi
}

interval_running() {
    local pid_file="$MODDIR/interval.pid" pid cmd
    [ -f "$pid_file" ] || { echo false; return; }
    pid=$(cat "$pid_file" 2>/dev/null | tr -d ' \r\n')
    case "$pid" in ''|*[!0-9]*) echo false; return ;; esac
    kill -0 "$pid" 2>/dev/null || { echo false; return; }
    [ -r "/proc/$pid/cmdline" ] || { echo false; return; }
    cmd=$(tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
    case "$cmd" in
        *interval_daemon.sh*) echo true ;;
        *) echo false ;;
    esac
}

# 设备上的 date 是 toybox，不支持 -d，只能自己算：
# 先求出今天 00:00 的时间戳，再加上目标时分；若已过去就顺延一天。
daily_next_epoch() {
    local h="${1:-0}" m="${2:-0}" h2="${3:-}" m2="${4:-}" now hh mm ss today_start target target2
    case "$h" in ''|*[!0-9]*) h=0 ;; esac
    case "$m" in ''|*[!0-9]*) m=0 ;; esac
    now=$(date +%s 2>/dev/null) || { echo 0; return; }
    hh=$(date +%H 2>/dev/null); mm=$(date +%M 2>/dev/null); ss=$(date +%S 2>/dev/null)
    hh=${hh#0}; mm=${mm#0}; ss=${ss#0}
    case "$hh" in ''|*[!0-9]*) hh=0 ;; esac
    case "$mm" in ''|*[!0-9]*) mm=0 ;; esac
    case "$ss" in ''|*[!0-9]*) ss=0 ;; esac
    today_start=$(( now - hh * 3600 - mm * 60 - ss ))
    target=$(( today_start + h * 3600 + m * 60 ))
    [ "$target" -le "$now" ] && target=$(( target + 86400 ))

    # 配了第二个时间点时，取两者中最近的一次
    case "$h2" in
        ''|*[!0-9]*) ;;
        *)
            case "$m2" in ''|*[!0-9]*) m2=0 ;; esac
            target2=$(( today_start + h2 * 3600 + m2 * 60 ))
            [ "$target2" -le "$now" ] && target2=$(( target2 + 86400 ))
            [ "$target2" -lt "$target" ] && target="$target2"
            ;;
    esac
    echo "$target"
}

interval_next_epoch() {
    local v
    v=$(sed -n 's/^next=//p' "$TIMING_DIR/interval.state" 2>/dev/null | head -n1 | tr -d ' \r')
    case "$v" in ''|*[!0-9]*) v=0 ;; esac
    printf '%s' "$v"
}

crond_running() {
    local pid_file="$MODDIR/cron.pid" pid cmd
    [ -f "$pid_file" ] || { echo false; return; }
    pid=$(cat "$pid_file" 2>/dev/null | tr -d ' \r\n')
    case "$pid" in ''|*[!0-9]*) echo false; return ;; esac
    kill -0 "$pid" 2>/dev/null || { echo false; return; }
    [ -r "/proc/$pid/cmdline" ] || { echo false; return; }
    cmd=$(tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
    case "$cmd" in
        *crond*"$MODDIR/cron.d"*) echo true ;;
        *) echo false ;;
    esac
}

get_status_json() {
    init_env
    local master timed mt logc logsize modres blacklistc apk deepc screenoff lowpct
    local datasaver qenabled qdays minbat chargedep maxtemp
    master=$(get_conf_val "master_switch" "$MAIN_CONF" "true")
    timed=$(get_conf_val "timed_cleaning" "$MAIN_CONF" "true")
    mt=$(get_conf_val "mt_cleaning" "$MAIN_CONF" "true")
    logc=$(get_conf_val "log_cleaning" "$MAIN_CONF" "true")
    logsize=$(get_conf_val "log_purge_size" "$MAIN_CONF" "5M")
    modres=$(get_conf_val "module_residue_cleaning" "$MAIN_CONF" "true")
    blacklistc=$(get_conf_val "blacklist_cleaning" "$MAIN_CONF" "true")
    apk=$(get_conf_val "apk_cleaning" "$MAIN_CONF" "true")
    deepc=$(get_conf_val "deep_cleaning" "$MAIN_CONF" "true")
    screenoff=$(get_conf_val "screen_off_cleaning" "$MAIN_CONF" "true")
    lowpct=$(get_conf_val "low_storage_percent" "$MAIN_CONF" "10")
    case "$lowpct" in 0|5|10|15|20|30|40|50) ;; *) lowpct=10 ;; esac
    datasaver=$(get_conf_val "data_saver_mode" "$MAIN_CONF" "false")
    qenabled=$(get_conf_val "quarantine_enabled" "$MAIN_CONF" "true")
    qdays=$(get_conf_val "quarantine_days" "$MAIN_CONF" "3")
    case "$qdays" in 1|3|7|14|30) ;; *) qdays=3 ;; esac
    minbat=$(get_conf_val "min_battery_percent" "$MAIN_CONF" "20")
    case "$minbat" in 0|10|15|20|30|40|50) ;; *) minbat=20 ;; esac
    chargedep=$(get_conf_val "charge_only_deep" "$MAIN_CONF" "false")
    maxtemp=$(get_conf_val "max_temp_c" "$MAIN_CONF" "42")
    case "$maxtemp" in 0|38|40|42|45|48) ;; *) maxtemp=42 ;; esac

    # 布尔值规范化，保证 JSON 合法
    norm_bool() { case "$1" in true) echo true ;; false) echo false ;; *) echo "$2" ;; esac }
    master=$(norm_bool "$master" true)
    timed=$(norm_bool "$timed" true)
    mt=$(norm_bool "$mt" true)
    logc=$(norm_bool "$logc" true)
    modres=$(norm_bool "$modres" true)
    blacklistc=$(norm_bool "$blacklistc" true)
    apk=$(norm_bool "$apk" true)
    deepc=$(norm_bool "$deepc" true)
    screenoff=$(norm_bool "$screenoff" true)
    datasaver=$(norm_bool "$datasaver" false)
    qenabled=$(norm_bool "$qenabled" true)
    chargedep=$(norm_bool "$chargedep" false)
    case "$logsize" in 512K|1M|2M|5M|10M) ;; 5MB) logsize=5M ;; 2MB) logsize=2M ;; 10MB) logsize=10M ;; *) logsize=5M ;; esac

    local t1 m1 w1 t2 m2 w2
    t1=$(get_conf_val "Set_Time1" "$TIMING_CONF" "0")
    m1=$(get_conf_val "Set_minute1" "$TIMING_CONF" "00")
    w1=$(get_conf_val "Set_weekday1" "$TIMING_CONF" "*")
    t2=$(get_conf_val "Set_Time2" "$TIMING_CONF" "")
    m2=$(get_conf_val "Set_minute2" "$TIMING_CONF" "")
    w2=$(get_conf_val "Set_weekday2" "$TIMING_CONF" "*")

    # 配置值进入 JSON 前统一做白名单校验，避免手工配置破坏 JSON。
    case "$t1" in ''|*[!0-9]*) t1=0 ;; esac
    [ "$t1" -le 23 ] 2>/dev/null || t1=0
    case "$m1" in ''|*[!0-9]*) m1=0 ;; esac
    [ "$m1" -le 59 ] 2>/dev/null || m1=0
    case "$w1" in *[!0-9,-*]*|'') w1='*' ;; esac
    if [ -n "$t2" ]; then
        case "$t2" in *[!0-9]*) t2="" ;; esac
        [ -n "$t2" ] && [ "$t2" -le 23 ] 2>/dev/null || t2=""
    fi
    if [ -n "$t2" ]; then
        case "$m2" in ''|*[!0-9]*) m2=0 ;; esac
        [ "$m2" -le 59 ] 2>/dev/null || m2=0
    else
        m2=""
    fi
    case "$w2" in *[!0-9,-*]*|'') w2='*' ;; esac

    local dirs files
    dirs=$(counter_get "目录")
    files=$(counter_get "文件")

    local total_runs total_freed_kb observed_space_increase_kb last_run_files last_run_dirs last_clean_time
    local total_freed_bytes last_run_freed_bytes freed_by_category
    total_runs=$(stats_field "total_runs" 0)
    total_freed_kb=$(stats_field "total_freed_kb" 0)
    observed_space_increase_kb=$(stats_field "observed_space_increase_kb" 0)
    if stats_has_field "total_freed_bytes" && ! stats_field_is_negative "total_freed_bytes"; then
        total_freed_bytes=$(stats_field "total_freed_bytes" 0)
    else
        # 旧版 Stats.json 缺少该字段或曾因 32 位溢出变成负数时，按类别累计的实际字节补齐展示；
        # 下次清理会把这个值连同新增量写回 Stats.json。
        total_freed_bytes=$(cat_stats_total_bytes)
    fi
    last_run_freed_bytes=$(stats_field "last_run_freed_bytes" 0)
    total_freed_bytes=$(max_uint "$total_freed_bytes" "$last_run_freed_bytes")
    freed_by_category=$(cat_stats_json)
    last_run_files=$(stats_field "last_run_files" 0)
    last_run_dirs=$(stats_field "last_run_dirs" 0)
    last_clean_time=$(json_escape "$(stats_time_field "尚未执行")")

    local pid_main pid_smart pid_log pid_cron pid_interval scheduler trigger_last trigger_running
    daemons_scan
    pid_main=$DAEMON_MAIN
    pid_smart=$DAEMON_SMART
    pid_log=$DAEMON_LOG
    pid_cron=$(crond_running)
    pid_interval=$(interval_running)
    if [ "$pid_cron" = "true" ] || [ "$pid_interval" = "true" ]; then
        scheduler=true
    else
        scheduler=false
    fi

    trigger_last=$(cat "$CONFIG_DIR/Last_auto_clean" 2>/dev/null | tr -d ' \r\n')
    case "$trigger_last" in ''|*[!0-9]*) trigger_last=0 ;; esac
    if AUTOPURGE_MODDIR="$MODDIR" AUTOPURGE_CONFIG_DIR="$CONFIG_DIR" /system/bin/sh "$MODDIR/bin/auto_trigger.sh" status 2>/dev/null | grep -q '^{"running":true,'; then
        trigger_running=true
    else
        trigger_running=false
    fi

    local s_mode s_interval s_unit s_next
    s_mode=$(get_conf_val "Set_Mode" "$TIMING_CONF" "daily")
    case "$s_mode" in daily|interval) ;; *) s_mode=daily ;; esac
    s_interval=$(get_conf_val "Set_Interval" "$TIMING_CONF" "6")
    case "$s_interval" in ''|*[!0-9]*) s_interval=6 ;; esac
    s_unit=$(get_conf_val "Set_Interval_Unit" "$TIMING_CONF" "hour")
    case "$s_unit" in minute|hour|day) ;; *) s_unit=hour ;; esac
    # daily 模式也要给出下次执行时间，之前这里直接置 0，界面永远显示"尚未计算"
    case "$s_mode" in
        interval) s_next=$(interval_next_epoch) ;;
        daily)    s_next=$(daily_next_epoch "$t1" "$m1" "$t2" "$m2") ;;
        *)        s_next=0 ;;
    esac

    local disk_info disk_total_kb disk_used_kb disk_avail_kb
    disk_info=$(df -Pk /data 2>/dev/null | awk 'NR==2{print}')
    disk_total_kb=$(printf '%s\n' "$disk_info" | awk '{print $2}')
    disk_used_kb=$(printf '%s\n' "$disk_info" | awk '{print $3}')
    disk_avail_kb=$(printf '%s\n' "$disk_info" | awk '{print $4}')
    # df 读不到时输出 0，由界面显示“无法读取”，不返回虚构的容量。
    case "$disk_total_kb" in ''|*[!0-9]*) disk_total_kb=0 ;; esac
    case "$disk_used_kb" in ''|*[!0-9]*) disk_used_kb=0 ;; esac
    case "$disk_avail_kb" in ''|*[!0-9]*) disk_avail_kb=0 ;; esac

    local bl_count wl_count mt_count log_size_bytes
    bl_count=$(grep -vE '^[[:space:]]*(#|$)' "$BLACKLIST" 2>/dev/null | wc -l | tr -d ' ')
    wl_count=$(grep -vE '^[[:space:]]*(#|$)' "$WHITELIST" 2>/dev/null | wc -l | tr -d ' ')
    mt_count=$(grep -vE '^[[:space:]]*(#|$)' "$MTLIST" 2>/dev/null | wc -l | tr -d ' ')
    case "$bl_count" in ''|*[!0-9]*) bl_count=0 ;; esac
    case "$wl_count" in ''|*[!0-9]*) wl_count=0 ;; esac
    case "$mt_count" in ''|*[!0-9]*) mt_count=0 ;; esac
    log_size_bytes=$(wc -c < "$CLEAR_LOG" 2>/dev/null | tr -d ' ')
    case "$log_size_bytes" in ''|*[!0-9]*) log_size_bytes=0 ;; esac

    cat <<EOF_STATUS
{
  "config": {
    "master_switch": $master,
    "timed_cleaning": $timed,
    "mt_cleaning": $mt,
    "log_cleaning": $logc,
    "log_purge_size": "$logsize",
    "module_residue_cleaning": $modres,
    "blacklist_cleaning": $blacklistc,
    "apk_cleaning": $apk,
    "deep_cleaning": $deepc,
    "engine_lists": true,
    "screen_off_cleaning": $screenoff,
    "low_storage_percent": "$lowpct",
    "data_saver_mode": $datasaver,
    "quarantine_enabled": $qenabled,
    "quarantine_days": "$qdays",
    "min_battery_percent": "$minbat",
    "charge_only_deep": $chargedep,
    "max_temp_c": "$maxtemp"
  },
  "schedule": {
    "mode": "$s_mode",
    "interval": "$s_interval",
    "interval_unit": "$s_unit",
    "next_run_epoch": $s_next,
    "scheduler_running": $scheduler,
    "t1": "$t1",
    "m1": "$m1",
    "w1": "$w1",
    "t2": "$t2",
    "m2": "$m2",
    "w2": "$w2"
  },
  "stats": {
    "total_files": $files,
    "total_dirs": $dirs,
    "total_runs": $total_runs,
    "total_freed_kb": $total_freed_kb,
    "observed_space_increase_kb": $observed_space_increase_kb,
    "last_run_files": $last_run_files,
    "last_run_dirs": $last_run_dirs,
    "last_clean_time": "$last_clean_time",
    "total_freed_bytes": $total_freed_bytes,
    "last_run_freed_bytes": $last_run_freed_bytes,
    "freed_by_category": $freed_by_category,
    "bl_count": $bl_count,
    "wl_count": $wl_count,
    "mt_count": $mt_count,
    "log_size_bytes": $log_size_bytes
  },
  "daemons": {
    "main_control": $pid_main,
    "smart_clear": $pid_smart,
    "log_clear": $pid_log,
    "crond": $scheduler,
    "interval": $pid_interval,
    "auto_trigger": $trigger_running,
    "auto_trigger_last_epoch": $trigger_last
  },
  "storage": {
    "total_kb": $disk_total_kb,
    "used_kb": $disk_used_kb,
    "avail_kb": $disk_avail_kb
  }
}
EOF_STATUS
}

preview_cleanup() {
    init_env
    local list_tmp path size count=0 bytes=0 shown=0 first=1
    list_tmp="$CONFIG_DIR/.preview_list.$$"
    : > "$list_tmp" || { echo '{"status":"error","message":"cannot create preview list"}'; return 1; }

    # 预览仅包含模块自身的备份文件；不扫描或删除用户下载的 APK 安装包。
    if [ "$(get_conf_val "module_residue_cleaning" "$MAIN_CONF" "false")" = "true" ] &&
       [ -n "$MODDIR" ] && [ -d "$MODDIR" ] && [ ! -L "$MODDIR" ]; then
        find "$MODDIR" -type f \( -name "*.bak" -o -name "*.backup" \) -print 2>/dev/null >> "$list_tmp"
    fi

    printf '{"status":"ok","scope":"module_backups_only","count":'
    count=$(wc -l < "$list_tmp" 2>/dev/null | tr -d ' ')
    case "$count" in ''|*[!0-9]*) count=0 ;; esac
    printf '%s,"bytes":' "$count"

    while IFS= read -r path; do
        [ -f "$path" ] && [ ! -L "$path" ] || continue
        size=$(wc -c < "$path" 2>/dev/null | tr -d ' ')
        case "$size" in ''|*[!0-9]*) size=0 ;; esac
        bytes=$(sum_uint "$bytes" "$size")
    done < "$list_tmp"
    printf '%s,"items":[' "$bytes"

    while IFS= read -r path; do
        [ -f "$path" ] && [ ! -L "$path" ] || continue
        [ "$shown" -lt 100 ] || continue
        size=$(wc -c < "$path" 2>/dev/null | tr -d ' ')
        case "$size" in ''|*[!0-9]*) size=0 ;; esac
        [ "$first" -eq 1 ] || printf ','
        first=0
        printf '{"type":"module_backup","path":"%s","size":%s}' "$(json_escape "$path")" "$size"
        shown=$((shown + 1))
    done < "$list_tmp"
    rm -f "$list_tmp"
    printf '],"shown":%s,"truncated":' "$shown"
    if [ "$count" -gt 100 ]; then printf 'true'; else printf 'false'; fi
    printf ',"note":"仅预览本模块目录内的备份文件；用户下载目录中的 APK 安装包不属于清理目标。"}\n'
}
get_version_json() {
    local ver code
    ver=$(get_conf_val "version" "$MODDIR/module.prop" "unknown")
    code=$(get_conf_val "versionCode" "$MODDIR/module.prop" "0")
    case "$code" in ''|*[!0-9]*) code=0 ;; esac
    printf '{"version":"%s","versionCode":%s}\n' "$(json_escape "$ver")" "$code"
}

# ---------------------------------------------------------------- 清理任务入口

start_cleanup() {
    local mode="${2:-manual}" owner stale_dir pid
    init_env
    if ! mkdir "$CLEAN_TASK_LOCK" 2>/dev/null; then
        owner=$(cat "$CLEAN_TASK_LOCK/pid" 2>/dev/null | tr -d ' \r\n')
        case "$owner" in ''|*[!0-9]*) echo '{"status":"already_running"}'; return 0 ;; esac
        if ! reclaim_stale_task_lock "$CLEAN_TASK_LOCK" "__cleanup_worker"; then
            echo '{"status":"already_running"}'
            return 0
        fi
        mkdir "$CLEAN_TASK_LOCK" 2>/dev/null || { echo '{"status":"already_running"}'; return 0; }
    fi

    rm -f "$CLEAN_PID" "$CLEAN_SUMMARY"
    echo running > "$CLEAN_STATE"
    sh "$SCRIPT_PATH" __cleanup_worker "$mode" </dev/null >/dev/null 2>&1 &
    pid=$!
    printf '%s\n' "$pid" > "$CLEAN_PID" || {
        kill "$pid" 2>/dev/null
        rm -f "$CLEAN_STATE" "$CLEAN_PID"
        rmdir "$CLEAN_TASK_LOCK" 2>/dev/null
        echo '{"status":"error","message":"cannot record worker PID"}'
        return 1
    }
    printf '%s\n' "$pid" > "$CLEAN_TASK_LOCK/pid" || {
        kill "$pid" 2>/dev/null
        rm -f "$CLEAN_STATE" "$CLEAN_PID"
        rmdir "$CLEAN_TASK_LOCK" 2>/dev/null
        echo '{"status":"error","message":"cannot record task lock owner"}'
        return 1
    }
    sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | awk '{print $20}' > "$CLEAN_TASK_LOCK/starttime" 2>/dev/null || :
    echo '{"status":"started"}'
}

cleanup_worker() {
    local mode="${2:-manual}" n=0 owner owner_start worker_start rc
    while [ "$n" -lt 10 ]; do
        owner=$(cat "$CLEAN_TASK_LOCK/pid" 2>/dev/null | tr -d ' \r\n')
        owner_start=$(cat "$CLEAN_TASK_LOCK/starttime" 2>/dev/null | tr -d ' \r\n')
        worker_start=$(sed 's/^.*) //' "/proc/$$/stat" 2>/dev/null | awk '{print $20}')
        [ "$owner" = "$$" ] && { [ -z "$owner_start" ] || [ "$owner_start" = "$worker_start" ]; } && break
        sleep 1
        n=$((n+1))
    done
    [ "$owner" = "$$" ] || return 1
    [ -z "$owner_start" ] || [ "$owner_start" = "$worker_start" ] || return 1
    init_env
    run_cleanup "$mode" > "$CLEAN_WORKER_LOG" 2>&1
    rc=$?
    echo "done:$rc" > "$CLEAN_STATE"
    [ "$(cat "$CLEAN_PID" 2>/dev/null | tr -d ' \r\n')" = "$$" ] && rm -f "$CLEAN_PID"
    rm -f "$CLEAN_TASK_LOCK/pid" "$CLEAN_TASK_LOCK/starttime" 2>/dev/null
    rmdir "$CLEAN_TASK_LOCK" 2>/dev/null
    return "$rc"
}

cleanup_status() {
    init_env
    local state="idle" pid="" owner owner_start
    [ -f "$CLEAN_STATE" ] && state=$(cat "$CLEAN_STATE" 2>/dev/null | tr -d ' \r\n')
    if [ "$state" = "running" ]; then
        [ -f "$CLEAN_PID" ] && pid=$(cat "$CLEAN_PID" 2>/dev/null | tr -d ' \r\n')
        owner_start=$(cat "$CLEAN_TASK_LOCK/starttime" 2>/dev/null | tr -d ' \r\n')
        if ! task_owner_alive "$pid" "__cleanup_worker" "$owner_start"; then
            state="done:1"
            echo "$state" > "$CLEAN_STATE"
            [ "$(cat "$CLEAN_PID" 2>/dev/null | tr -d ' \r\n')" = "$pid" ] && rm -f "$CLEAN_PID"
            owner=$(cat "$CLEAN_TASK_LOCK/pid" 2>/dev/null | tr -d ' \r\n')
            [ "$owner" = "$pid" ] && { rm -f "$CLEAN_TASK_LOCK/pid" "$CLEAN_TASK_LOCK/starttime"; rmdir "$CLEAN_TASK_LOCK" 2>/dev/null; }
        fi
    fi
    local summary="null"
    if [ -s "$CLEAN_SUMMARY" ] && [ ! -L "$CLEAN_SUMMARY" ]; then
        summary=$(dd if="$CLEAN_SUMMARY" bs=20000 count=1 2>/dev/null | tr -d '\r\n')
        case "$summary" in '{'*'}') ;; *) summary="null" ;; esac
    fi
    case "$state" in
        running) echo '{"status":"running"}' ;;
        done:0) printf '{"status":"done","success":true,"summary":%s}\n' "$summary" ;;
        done:*) printf '{"status":"done","success":false,"summary":%s}\n' "$summary" ;;
        *) echo '{"status":"idle"}' ;;
    esac
}

# ---------------------------------------------------------------- 文件任务入口

reset_stats() {
    init_env
    if ! acquire_clean_lock; then
        echo '{"status":"error","message":"cleanup_running"}'
        return 1
    fi
    trap 'release_clean_lock' EXIT
    trap 'release_clean_lock; exit 130' HUP INT TERM
    local counter_tmp="$COUNTER_FILE.tmp.$$" stats_tmp="$STATS_JSON.tmp.$$"
    printf "目录=0\n文件=0\n" > "$counter_tmp" || {
        rm -f "$counter_tmp"
        echo '{"status":"error","message":"counter write failed"}'
        return 1
    }
    cat > "$stats_tmp" <<'EOF_RST'
{
  "total_files": 0,
  "total_dirs": 0,
  "total_runs": 0,
  "total_freed_kb": 0,
  "total_freed_bytes": 0,
  "observed_space_increase_kb": 0,
  "last_run_files": 0,
  "last_run_dirs": 0,
  "last_run_freed_kb": 0,
  "last_run_freed_bytes": 0,
  "last_run_space_delta_kb": 0,
  "space_metric": "engine_reported_bytes",
  "last_clean_time": "已重置"
}
EOF_RST
    if [ ! -s "$stats_tmp" ]; then
        rm -f "$counter_tmp" "$stats_tmp"
        echo '{"status":"error","message":"stats write failed"}'
        return 1
    fi
    chmod 644 "$counter_tmp" "$stats_tmp" 2>/dev/null
    mv -f "$counter_tmp" "$COUNTER_FILE" || {
        rm -f "$counter_tmp" "$stats_tmp"
        echo '{"status":"error","message":"counter replace failed"}'
        return 1
    }
    mv -f "$stats_tmp" "$STATS_JSON" || {
        rm -f "$stats_tmp"
        echo '{"status":"error","message":"stats replace failed"}'
        return 1
    }
    [ ! -L "$CAT_STATS" ] && : > "$CAT_STATS" 2>/dev/null
    [ ! -L "$CLEAN_SUMMARY" ] && rm -f "$CLEAN_SUMMARY" 2>/dev/null
    sync_module_status
    echo '{"status":"ok"}'
    release_clean_lock
    trap - EXIT HUP INT TERM
}

clear_logs_cmd() {
    init_env
    if ! acquire_clean_lock; then
        echo '{"status":"error","message":"cleanup_running"}'
        return 1
    fi
    trap 'release_clean_lock' EXIT
    trap 'release_clean_lock; exit 130' HUP INT TERM
    [ ! -L "$CLEAR_LOG" ] && : > "$CLEAR_LOG"
    [ ! -L "$HISTORY_LOG" ] && : > "$HISTORY_LOG"
    rm -f "$CLEAR_LOG.1" "$HISTORY_LOG.1"
    [ ! -L "$MODDIR/interval.log" ] && : > "$MODDIR/interval.log" 2>/dev/null
    [ ! -L "$MODDIR/cron.log" ] && : > "$MODDIR/cron.log" 2>/dev/null
    [ ! -L "$MODDIR/auto_trigger.log" ] && : > "$MODDIR/auto_trigger.log" 2>/dev/null
    echo '{"status":"ok"}'
    release_clean_lock
    trap - EXIT HUP INT TERM
}

# ---------------------------------------------------------------- 命令分发


# ===== 扫描引擎 =====
# 引擎只读，不删除任何文件；输出 JSON 给 WebUI 或 Shell 决策层。
scan_cmd() {
    local what="${2:-apps}"
    local eng="$ENGINE"
    local rules="$MODDIR/engine/rules/system_paths.conf"
    if [ ! -x "$eng" ]; then
        echo '{"ok":false,"error":"engine_missing"}'
        return 1
    fi
    case "$what" in
        apps)
            # 第三个参数为 --count 时只输出计数，避免整份清单撑爆桥接输出
            if [ "${3:-}" = "--count" ]; then
                "$eng" apps --count
            else
                "$eng" apps
            fi
            ;;
        cache)
            # 参数：scan cache <最小字节> <每页条数> <偏移>
            # 不再默认 --skip-running：运行检测曾把绝大多数应用判成"正在运行"，
            # 导致扫描结果只剩一两条。是否跳过运行中应用改为由调用方显式决定。
            local min="${3:-0}" limit="${4:-0}" offset="${5:-0}"
            case "$min" in ''|*[!0-9]*) min=0 ;; esac
            case "$limit" in ''|*[!0-9]*) limit=0 ;; esac
            case "$offset" in ''|*[!0-9]*) offset=0 ;; esac
            "$eng" cache --min "$min" --limit "$limit" --offset "$offset" --whitelist "$WHITELIST"
            ;;
        system)
            "$eng" system --rules "$rules" --whitelist "$WHITELIST"
            ;;
        corpse)
            "$eng" corpse
            ;;
        brand)
            "$eng" brand
            ;;
        appsize)
            local lim="${3:-25}"
            case "$lim" in ''|*[!0-9]*) lim=25 ;; esac
            "$eng" appsize --limit "$lim"
            ;;
        storage)
            local root="${3:-/sdcard}"
            case "$root" in
                /sdcard|/storage/emulated/0|/data/media/0) root=/data/media/0 ;;
                *) echo '{"ok":false,"error":"unsupported_scan_root"}'; return 1 ;;
            esac
            "$eng" storage "$root" --whitelist "$WHITELIST"
            ;;
        duplicates)
            local root="${3:-/sdcard}" min_size="${4:-1048576}"
            case "$root" in
                /sdcard|/data/media/0|/storage/emulated/0) ;;
                *) echo '{"ok":false,"error":"unsupported_scan_root"}'; return 1 ;;
            esac
            case "$min_size" in ''|*[!0-9]*) min_size=1048576 ;; esac
            "$eng" duplicates "$root" --min "$min_size" --whitelist "$WHITELIST"
            ;;
        apk)
            local root="${3:-/sdcard}" limit="${4:-500}"
            case "$root" in
                /sdcard|/data/media/0|/storage/emulated/0) ;;
                *) echo '{"ok":false,"error":"unsupported_scan_root"}'; return 1 ;;
            esac
            case "$limit" in ''|*[!0-9]*) limit=500 ;; esac
            [ "$limit" -ge 1 ] 2>/dev/null || limit=500
            [ "$limit" -le 500 ] 2>/dev/null || limit=500
            "$eng" apk "$root" --limit "$limit"
            ;;
        deep)
            # 参数：scan deep <档位 basic,deep|special> [类别]
            local tiers="${3:-basic,deep}" category="${4:-}"
            case "$tiers" in basic|deep|special|basic,deep) ;; *) tiers=basic,deep ;; esac
            case "$category" in ''|*[!a-z_]*) category="" ;; esac
            if [ -n "$category" ]; then
                "$eng" deep --tier "$tiers" --category "$category" --deep-rules "$DEEP_RULES" --whitelist "$WHITELIST"
            else
                "$eng" deep --tier "$tiers" --deep-rules "$DEEP_RULES" --whitelist "$WHITELIST"
            fi
            ;;
        lists)
            # 预演黑名单和 MT 名单：列出会删除什么、多大，以及被保护规则拦下的条目
            if [ -f "$BLACKLIST" ] && [ -f "$MTLIST" ]; then
                "$eng" lists --list "$BLACKLIST" --category blacklist --list "$MTLIST" --category mtlist --whitelist "$WHITELIST" --limit 300
            elif [ -f "$BLACKLIST" ]; then
                "$eng" lists --list "$BLACKLIST" --category blacklist --whitelist "$WHITELIST" --limit 300
            elif [ -f "$MTLIST" ]; then
                "$eng" lists --list "$MTLIST" --category mtlist --whitelist "$WHITELIST" --limit 300
            else
                echo '{"ok":true,"dry_run":true,"total_size":0,"freed_size":0,"removed":0,"failed":0,"blocked":0,"items":[],"categories":[]}'
            fi
            ;;
        dir)
            local target="${3:-}"
            [ -n "$target" ] || { echo '{"ok":false,"error":"missing_path"}'; return 1; }
            case "$target" in
                /*) ;;
                *) echo '{"ok":false,"error":"absolute_path_required"}'; return 1 ;;
            esac
            case "$target" in
                *..*|*'"'*|*"'"*|*'$'*|*'`'*|*'|'*|*';'*)
                    echo '{"ok":false,"error":"invalid_path"}'; return 1 ;;
            esac
            "$eng" dir "$target"
            ;;
        *)
            echo '{"ok":false,"error":"unsupported_scan_command"}'
            return 1
            ;;
    esac
}

# 清理执行：只接受缓存路径与系统垃圾路径，引擎内部再做六重校验。
# $2=apply 才真正删除，其余一律 dry-run。
clean_scan() {
    local mode="${2:-dry}"
    local eng="$ENGINE"
    if [ ! -x "$eng" ]; then
        echo '{"ok":false,"error":"engine_missing"}'
        return 1
    fi

    # 与定时/手动清理共用同一把锁，避免两个删除执行器同时操作同一目录。
    if ! acquire_clean_lock; then
        echo '{"ok":false,"error":"already_running"}'
        return 0
    fi

    trap 'release_clean_lock' EXIT
    trap 'release_clean_lock; exit 130' HUP INT TERM
    local apply_flag="" ds_flag="" rc tiers="${3:-basic}"
    local before_dirs before_files before_avail raw now_str
    [ "$mode" = "apply" ] && apply_flag="--apply"
    [ "$(get_conf_val data_saver_mode "$MAIN_CONF" "false")" = "true" ] && ds_flag="--data-saver"
    case "$tiers" in basic|deep|special|basic,deep) ;; *) tiers=basic ;; esac
    before_dirs=$(counter_get "目录")
    before_files=$(counter_get "文件")
    before_avail=$(df -Pk /data 2>/dev/null | awk 'NR==2{print $4}')
    case "$before_avail" in ''|*[!0-9]*) before_avail=0 ;; esac
    RUN_FREED_BYTES=0
    RUN_REMOVED=0
    RUN_REMOVED_DIRS=0
    raw=$("$eng" clean $apply_flag $ds_flag --tier "$tiers" \
        --rules "$MODDIR/engine/rules/system_paths.conf" \
        --deep-rules "$DEEP_RULES" --whitelist "$WHITELIST")
    rc=$?
    printf '%s\n' "$raw"
    if [ "$mode" = "apply" ] && [ "$rc" -eq 0 ]; then
        case "$raw" in
            *'"ok":true'*'"dry_run":false'*)
                # 定向清理同样会真实删除文件，必须计入累计统计。
                engine_accumulate "$raw" "定向清理"
                now_str=$(date '+%Y-%m-%d %H:%M:%S')
                update_stats_from_run "$before_dirs" "$before_files" "$before_avail" "$now_str"
                sync_module_status
                ;;
        esac
    fi
    release_clean_lock
    trap - EXIT HUP INT TERM
    return "$rc"
}

# ---------------------------------------------------------------- v5.3.0 新增命令

record_trend_snapshot() {
    local ts disk total_kb used_kb avail_kb tmp
    [ ! -L "$TREND_FILE" ] || return 0
    ts=$(date +%s 2>/dev/null)
    case "$ts" in ''|*[!0-9]*) return 0 ;; esac
    disk=$(df -Pk /data 2>/dev/null | awk 'NR==2{print $2,$3,$4}')
    total_kb=$(printf '%s' "$disk" | awk '{print $1}')
    used_kb=$(printf '%s' "$disk" | awk '{print $2}')
    avail_kb=$(printf '%s' "$disk" | awk '{print $3}')
    case "$total_kb" in ''|*[!0-9]*) return 0 ;; esac
    printf '{"ts":%s,"total_kb":%s,"used_kb":%s,"avail_kb":%s,"freed_bytes":%s}\n' \
        "$ts" "$total_kb" "${used_kb:-0}" "${avail_kb:-0}" "${RUN_FREED_BYTES:-0}" >> "$TREND_FILE" 2>/dev/null
    tmp="$TREND_FILE.tmp.$$"
    tail -n 60 "$TREND_FILE" > "$tmp" 2>/dev/null && mv -f "$tmp" "$TREND_FILE" || rm -f "$tmp"
}

trend_cmd() {
    init_env
    printf '{"ok":true,"items":['
    if [ -f "$TREND_FILE" ] && [ ! -L "$TREND_FILE" ]; then
        local first=1 line
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in '{'*'}') ;; *) continue ;; esac
            [ "$first" -eq 1 ] || printf ','
            first=0
            printf '%s' "$line"
        done < "$TREND_FILE"
    fi
    printf ']}\n'
}

save_rule_cmd() {
    # $2=blacklist|whitelist|mtlist，从 stdin 读取 base64 编码内容，原子写入
    init_env
    local target="" tmp
    case "${2:-}" in
        blacklist) target="$BLACKLIST" ;;
        whitelist) target="$WHITELIST" ;;
        mtlist)    target="$MTLIST" ;;
        *) echo '{"ok":false,"error":"invalid_list_type"}'; return 2 ;;
    esac
    [ ! -L "$CONFIG_DIR" ] && [ ! -L "$LIST_DIR" ] && [ ! -L "$target" ] || {
        echo '{"ok":false,"error":"symlink_rejected"}'; return 1
    }
    mkdir -p "$LIST_DIR" 2>/dev/null
    tmp="$target.tmp.$$"
    if ! base64 -d > "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        echo '{"ok":false,"error":"decode_failed"}'
        return 1
    fi
    chmod 644 "$tmp" 2>/dev/null
    mv -f "$tmp" "$target" || { rm -f "$tmp"; echo '{"ok":false,"error":"replace_failed"}'; return 1; }
    echo '{"ok":true}'
}

add_whitelist_cmd() {
    # $2=包名或绝对路径：一键加白
    init_env
    local item="${2:-}"
    [ -n "$item" ] || { echo '{"ok":false,"error":"empty_item"}'; return 2; }
    case "$item" in
        *'"'*|*"'"*|*'$'*|*'`'*|*'|'*|*';'*|*..*)
            echo '{"ok":false,"error":"invalid_chars"}'; return 2 ;;
    esac
    if printf '%s' "$item" | grep -q '[[:cntrl:]]' 2>/dev/null; then
        echo '{"ok":false,"error":"invalid_chars"}'; return 2
    fi
    [ ! -L "$WHITELIST" ] || { echo '{"ok":false,"error":"symlink_rejected"}'; return 1; }
    mkdir -p "$LIST_DIR" 2>/dev/null
    touch "$WHITELIST" 2>/dev/null
    if grep -Fxq "$item" "$WHITELIST" 2>/dev/null; then
        echo '{"ok":true,"added":false,"already":true}'
        return 0
    fi
    printf '%s\n' "$item" >> "$WHITELIST" && echo '{"ok":true,"added":true}' || echo '{"ok":false,"error":"write_failed"}'
}

save_schedule_cmd() {
    # save_schedule daily <h1> <m1> [h2] [m2] [w1] [w2]
    # save_schedule interval <n> <minute|hour|day>
    init_env
    local mode="${2:-daily}" tmp="$TIMING_CONF.tmp.$$"
    [ ! -L "$TIMING_DIR" ] && [ ! -L "$TIMING_CONF" ] || { echo '{"ok":false,"error":"symlink_rejected"}'; return 1; }
    mkdir -p "$TIMING_DIR" 2>/dev/null
    if [ "$mode" = "interval" ]; then
        local iv="${3:-6}" unit="${4:-hour}"
        case "$iv" in ''|*[!0-9]*) echo '{"ok":false,"error":"invalid_interval"}'; return 2 ;; esac
        case "$unit" in minute|hour|day) ;; *) echo '{"ok":false,"error":"invalid_unit"}'; return 2 ;; esac
        cat > "$tmp" <<EOF_SCH_IV
# AutoPurge Pro 定时设置
Set_Mode=interval
Set_Interval=$iv
Set_Interval_Unit=$unit
EOF_SCH_IV
    else
        local h1="${3:-0}" m1="${4:-0}" h2="${5:-}" m2="${6:-}" w1="${7:-*}" w2="${8:-*}"
        case "$h1" in ''|*[!0-9]*) h1=0 ;; esac
        case "$m1" in ''|*[!0-9]*) m1=0 ;; esac
        [ "$h1" -le 23 ] 2>/dev/null || h1=0
        [ "$m1" -le 59 ] 2>/dev/null || m1=0
        case "$w1" in *[!0-9,-*]*|'') w1='*' ;; esac
        case "$w2" in *[!0-9,-*]*|'') w2='*' ;; esac
        {
            echo "# AutoPurge Pro 定时设置"
            echo "Set_Mode=daily"
            echo "Set_Time1=$h1"
            printf 'Set_minute1=%02d\n' "$m1"
            echo "Set_weekday1=$w1"
            if [ -n "$h2" ]; then
                case "$h2" in *[!0-9]*) h2="" ;; esac
                if [ -n "$h2" ] && [ "$h2" -le 23 ] 2>/dev/null; then
                    case "$m2" in ''|*[!0-9]*) m2=0 ;; esac
                    [ "$m2" -le 59 ] 2>/dev/null || m2=0
                    echo "Set_Time2=$h2"
                    printf 'Set_minute2=%02d\n' "$m2"
                    echo "Set_weekday2=$w2"
                fi
            fi
        } > "$tmp"
    fi
    chmod 644 "$tmp" 2>/dev/null
    mv -f "$tmp" "$TIMING_CONF" || { rm -f "$tmp"; echo '{"ok":false,"error":"replace_failed"}'; return 1; }
    apply_schedule_cmd
}

logs_cmd() {
    init_env
    local cat="${2:-clean}" file=""
    case "$cat" in
        clean)    file="$CLEAR_LOG" ;;
        history)  file="$HISTORY_LOG" ;;
        interval)
            if [ -s "$MODDIR/interval.log" ]; then file="$MODDIR/interval.log"
            elif [ -s "$MODDIR/auto_trigger.log" ]; then file="$MODDIR/auto_trigger.log"
            else file="$MODDIR/cron.log"; fi
            ;;
        trigger)  file="$MODDIR/auto_trigger.log" ;;
        *)        file="$CLEAR_LOG" ;;
    esac
    if [ -f "$file" ] && [ ! -L "$file" ]; then
        tail -n 160 "$file" 2>/dev/null
    fi
}

quarantine_cmd() {
    init_env
    local action="${2:-list}" arg="${3:-}" tier="${4:-special}"
    [ -x "$ENGINE" ] || { echo '{"ok":false,"error":"engine_missing"}'; return 1; }
    case "$action" in
        list)
            "$ENGINE" quarantine list --dir "$QUARANTINE_DIR"
            ;;
        move)
            local mtier="${4:-${3:-special}}"
            case "$mtier" in basic|deep|special|basic,deep) ;; *) mtier="special" ;; esac
            "$ENGINE" quarantine move --dir "$QUARANTINE_DIR" --tier "$mtier" \
                --rules "$MODDIR/engine/rules/system_paths.conf" \
                --deep-rules "$DEEP_RULES" --whitelist "$WHITELIST"
            ;;
        restore)
            [ -n "$arg" ] || { echo '{"ok":false,"error":"missing_id"}'; return 2; }
            "$ENGINE" quarantine restore --dir "$QUARANTINE_DIR" "$arg"
            ;;
        purge)
            if [ -n "$arg" ]; then
                "$ENGINE" quarantine purge --dir "$QUARANTINE_DIR" "$arg"
            else
                "$ENGINE" quarantine purge --dir "$QUARANTINE_DIR" --days 0
            fi
            ;;
        *)
            echo '{"ok":false,"error":"invalid_quarantine_action"}'
            return 2
            ;;
    esac
}

drill_cmd() {
    init_env
    local target="${2:-/data/media/0}" limit="${3:-50}"
    [ -x "$ENGINE" ] || { echo '{"ok":false,"error":"engine_missing"}'; return 1; }
    case "$limit" in ''|*[!0-9]*) limit=50 ;; esac
    "$ENGINE" drill "$target" --limit "$limit"
}

empty_cmd() {
    init_env
    local mode="${2:-scan}" root="${3:-/sdcard}"
    [ -x "$ENGINE" ] || { echo '{"ok":false,"error":"engine_missing"}'; return 1; }
    if [ "$mode" = "apply" ]; then
        "$ENGINE" empty "$root" --apply --whitelist "$WHITELIST"
    else
        "$ENGINE" empty "$root" --whitelist "$WHITELIST"
    fi
}

test_rule_cmd() {
    init_env
    local rule="${2:-}"
    [ -x "$ENGINE" ] || { echo '{"ok":false,"error":"engine_missing"}'; return 1; }
    [ -n "$rule" ] || { echo '{"ok":false,"error":"empty_rule"}'; return 2; }
    "$ENGINE" test-rule "$rule" --whitelist "$WHITELIST"
}

maint_cmd() {
    init_env
    local sub="${2:-diag}"
    case "$sub" in
        trim_caches)
            if command -v cmd >/dev/null 2>&1; then
                cmd package trim-caches 999999999999 >/dev/null 2>&1 && echo '{"ok":true,"action":"trim_caches"}' || echo '{"ok":false,"error":"trim_failed"}'
            else
                pm trim-caches 999999999999 >/dev/null 2>&1 && echo '{"ok":true,"action":"trim_caches"}' || echo '{"ok":false,"error":"trim_failed"}'
            fi
            ;;
        fstrim)
            if command -v sm >/dev/null 2>&1; then
                sm fstrim >/dev/null 2>&1 && echo '{"ok":true,"action":"fstrim"}' || echo '{"ok":false,"error":"fstrim_failed"}'
            elif command -v fstrim >/dev/null 2>&1; then
                fstrim /data >/dev/null 2>&1 && echo '{"ok":true,"action":"fstrim"}' || echo '{"ok":false,"error":"fstrim_failed"}'
            else
                echo '{"ok":false,"error":"fstrim_unavailable"}'
            fi
            ;;
        diag)
            local ver sdk brand eng_ver
            ver=$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null | head -n1)
            sdk=$(getprop ro.build.version.sdk 2>/dev/null)
            brand=$(getprop ro.product.brand 2>/dev/null)
            eng_ver=$("$ENGINE" version 2>/dev/null | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')
            printf '{"ok":true,"version":"%s","engine":"%s","sdk":"%s","brand":"%s","moddir":"%s"}\n' \
                "$(json_escape "$ver")" "$(json_escape "$eng_ver")" "$(json_escape "$sdk")" \
                "$(json_escape "$brand")" "$(json_escape "$MODDIR")"
            ;;
        *)
            echo '{"ok":false,"error":"unknown_maint_action"}'
            return 2
            ;;
    esac
}

export_config_cmd() {
    init_env
    local out="$CONFIG_DIR/AutoPurge_backup_$(date '+%Y%m%d_%H%M%S').conf.bak"
    [ ! -L "$CONFIG_DIR" ] || { echo '{"ok":false,"error":"symlink_rejected"}'; return 1; }
    {
        echo "# AutoPurge Pro 配置备份 $(date '+%Y-%m-%d %H:%M:%S')"
        echo "=== 配置.conf ==="
        cat "$MAIN_CONF" 2>/dev/null
        echo "=== 定时设置.conf ==="
        cat "$TIMING_CONF" 2>/dev/null
        echo "=== 白名单.conf ==="
        cat "$WHITELIST" 2>/dev/null
        echo "=== 黑名单.conf ==="
        cat "$BLACKLIST" 2>/dev/null
        echo "=== MT.conf ==="
        cat "$MTLIST" 2>/dev/null
    } > "$out" 2>/dev/null && printf '{"ok":true,"path":"%s"}\n' "$(json_escape "$out")" || echo '{"ok":false,"error":"export_failed"}'
}

case "$1" in
    init)
        init_env
        echo '{"status":"ok"}'
        ;;
    status)
        get_status_json
        ;;
    clean)
        # 直接执行清理（WebUI 后台任务、action.sh、定时入口）：状态写入文件，供 clean_status 查询
        init_env
        echo running > "$CLEAN_STATE" 2>/dev/null
        run_cleanup "${2:-manual}"
        clean_rc=$?
        echo "done:$clean_rc" > "$CLEAN_STATE" 2>/dev/null
        ;;
    start_clean)
        start_cleanup "$@"
        ;;
    clean_status)
        cleanup_status
        ;;
    run_clean)
        run_clean_cmd
        ;;
    apply_schedule)
        apply_schedule_cmd
        ;;
    save_schedule)
        save_schedule_cmd "$@"
        ;;
    save_rule)
        save_rule_cmd "$@"
        ;;
    add_whitelist)
        add_whitelist_cmd "$@"
        ;;
    logs)
        logs_cmd "$@"
        ;;
    quarantine)
        quarantine_cmd "$@"
        ;;
    drill)
        drill_cmd "$@"
        ;;
    empty)
        empty_cmd "$@"
        ;;
    test_rule)
        test_rule_cmd "$@"
        ;;
    maint)
        maint_cmd "$@"
        ;;
    trend)
        trend_cmd
        ;;
    export_config)
        export_config_cmd
        ;;
    mt_list_engine)
        mt_list_engine
        ;;
    apply)
        apply_services
        ;;
    set_config)
        set_config_cmd "$@"
        ;;
    preview_cleanup)
        preview_cleanup
        ;;
    version)
        get_version_json
        ;;
    scan)
        init_env
        scan_cmd "$@"
        ;;
    clean_scan)
        init_env
        clean_scan "$@"
        ;;
    sanitize_rules)
        init_env
        echo '{"status":"ok"}'
        ;;
    __cleanup_worker)
        cleanup_worker "$@"
        ;;
    reset_stats)
        reset_stats
        ;;
    clear_logs)
        clear_logs_cmd
        ;;
    *)
        echo "Usage: $0 {init|status|scan|clean_scan|clean|start_clean|clean_status|run_clean|apply_schedule|save_schedule|save_rule|add_whitelist|logs|quarantine|drill|empty|test_rule|maint|trend|export_config|set_config|preview_cleanup|apply|version|reset_stats|clear_logs}"
        ;;
esac
