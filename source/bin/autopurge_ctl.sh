#!/system/bin/sh
# AutoPurge Pro 核心控制与统计引擎
# Author: liancan
#
# 设计要点：
# - 所有命令输出 JSON 或简短文本，供 WebUI / action.sh / Main.sh 消费；
# - 清理任务通过状态文件 + PID 文件后台执行，支持重复触发保护；
# - run_cleanup 使用目录锁避免 cron 与手动清理并发导致的计数竞争。

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)"
SCRIPT_PATH="$SCRIPT_DIR/autopurge_ctl.sh"
MODDIR="${AUTOPURGE_MODDIR:-$(dirname -- "$SCRIPT_DIR")}"
[ -d "$MODDIR" ] || MODDIR="/data/adb/modules/Clear_Rubbish"
[ -d "$MODDIR" ] || MODDIR="/data/adb/ksu/modules/Clear_Rubbish"
CONFIG_DIR="${AUTOPURGE_CONFIG_DIR:-/data/media/0/Android/Clear/清理垃圾}"
LIST_DIR="$CONFIG_DIR/名单配置"
TIMING_DIR="$CONFIG_DIR/自定义定时设置"

MAIN_CONF="$CONFIG_DIR/配置.conf"
TIMING_CONF="$TIMING_DIR/定时设置.conf"
BLACKLIST="$LIST_DIR/黑名单.conf"
WHITELIST="$LIST_DIR/白名单.conf"
MTLIST="$LIST_DIR/MT.conf"

CLEAR_LOG="$CONFIG_DIR/Clear.log"
HISTORY_LOG="$CONFIG_DIR/History_Files.log"
FILE_PATHS_CONF="$CONFIG_DIR/FilePaths.conf"
COUNTER_FILE="$CONFIG_DIR/Counter"
STATS_JSON="$CONFIG_DIR/Stats.json"
CLEAN_STATE="$CONFIG_DIR/Cleanup.state"
CLEAN_PID="$CONFIG_DIR/Cleanup.pid"
CLEAN_WORKER_LOG="$CONFIG_DIR/Cleanup_worker.log"
CLEAN_LOCK="$CONFIG_DIR/.cleanup.lock"
CLEAN_TASK_LOCK="$CONFIG_DIR/.cleanup-task.lock"

export LD_LIBRARY_PATH="$MODDIR/lib:$LD_LIBRARY_PATH"

# ---------------------------------------------------------------- 基础工具

json_escape() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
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
        master_switch|timed_cleaning|mt_cleaning|log_cleaning|apk_cleaning|module_residue_cleaning|blacklist_cleaning)
            case "$value" in true|false) ;; *) return 1 ;; esac
            ;;
        log_purge_size)
            case "$value" in 512K|1M|2M|5M|10M) ;; *) return 1 ;; esac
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
        trimmed="${line#"${line%%[![:space:]]*}"}"
        trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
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
// AutoPurge Pro 全局配置文件 (Author: liancan)
master_switch=true
timed_cleaning=true
mt_cleaning=true
log_cleaning=true
log_purge_size=2M
apk_cleaning=true
module_residue_cleaning=true
blacklist_cleaning=true
EOF_MAINCONF
        chmod 644 "$init_tmp" 2>/dev/null
        mv -f "$init_tmp" "$MAIN_CONF" || rm -f "$init_tmp"
    fi
    if ! grep -qE "^[[:space:]]*master_switch[[:space:]]*=" "$MAIN_CONF" 2>/dev/null; then
        set_conf_val master_switch true "$MAIN_CONF" || echo "master_switch=true" >> "$MAIN_CONF"
    fi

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

    if [ ! -f "$STATS_JSON" ]; then
        init_tmp="$STATS_JSON.init.$$"
        cat > "$init_tmp" <<'EOF_STATS'
{
  "total_files": 0,
  "total_dirs": 0,
  "total_runs": 0,
  "total_freed_kb": 0,
  "observed_space_increase_kb": 0,
  "last_run_files": 0,
  "last_run_dirs": 0,
  "last_run_freed_kb": 0,
  "last_clean_time": "尚未执行"
}
EOF_STATS
        chmod 644 "$init_tmp" 2>/dev/null
        mv -f "$init_tmp" "$STATS_JSON" || rm -f "$init_tmp"
    fi
}

sync_module_prop() {
    local prop="$MODDIR/module.prop"
    [ -f "$prop" ] || return 0
    local master dirs files last_time status_tag
    master=$(get_conf_val "master_switch" "$MAIN_CONF" "true")
    dirs=$(counter_get "目录")
    files=$(counter_get "文件")
    last_time=$(stats_time_field "等待首次清理")
    status_tag="🟢运行中"
    [ "$master" = "false" ] && status_tag="⏸️已暂停"
    sed -i "s|^author=.*|author=liancan|g" "$prop"
    sed -i "s#^description=.*#description=[$status_tag] 累计清理: ${files}个文件 / ${dirs}个目录 | 上次清理: ${last_time} | 作者: liancan#g" "$prop"
}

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
    if reclaim_stale_task_lock "$CLEAN_LOCK" "clean"; then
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

    local blacklist_sw mt_sw
    blacklist_sw=$(get_conf_val "blacklist_cleaning" "$MAIN_CONF" "true")
    mt_sw=$(get_conf_val "mt_cleaning" "$MAIN_CONF" "true")

    local before_dirs before_files before_lines before_avail
    before_dirs=$(counter_get "目录")
    before_files=$(counter_get "文件")
    before_lines=$(wc -l < "$CLEAR_LOG" 2>/dev/null | tr -d ' ')
    case "$before_lines" in ''|*[!0-9]*) before_lines=0 ;; esac
    before_avail=$(df -k /data 2>/dev/null | tail -n1 | awk '{print $4}')
    case "$before_avail" in ''|*[!0-9]*) before_avail=0 ;; esac

    local run_files=0 run_dirs=0

    chmod 755 "$MODDIR/bin/TimingClear" "$MODDIR/bin/MTClear" 2>/dev/null

    if [ "$mode" = "mt" ]; then
        local mt_out
        mt_out=$("$MODDIR/bin/MTClear" 2>&1)
        log_mt_output "$mt_out" 1
        local mt_hits
        mt_hits=$(printf '%s\n' "$mt_out" | grep -c "已清理:")
        case "$mt_hits" in ''|*[!0-9]*) mt_hits=0 ;; esac
        if [ "$mt_hits" -gt 0 ]; then
            counter_set "$before_dirs" "$((before_files + mt_hits))"
        fi
    else
        [ "$blacklist_sw" = "true" ] && [ -x "$MODDIR/bin/TimingClear" ] && "$MODDIR/bin/TimingClear" >/dev/null 2>&1
        if [ "$mode" = "manual" ] || [ "$mt_sw" = "true" ]; then
            if [ -x "$MODDIR/bin/MTClear" ]; then
                local mt_out_all
                mt_out_all=$("$MODDIR/bin/MTClear" 2>&1)
                log_mt_output "$mt_out_all" 0
            fi
        fi
    fi

    clean_apk_packages
    clean_module_residues

    local after_dirs after_files
    after_dirs=$(counter_get "目录")
    after_files=$(counter_get "文件")
    # Counter 文件缺失/损坏时保留清理前的值，避免统计回退
    if [ ! -s "$COUNTER_FILE" ]; then
        after_dirs="$before_dirs"
        after_files="$before_files"
    fi

    run_dirs=$((after_dirs - before_dirs))
    run_files=$((after_files - before_files))
    [ "$run_dirs" -lt 0 ] && run_dirs=0
    [ "$run_files" -lt 0 ] && run_files=0

    # 把本轮 Clear.log 新增的删除记录同步到历史明细
    local after_lines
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

    # 历史日志不再硬截断行数；统一在本轮历史同步完成后按字节轮转。

    local after_avail freed_kb
    after_avail=$(df -k /data 2>/dev/null | tail -n1 | awk '{print $4}')
    case "$after_avail" in ''|*[!0-9]*) after_avail="$before_avail" ;; esac
    # df 差值只能表示 /data 可用空间变化，不能归因于本模块。
    # 不再用文件数估算释放空间；异常/负值统一记为 0，避免制造虚假释放量。
    freed_kb=$((after_avail - before_avail))
    [ "$freed_kb" -lt 0 ] && freed_kb=0

    local prev_runs prev_freed prev_observed total_runs total_freed_kb total_observed now_str
    prev_runs=$(stats_field "total_runs" 0)
    prev_freed=$(stats_field "total_freed_kb" 0)
    prev_observed=$(stats_field "observed_space_increase_kb" 0)
    total_runs=$((prev_runs + 1))
    # total_freed_kb 保留旧版兼容；新 UI 使用独立字段，避免继承旧版估算历史。
    total_freed_kb=$((prev_freed + freed_kb))
    total_observed=$((prev_observed + freed_kb))
    now_str=$(date '+%Y-%m-%d %H:%M:%S')

    local stats_tmp="$STATS_JSON.tmp.$$"
    cat > "$stats_tmp" <<EOF_STATS2
{
  "total_files": $after_files,
  "total_dirs": $after_dirs,
  "total_runs": $total_runs,
  "total_freed_kb": $total_freed_kb,
  "observed_space_increase_kb": $total_observed,
  "last_run_files": $run_files,
  "last_run_dirs": $run_dirs,
  "last_run_freed_kb": $freed_kb,
  "last_run_space_delta_kb": $freed_kb,
  "space_metric": "filesystem_available_delta",
  "last_clean_time": "$now_str"
}
EOF_STATS2
    if [ -s "$stats_tmp" ]; then
        chmod 644 "$stats_tmp" 2>/dev/null
        mv -f "$stats_tmp" "$STATS_JSON" || rm -f "$stats_tmp"
    else
        rm -f "$stats_tmp"
    fi
    chmod 644 "$HISTORY_LOG" "$COUNTER_FILE" "$CLEAR_LOG" 2>/dev/null
    # 清理完成并同步历史明细后再轮转，避免影响本轮日志差量解析。
    rotate_log_file "$CLEAR_LOG" 1048576
    rotate_log_file "$HISTORY_LOG" 1048576
    sync_module_prop
    printf '{"status":"ok","run_files":%s,"run_dirs":%s,"freed_kb":%s,"time":"%s"}\n' "$run_files" "$run_dirs" "$freed_kb" "$now_str"
}

run_cleanup() {
    if ! acquire_clean_lock; then
        echo '{"status":"already_running"}'
        return 0
    fi
    trap 'release_clean_lock' EXIT
    trap 'release_clean_lock; exit 130' HUP INT TERM
    do_cleanup "${1:-all}"
    local rc=$?
    release_clean_lock
    trap - EXIT HUP INT TERM
    return $rc
}

# ---------------------------------------------------------------- 服务编排

apply_services() {
    init_env
    local master timed mt logc
    master=$(get_conf_val "master_switch" "$MAIN_CONF" "true")
    timed=$(get_conf_val "timed_cleaning" "$MAIN_CONF" "true")
    mt=$(get_conf_val "mt_cleaning" "$MAIN_CONF" "true")
    logc=$(get_conf_val "log_cleaning" "$MAIN_CONF" "true")

    if [ "$master" = "false" ]; then
        pkill -f "$MODDIR/bin/MainControl" 2>/dev/null
        pkill -f "$MODDIR/bin/SmartClear" 2>/dev/null
        pkill -f "$MODDIR/bin/LogClear" 2>/dev/null
        AUTOPURGE_MODDIR="$MODDIR" /system/bin/sh "$TIMING_DIR/Timing_Settings.sh" stop >/dev/null 2>&1
        chmod 644 "$MODDIR/bin/TimingClear" 2>/dev/null
    else
        if [ -x "$MODDIR/bin/MainControl" ] && ! pgrep -f "$MODDIR/bin/MainControl" >/dev/null 2>&1; then
            /system/bin/sh "$MODDIR/Service_Config/Service_Main"
        fi
        if [ "$timed" = "true" ]; then
            chmod 755 "$MODDIR/bin/TimingClear" 2>/dev/null
            AUTOPURGE_MODDIR="$MODDIR" /system/bin/sh "$TIMING_DIR/Timing_Settings.sh" >/dev/null 2>&1
        else
            chmod 644 "$MODDIR/bin/TimingClear" 2>/dev/null
            AUTOPURGE_MODDIR="$MODDIR" /system/bin/sh "$TIMING_DIR/Timing_Settings.sh" stop >/dev/null 2>&1
        fi
        if [ "$mt" = "true" ]; then
            if [ -x "$MODDIR/bin/SmartClear" ] && ! pgrep -f "$MODDIR/bin/SmartClear" >/dev/null 2>&1; then
                /system/bin/sh "$MODDIR/Service_Config/Service_Smart"
            fi
        else
            pkill -f "$MODDIR/bin/SmartClear" 2>/dev/null
        fi
        if [ "$logc" = "true" ]; then
            if [ -x "$MODDIR/bin/LogClear" ] && ! pgrep -f "$MODDIR/bin/LogClear" >/dev/null 2>&1; then
                /system/bin/sh "$MODDIR/Service_Config/Service_Log"
            fi
        else
            pkill -f "$MODDIR/bin/LogClear" 2>/dev/null
        fi
    fi
    sync_module_prop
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
    local master timed mt logc logsize modres fileorg blacklistc apk
    master=$(get_conf_val "master_switch" "$MAIN_CONF" "true")
    timed=$(get_conf_val "timed_cleaning" "$MAIN_CONF" "true")
    mt=$(get_conf_val "mt_cleaning" "$MAIN_CONF" "true")
    logc=$(get_conf_val "log_cleaning" "$MAIN_CONF" "true")
    logsize=$(get_conf_val "log_purge_size" "$MAIN_CONF" "2M")
    modres=$(get_conf_val "module_residue_cleaning" "$MAIN_CONF" "false")
    blacklistc=$(get_conf_val "blacklist_cleaning" "$MAIN_CONF" "true")
    apk=$(get_conf_val "apk_cleaning" "$MAIN_CONF" "true")

    # 布尔值规范化，保证 JSON 合法
    norm_bool() { case "$1" in true) echo true ;; false) echo false ;; *) echo "$2" ;; esac }
    master=$(norm_bool "$master" true)
    timed=$(norm_bool "$timed" true)
    mt=$(norm_bool "$mt" true)
    logc=$(norm_bool "$logc" true)
    modres=$(norm_bool "$modres" false)
    fileorg=$(norm_bool "$fileorg" false)
    blacklistc=$(norm_bool "$blacklistc" true)
    apk=$(norm_bool "$apk" true)
    case "$logsize" in 512K|1M|2M|5M|10M) ;; *) logsize=2M ;; esac

    local t1 m1 w1 t2 m2 w2
    t1=$(get_conf_val "Set_Time1" "$TIMING_CONF" "0")
    m1=$(get_conf_val "Set_minute1" "$TIMING_CONF" "00")
    w1=$(get_conf_val "Set_weekday1" "$TIMING_CONF" "*")
    t2=$(get_conf_val "Set_Time2" "$TIMING_CONF" "12")
    m2=$(get_conf_val "Set_minute2" "$TIMING_CONF" "00")
    w2=$(get_conf_val "Set_weekday2" "$TIMING_CONF" "*")

    # 配置值进入 JSON 前统一做白名单校验，避免手工配置破坏 JSON。
    case "$t1" in ''|*[!0-9]*) t1=0 ;; esac
    [ "$t1" -le 23 ] 2>/dev/null || t1=0
    case "$m1" in ''|*[!0-9]*) m1=0 ;; esac
    [ "$m1" -le 59 ] 2>/dev/null || m1=0
    case "$w1" in 1|2|3|4|5|6|7|'*') ;; *) w1='*' ;; esac
    case "$t2" in ''|*[!0-9]*) t2=12 ;; esac
    [ "$t2" -le 23 ] 2>/dev/null || t2=12
    case "$m2" in ''|*[!0-9]*) m2=0 ;; esac
    [ "$m2" -le 59 ] 2>/dev/null || m2=0
    case "$w2" in 1|2|3|4|5|6|7|'*') ;; *) w2='*' ;; esac

    local dirs files
    dirs=$(counter_get "目录")
    files=$(counter_get "文件")

    local total_runs total_freed_kb observed_space_increase_kb last_run_files last_run_dirs last_clean_time
    total_runs=$(stats_field "total_runs" 0)
    total_freed_kb=$(stats_field "total_freed_kb" 0)
    observed_space_increase_kb=$(stats_field "observed_space_increase_kb" 0)
    last_run_files=$(stats_field "last_run_files" 0)
    last_run_dirs=$(stats_field "last_run_dirs" 0)
    last_clean_time=$(json_escape "$(stats_time_field "尚未执行")")

    local pid_main pid_smart pid_log pid_cron pid_interval scheduler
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
    disk_info=$(df -k /data 2>/dev/null | tail -n1)
    disk_total_kb=$(printf '%s\n' "$disk_info" | awk '{print $2}')
    disk_used_kb=$(printf '%s\n' "$disk_info" | awk '{print $3}')
    disk_avail_kb=$(printf '%s\n' "$disk_info" | awk '{print $4}')
    case "$disk_total_kb" in ''|*[!0-9]*) disk_total_kb=104857600 ;; esac
    case "$disk_used_kb" in ''|*[!0-9]*) disk_used_kb=52428800 ;; esac
    case "$disk_avail_kb" in ''|*[!0-9]*) disk_avail_kb=52428800 ;; esac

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
    "apk_cleaning": $apk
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
    "interval": $pid_interval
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
        bytes=$((bytes + size))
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

    rm -f "$CLEAN_PID"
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
    case "$state" in
        running) echo '{"status":"running"}' ;;
        done:0) echo '{"status":"done","success":true}' ;;
        done:*) echo '{"status":"done","success":false}' ;;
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
  "observed_space_increase_kb": 0,
  "last_run_files": 0,
  "last_run_dirs": 0,
  "last_run_freed_kb": 0,
  "last_run_space_delta_kb": 0,
  "space_metric": "filesystem_available_delta",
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
    sync_module_prop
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
    : > "$CLEAR_LOG"
    : > "$HISTORY_LOG"
    rm -f "$CLEAR_LOG.1" "$HISTORY_LOG.1"
    echo '{"status":"ok"}'
    release_clean_lock
    trap - EXIT HUP INT TERM
}

# ---------------------------------------------------------------- 命令分发


# ===== 扫描引擎 =====
# 引擎只读，不删除任何文件；输出 JSON 给 WebUI 或 Shell 决策层。
scan_cmd() {
    local what="${2:-apps}"
    local eng="$MODDIR/engine/autopurge_scan"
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
            "$eng" storage "$root"
            ;;
        duplicates)
            local root="${3:-/sdcard}" min_size="${4:-1048576}"
            case "$root" in
                /sdcard|/data/media/0|/storage/emulated/0) ;;
                *) echo '{"ok":false,"error":"unsupported_scan_root"}'; return 1 ;;
            esac
            case "$min_size" in ''|*[!0-9]*) min_size=1048576 ;; esac
            "$eng" duplicates "$root" --min "$min_size"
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
            "$eng" "$what"
            ;;
    esac
}

# 清理执行：只接受缓存路径与系统垃圾路径，引擎内部再做六重校验。
# $2=apply 才真正删除，其余一律 dry-run。
clean_scan() {
    local mode="${2:-dry}"
    local eng="$MODDIR/engine/autopurge_scan"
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
    local apply_flag="" rc
    [ "$mode" = "apply" ] && apply_flag="--apply"
    "$eng" clean $apply_flag --whitelist "$WHITELIST"
    rc=$?
    release_clean_lock
    trap - EXIT HUP INT TERM
    return "$rc"
}

case "$1" in
    status)
        get_status_json
        ;;
    clean)
        run_cleanup "${2:-manual}"
        ;;
    start_clean)
        start_cleanup "$@"
        ;;
    clean_status)
        cleanup_status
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
        echo "Usage: $0 {status|scan <apps|cache|system|corpse|brand|dir|storage>|clean_scan [dry|apply]|clean [auto|manual|mt]|start_clean [mode]|clean_status|set_config|preview_cleanup|apply|version|reset_stats|clear_logs}"
        ;;
esac
