/*
 * autopurge_scan — AutoPurge Pro 的扫描与清理引擎
 *
 * 职责：
 *   1. 扫描：找出可清理的内容并统计大小，输出 JSON。扫描本身不删除任何文件。
 *   2. 复核与删除：每一条要删除的路径都重新匹配规则，并通过保护检查、
 *      白名单和运行状态判断，然后使用不跟随符号链接的方式删除。
 *   3. 汇报：按类别统计实际删除的字节数和文件数。
 *
 * 约定：
 *   - 不依赖 WebUI，可以被控制脚本、定时任务或终端直接调用。
 *   - 输出一份 JSON 文档到 stdout，错误信息写 stderr，退出码区分失败的类型。
 *   - 应用清单来自 /data/system/packages.list。读取失败时会报错，不假装识别完整。
 *
 * 用法：
 *   autopurge_scan apps                     已安装的应用
 *   autopurge_scan cache [--min N] [--limit N] [--offset N] [--skip-running]
 *                                           各应用的缓存占用
 *   autopurge_scan appsize [--limit N]      各应用的总占用
 *   autopurge_scan system [--rules F]       系统垃圾（规则表驱动）
 *   autopurge_scan corpse                   卸载残留的候选
 *   autopurge_scan deep [--tier T] [--category C]
 *                                           按规则库扫描深度清理和专项清理的候选
 *   autopurge_scan storage [ROOT]           共享存储的空间分析
 *   autopurge_scan duplicates [ROOT]        重复文件（只读）
 *   autopurge_scan apk [ROOT]               安装包（只读）
 *   autopurge_scan clean [--apply] [--tier T]
 *                                           从标准输入读取路径，复核后清理；默认只预演
 *   autopurge_scan runclean [--apply] [--tier T]
 *                                           一键清理：扫描、复核、删除，并按类别汇总
 *   autopurge_scan lists --list F --category C [--apply]
 *                                           预演或执行黑名单、MT 名单
 *   autopurge_scan dir <PATH>               单个目录的大小
 *   autopurge_scan brand                    设备品牌与系统版本
 *   autopurge_scan version
 *
 * 档位 T 可以是 basic、deep、special、list 或它们的逗号组合。
 */

#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dirent.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <errno.h>
#include <time.h>
#include <stdint.h>
#include <fcntl.h>
#include <ctype.h>
#include <sys/syscall.h>
#include <sys/file.h>
#include <sys/wait.h>

#define MAX_APPS 4096
#define PKG_LEN 160
#define PATH_LEN 512
#define VERSION "5.4.2"

typedef struct {
    char pkg[PKG_LEN];
    int uid;
    int debug_flag;
    char data_dir[PATH_LEN];
} App;

static App g_apps[MAX_APPS];
static int g_app_count = 0;
static long g_err_count = 0;

/* 所有目录递归统计共用预算，防止单个应用/残留目录无限拖住扫描任务。 */
#define TREE_ENTRY_BUDGET 150000
#define TREE_TIME_BUDGET_SECONDS 12
static long g_tree_entries = 0;
static int g_tree_truncated = 0;
static time_t g_tree_started = 0;

static void tree_budget_reset(void) {
    g_tree_entries = 0;
    g_tree_truncated = 0;
    g_tree_started = time(NULL);
}

static int tree_budget_exhausted(void) {
    if (g_tree_entries >= TREE_ENTRY_BUDGET ||
        (g_tree_started && time(NULL) - g_tree_started >= TREE_TIME_BUDGET_SECONDS)) {
        g_tree_truncated = 1;
        return 1;
    }
    return 0;
}

/* ---------- 工具 ---------- */

static void json_str(const char *s) {
    putchar('"');
    if (!s) { putchar('"'); return; }
    for (; *s; s++) {
        unsigned char c = (unsigned char)*s;
        if (c == '"' || c == '\\') { putchar('\\'); putchar(c); }
        else if (c == '\n') fputs("\\n", stdout);
        else if (c == '\r') fputs("\\r", stdout);
        else if (c == '\t') fputs("\\t", stdout);
        else if (c < 0x20) printf("\\u%04x", c);
        else if (c < 0x80) putchar(c);
        else {
            /* 验证 UTF-8 多字节序列，非法字节替换为 U+FFFD，避免破坏 JSON 解析。 */
            int need = 0;
            if ((c & 0xE0) == 0xC0 && c >= 0xC2) need = 1;
            else if ((c & 0xF0) == 0xE0) need = 2;
            else if ((c & 0xF8) == 0xF0 && c <= 0xF4) need = 3;
            if (need > 0) {
                int ok = 1;
                for (int k = 1; k <= need; k++) {
                    unsigned char b = (unsigned char)s[k];
                    if ((b & 0xC0) != 0x80) { ok = 0; break; }
                }
                if (ok) {
                    for (int k = 0; k <= need; k++) putchar((unsigned char)s[k]);
                    s += need;
                    continue;
                }
            }
            fputs("\\ufffd", stdout);
        }
    }
    putchar('"');
}

static int is_dir(const char *p) {
    struct stat st;
    return lstat(p, &st) == 0 && S_ISDIR(st.st_mode);
}

static int is_symlink(const char *p) {
    struct stat st;
    return lstat(p, &st) == 0 && S_ISLNK(st.st_mode);
}

/* ---------- 文本与路径匹配 ---------- */

static int read_prop(const char *key, char *out, size_t n);

/* 单段通配：* 匹配同一段内的任意字符，比较不区分大小写（Cache / cache 都能命中）。 */
static int name_matchi(const char *pat, const char *name) {
    const char *p = pat, *n = name, *star = NULL, *sn = NULL;
    while (*n) {
        if (*p == '*') { star = p++; sn = n; continue; }
        if (*p && tolower((unsigned char)*p) == tolower((unsigned char)*n)) { p++; n++; continue; }
        if (star) { p = star + 1; n = ++sn; continue; }
        return 0;
    }
    while (*p == '*') p++;
    return *p == '\0';
}

#define DEEP_SEGS_MAX 24
#define DEEP_NAME_MAX 256

/* 按斜杠切分路径，会修改传入的字符串；段数或长度超过上限时返回 -1。 */
static int split_segments(char *path, char segs[][DEEP_NAME_MAX], int maxsegs) {
    int n = 0;
    char *save = NULL, *part = strtok_r(path, "/", &save);
    while (part) {
        size_t plen = strlen(part);
        if (n >= maxsegs || plen >= DEEP_NAME_MAX) return -1;
        memcpy(segs[n], part, plen + 1);
        n++;
        part = strtok_r(NULL, "/", &save);
    }
    return n;
}

/* 路径段匹配：* 匹配一级，** 匹配零到多级目录。 */
static int segs_match(const char rs[][DEEP_NAME_MAX], int rn, const char ps[][DEEP_NAME_MAX], int pn) {
    int i = 0, j = 0, star_i = -1, star_j = 0;
    while (j < pn) {
        if (i < rn && !strcmp(rs[i], "**")) { star_i = i++; star_j = j; continue; }
        if (i < rn && name_matchi(rs[i], ps[j])) { i++; j++; continue; }
        if (star_i >= 0) { i = star_i + 1; j = ++star_j; continue; }
        return 0;
    }
    while (i < rn && !strcmp(rs[i], "**")) i++;
    return i == rn;
}

static const char *g_packages_file = "/data/system/packages.list";

static int str_prefix(const char *s, const char *prefix) {
    return strncmp(s, prefix, strlen(prefix)) == 0;
}

/* 厂商归一化：不同 ROM 的 brand 值五花八门，落到统一标签上供规则表匹配。
 * 取 ro.product.brand，缺时用 manufacturer，比较不区分大小写。 */
static void detect_vendor(char *vendor, size_t cap) {
    char brand[64] = "unknown", manuf[64] = "unknown";
    const char *b;
    read_prop("ro.product.brand", brand, sizeof(brand));
    read_prop("ro.product.manufacturer", manuf, sizeof(manuf));
    b = (brand[0] && strcmp(brand, "unknown") != 0) ? brand : manuf;
    if (strcasestr(b, "xiaomi") || strcasestr(b, "redmi") || strcasestr(b, "poco")) snprintf(vendor, cap, "xiaomi");
    else if (strcasestr(b, "huawei") || strcasestr(b, "honor")) snprintf(vendor, cap, "huawei");
    else if (strcasestr(b, "oppo") || strcasestr(b, "realme") || strcasestr(b, "oneplus")) snprintf(vendor, cap, "oppo");
    else if (strcasestr(b, "vivo") || strcasestr(b, "iqoo")) snprintf(vendor, cap, "vivo");
    else if (strcasestr(b, "samsung")) snprintf(vendor, cap, "samsung");
    else if (strcasestr(b, "google")) snprintf(vendor, cap, "google");
    else if (strcasestr(b, "motorola") || strcasestr(b, "moto")) snprintf(vendor, cap, "motorola");
    else if (strcasestr(b, "nokia")) snprintf(vendor, cap, "nokia");
    else if (strcasestr(b, "sony")) snprintf(vendor, cap, "sony");
    else if (strcasestr(b, "asus")) snprintf(vendor, cap, "asus");
    else if (strcasestr(b, "meizu") || strcasestr(b, "flyme")) snprintf(vendor, cap, "meizu");
    else if (strcasestr(b, "lenovo") || strcasestr(b, "zuk")) snprintf(vendor, cap, "lenovo");
    else snprintf(vendor, cap, "generic");
}

/* 基于目录 fd 的递归统计：每个条目只做一次 fstatat，不跟随符号链接。
 * cutoff 非 0 时只统计修改时间早于 cutoff 的文件，较新的文件字节数记入 recent。
 * budget 是这一棵目录树最多查看的条目数，超出即标记 truncated，由调用方决定如何处理。 */
typedef struct {
    uint64_t bytes;
    uint64_t recent;
    long entries;
    long errors;
    int truncated;
} SizeInfo;

static int open_dir_nofollow_path(const char *path);
static int size_path(const char *path, time_t cutoff, long budget, SizeInfo *info);

static void size_dir_fd(int dirfd, int depth, time_t cutoff, long budget, SizeInfo *info) {
    int scanfd;
    DIR *d;
    struct dirent *e;
    if (depth > 32) { info->truncated = 1; return; }
    scanfd = dup(dirfd);
    if (scanfd < 0) { info->errors++; return; }
    d = fdopendir(scanfd);
    if (!d) { close(scanfd); info->errors++; return; }
    while ((e = readdir(d)) != NULL) {
        struct stat st;
        unsigned char t = e->d_type;
        if (e->d_name[0] == '.' && (e->d_name[1] == '\0' ||
            (e->d_name[1] == '.' && e->d_name[2] == '\0'))) continue;
        if (info->entries >= budget) { info->truncated = 1; break; }
        info->entries++;
        if (t == DT_LNK) continue;
        if (t == DT_DIR || t == DT_REG || t == DT_UNKNOWN) {
            if (fstatat(dirfd, e->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) { info->errors++; continue; }
        } else continue;
        if (S_ISLNK(st.st_mode)) continue;
        if (S_ISDIR(st.st_mode)) {
            int child = openat(dirfd, e->d_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (child < 0) { info->errors++; continue; }
            size_dir_fd(child, depth + 1, cutoff, budget, info);
            close(child);
        } else if (S_ISREG(st.st_mode)) {
            if (!cutoff || st.st_mtime < cutoff) info->bytes += (uint64_t)st.st_size;
            else info->recent += (uint64_t)st.st_size;
        }
    }
    closedir(d);
}

/*
 * 递归统计目录占用。
 * 符号链接一律不跟随：Android 的 /data/user/0 -> /data/data 这种链接如果跟了就会重复计数，
 * 更危险的是清理阶段顺着链接删到别的分区。
 * 返回字节数；errno 路径计数进 g_err_count。
 */
static uint64_t dir_size(const char *path, int depth) {
    if (depth > 24) { g_tree_truncated = 1; return 0; }
    if (tree_budget_exhausted()) return 0;
    DIR *d = opendir(path);
    if (!d) { g_err_count++; return 0; }
    uint64_t total = 0;
    struct dirent *e;
    char child[PATH_LEN * 2];
    while ((e = readdir(d)) != NULL) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (tree_budget_exhausted()) break;
        g_tree_entries++;
        int n = snprintf(child, sizeof(child), "%s/%s", path, e->d_name);
        if (n <= 0 || (size_t)n >= sizeof(child)) { g_err_count++; continue; }
        struct stat st;
        if (lstat(child, &st) != 0) { g_err_count++; continue; }
        if (S_ISLNK(st.st_mode)) continue;
        if (S_ISDIR(st.st_mode)) total += dir_size(child, depth + 1);
        else if (S_ISREG(st.st_mode)) total += (uint64_t)st.st_size;
    }
    closedir(d);
    return total;
}

/* ---------- 应用发现 ---------- */

/*
 * packages.list 每行格式（Android 13+）：
 *   包名 UID 用户ID 数据目录 targetSdkVersion ... 
 * 早期版本字段更少，所以按"至少 4 个字段且第 4 个以 / 开头"来判断。
 */
static int load_packages(void) {
    FILE *f = fopen(g_packages_file, "r");
    if (!f) {
        fprintf(stderr, "ERR open packages.list: %s\n", strerror(errno));
        return -1;
    }
    char line[1024];
    g_app_count = 0;
    while (fgets(line, sizeof(line), f) && g_app_count < MAX_APPS) {
        char *nl = strchr(line, '\n');
        if (nl) *nl = '\0';
        char *p = line;
        char *tok[5] = {0};
        int nt = 0;
        while (*p && nt < 5) {
            while (*p == ' ' || *p == '\t') p++;
            if (!*p) break;
            tok[nt++] = p;
            while (*p && *p != ' ' && *p != '\t') p++;
            if (*p) { *p = '\0'; p++; }
        }
        if (nt < 4 || tok[3][0] != '/') continue;
        App *a = &g_apps[g_app_count];
        snprintf(a->pkg, sizeof(a->pkg), "%s", tok[0]);
        a->uid = atoi(tok[1]);
        a->debug_flag = atoi(tok[2]);
        snprintf(a->data_dir, sizeof(a->data_dir), "%s", tok[3]);
        g_app_count++;
    }
    fclose(f);
    return g_app_count;
}

static App *find_app(const char *pkg) {
    for (int i = 0; i < g_app_count; i++)
        if (!strcmp(g_apps[i].pkg, pkg)) return &g_apps[i];
    return NULL;
}

/* ---------- 命令 ---------- */

static int cmd_apps(int count_only) {
    if (load_packages() < 0) return 2;
    if (count_only) {
        printf("{\"ok\":true,\"count\":%d}\n", g_app_count);
        return 0;
    }
    printf("{\"ok\":true,\"count\":%d,\"apps\":[", g_app_count);
    for (int i = 0; i < g_app_count; i++) {
        if (i) putchar(',');
        App *a = &g_apps[i];
        printf("{\"package\":");
        json_str(a->pkg);
        printf(",\"uid\":%d,\"debuggable\":%s,\"data_dir\":", a->uid, a->debug_flag ? "true" : "false");
        json_str(a->data_dir);
        printf("}");
    }
    printf("]}\n");
    return 0;
}

/*
 * 缓存扫描。
 * 只统计"确定是缓存"的路径，候选顺序与 Android 实际目录布局一致：
 *   /data/user/0/<pkg>/cache        应用私有缓存（等价 /data/data）
 *   /data/user_de/0/<pkg>/cache     设备加密存储的缓存
 *   /sdcard/Android/data/<pkg>/cache  外部缓存
 * files/ 与 media/ 不在缓存范畴，绝不参与统计——那是用户数据。
 */
/* 按 UID 判断应用是否在运行：读 /proc/<pid>/status 的 Uid 行。
 * 进程名可能是 package:remote 之类的任意写法，UID 不会认错。 */
#define MAX_RUN_UIDS 4096
static int g_run_uids[MAX_RUN_UIDS];
static int g_run_uid_count = 0;
static int g_run_uids_ready = 0;

static void collect_running_uids(void) {
    DIR *d;
    struct dirent *e;
    char path[64], line[320];
    g_run_uid_count = 0;
    g_run_uids_ready = 1;
    d = opendir("/proc");
    if (!d) return;
    while ((e = readdir(d)) != NULL) {
        FILE *f;
        int uid = -1, i, found = 0;
        if (e->d_name[0] < '0' || e->d_name[0] > '9') continue;
        snprintf(path, sizeof(path), "/proc/%.32s/status", e->d_name);
        f = fopen(path, "r");
        if (!f) continue;
        while (fgets(line, sizeof(line), f)) {
            if (!strncmp(line, "Uid:", 4)) {
                uid = atoi(line + 4);
                break;
            }
        }
        fclose(f);
        if (uid < 10000) continue;
        for (i = 0; i < g_run_uid_count; i++) if (g_run_uids[i] == uid) { found = 1; break; }
        if (!found && g_run_uid_count < MAX_RUN_UIDS) g_run_uids[g_run_uid_count++] = uid;
    }
    closedir(d);
}

/* 系统共用 UID（小于 10000）的进程始终存在，按运行中处理；应用 UID 查表。 */
static int uid_is_running(int uid) {
    int i;
    if (uid < 10000) return 1;
    if (!g_run_uids_ready) collect_running_uids();
    for (i = 0; i < g_run_uid_count; i++) if (g_run_uids[i] == uid) return 1;
    return 0;
}

/* 扫描和清理都在后台进行：降低自身的 IO 与 CPU 优先级，避免和使用手机的人抢资源。 */
static void lower_priority(int background) {
#ifdef SYS_ioprio_set
    /* IOPRIO_WHO_PROCESS=1；后台任务用空闲级别 3，交互扫描用普通级别 2 的第 6 档。 */
    syscall(SYS_ioprio_set, 1, 0, background ? ((3 << 13) | 7) : ((2 << 13) | 6));
#endif
    if (nice(background ? 10 : 5) == -1) { /* 优先级调整失败不影响扫描 */ }
}

/* 白名单函数定义在文件后半部分，这里前向声明供 cache 收集阶段使用 */
static int whitelist_pkg_match(const char *pkg);
static int whitelist_path_match(const char *path);
static int resolve_user_media_root(int user_id, char *resolved, size_t cap);

/* 缓存条目：先收集再排序，保证列表按占用降序，与 UI 的"按大小排序"一致 */
typedef struct {
    char pkg[PKG_LEN];
    int uid;
    uint64_t sum, s1, s2, s3;
    char p1[PATH_LEN], p2[PATH_LEN], p3[PATH_LEN];
    int partial;   /* 该应用有目录没读完或读取出错：只禁用这一个应用，不影响其它应用 */
    int running;   /* 清理时默认跳过正在运行的应用 */
} CacheEntry;

static int cmp_cache(const void *a, const void *b) {
    const CacheEntry *x = (const CacheEntry *)a, *y = (const CacheEntry *)b;
    if (x->sum < y->sum) return 1;
    if (x->sum > y->sum) return -1;
    return strcmp(x->pkg, y->pkg);
}

/* 预算按应用计算：某个应用的缓存过大或读不出来，只跳过它，其余应用照常可以清理。
 * 只有全机总预算用完时才把整个结果标记为不完整。 */
#define PER_APP_ENTRY_BUDGET 600000L
#define CACHE_ENTRY_BUDGET 3000000L
#define CACHE_TIME_BUDGET_SECONDS 45

static int cache_budget_exhausted(void) {
    if (g_tree_entries >= CACHE_ENTRY_BUDGET ||
        (g_tree_started && time(NULL) - g_tree_started >= CACHE_TIME_BUDGET_SECONDS)) return 1;
    return 0;
}

static uint64_t cache_size_one(const char *path, int *errors, int *partial) {
    SizeInfo info;
    if (!is_dir(path)) return 0;
    if (size_path(path, 0, PER_APP_ENTRY_BUDGET, &info) != 0) { (*errors)++; return 0; }
    g_tree_entries += info.entries;
    if (info.errors > 0) (*errors)++;
    if (info.truncated) *partial = 1;
    return info.bytes;
}

static int scan_cache_entries(long min_bytes, int skip_running, CacheEntry **out) {
    int count = 0, i;
    CacheEntry *entries = calloc(MAX_APPS, sizeof(CacheEntry));
    *out = entries;
    if (!entries) return -1;
    if (!g_run_uids_ready) collect_running_uids();
    for (i = 0; i < g_app_count; i++) {
        App *a = &g_apps[i];
        CacheEntry *e;
        char p1[PATH_LEN], p2[PATH_LEN], p3[PATH_LEN], media_root[PATH_LEN];
        int android_user = a->uid >= 100000 ? a->uid / 100000 : 0;
        p3[0] = '\0';
        /* packages.list 的 dataDir 是该应用当前用户的 CE 私有目录；
         * DE 与共享存储目录按 UID 中的 Android userId 派生。
         * 外部缓存复用物理 media 根解析，避免 HyperOS 的 FUSE 别名 EACCES。 */
        int p1_len = snprintf(p1, sizeof(p1), "%.470s/cache", a->data_dir);
        int p2_len = snprintf(p2, sizeof(p2), "/data/user_de/%d/%.120s/cache", android_user, a->pkg);
        int p3_len = -1, errors = 0, partial = 0, media_status;
        uint64_t s1, s2, s3, sum;
        if (cache_budget_exhausted()) { g_tree_truncated = 1; break; }
        if (skip_running && uid_is_running(a->uid)) continue;
        if (whitelist_pkg_match(a->pkg)) continue;
        media_status = resolve_user_media_root(android_user, media_root, sizeof(media_root));
        if (media_status == 0)
            p3_len = snprintf(p3, sizeof(p3), "%.300s/Android/data/%.120s/cache", media_root, a->pkg);
        if (p1_len < 0 || (size_t)p1_len >= sizeof(p1) ||
            p2_len < 0 || (size_t)p2_len >= sizeof(p2) ||
            (media_status == 0 && (p3_len < 0 || (size_t)p3_len >= sizeof(p3)))) {
            g_err_count++;
            continue;
        }
        if (media_status == -1) g_err_count++; /* 首次探测失败；缓存的后续失败不重复计数 */
        s1 = cache_size_one(p1, &errors, &partial);
        s2 = cache_size_one(p2, &errors, &partial);
        s3 = media_status == 0 ? cache_size_one(p3, &errors, &partial) : 0;
        if (errors > 0) { partial = 1; g_err_count += errors; }
        sum = s1 + s2 + s3;
        if (sum == 0 || (min_bytes > 0 && sum < (uint64_t)min_bytes)) continue;

        e = &entries[count++];
        snprintf(e->pkg, sizeof(e->pkg), "%.150s", a->pkg);
        e->uid = a->uid;
        e->sum = sum; e->s1 = s1; e->s2 = s2; e->s3 = s3;
        snprintf(e->p1, sizeof(e->p1), "%s", p1);
        snprintf(e->p2, sizeof(e->p2), "%s", p2);
        snprintf(e->p3, sizeof(e->p3), "%s", p3);
        e->partial = partial;
        e->running = uid_is_running(a->uid);
    }
    return count;
}

static int cmd_cache(long min_bytes, int skip_running, int limit, int offset) {
    CacheEntry *entries = NULL;
    uint64_t total_all = 0, cleanable = 0;
    int count, i, begin, emitted, partial_apps = 0;
    tree_budget_reset();
    g_err_count = 0;
    if (load_packages() < 0) return 2;
    count = scan_cache_entries(min_bytes, skip_running, &entries);
    if (count < 0 || !entries) { fprintf(stderr, "ERR oom\n"); free(entries); return 2; }
    g_tree_truncated = g_tree_truncated || cache_budget_exhausted();

    qsort(entries, count, sizeof(CacheEntry), cmp_cache);
    for (i = 0; i < count; i++) {
        total_all += entries[i].sum;
        if (entries[i].partial) partial_apps++;
        else cleanable += entries[i].sum;
    }

    printf("{\"ok\":true,\"scanned_apps\":%d,\"total_size\":%llu,\"cleanable_size\":%llu,\"matched\":%d,\"partial_apps\":%d,\"scanned_entries\":%ld,\"truncated\":%s,\"items\":[",
           g_app_count, (unsigned long long)total_all, (unsigned long long)cleanable, count, partial_apps,
           g_tree_entries, g_tree_truncated ? "true" : "false");
    begin = (offset <= 0) ? 0 : (offset >= count ? count : offset);
    emitted = (limit > 0 && limit < count - begin) ? limit : (count - begin);
    for (i = begin; i < begin + emitted; i++) {
        CacheEntry *e = &entries[i];
        if (i > begin) putchar(',');
        printf("{\"package\":");
        json_str(e->pkg);
        printf(",\"uid\":%d,\"size\":%llu,\"size_data\":%llu,\"size_de\":%llu,\"size_external\":%llu",
               e->uid, (unsigned long long)e->sum, (unsigned long long)e->s1,
               (unsigned long long)e->s2, (unsigned long long)e->s3);
        printf(",\"paths\":[");
        int pf = 1;
        if (e->s1) { json_str(e->p1); pf = 0; }
        if (e->s2) { if (!pf) putchar(','); json_str(e->p2); pf = 0; }
        if (e->s3) { if (!pf) putchar(','); json_str(e->p3); }
        printf("],\"category\":\"app_cache\",\"risk\":\"L1\",\"partial\":%s,\"running\":%s,\"cleanup_allowed\":%s}",
               e->partial ? "true" : "false", e->running ? "true" : "false",
               e->partial ? "false" : "true");
    }
    printf("],\"errors\":%ld}\n", g_err_count);
    free(entries);
    return 0;
}

static int cmd_dir(const char *path) {
    tree_budget_reset();
    g_err_count = 0;
    if (!is_dir(path)) {
        fprintf(stderr, "ERR not a directory: %s\n", path);
        return 3;
    }
    uint64_t sz = dir_size(path, 0);
    printf("{\"ok\":true,\"path\":");
    json_str(path);
    printf(",\"size\":%llu,\"scanned_entries\":%ld,\"truncated\":%s,\"errors\":%ld}\n",
           (unsigned long long)sz, g_tree_entries, g_tree_truncated ? "true" : "false", g_err_count);
    return 0;
}

/*
 * 卸载残留候选。
 * 依据：Android/data 与 Android/obb 下存在目录、但当前 packages.list 里没有对应包名。
 * 注意这只是"候选"：目录名可能是共享 UID 应用的子目录、或是用户自建目录，
 * 所以 risk 标 L3，cleanup_allowed=false，必须人工确认。
 */
static int resolve_shared_scan_root(const char *root, char *resolved, size_t cap);

/* 目录名看起来像包名：只含字母、数字、下划线和点，并且至少有一个点。 */
static int looks_like_package(const char *name) {
    int dot = 0;
    const char *p;
    if (!name[0]) return 0;
    for (p = name; *p; p++) {
        if (*p == '.') dot = 1;
        else if (!((*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z') ||
                   (*p >= '0' && *p <= '9') || *p == '_')) return 0;
    }
    return dot;
}

static int cmd_corpse(void) {
    tree_budget_reset();
    g_err_count = 0;
    if (load_packages() < 0) return 2;

    /* 与 APK/重复文件/空间扫描使用同一共享存储根解析逻辑。
       部分 HyperOS 版本的 /sdcard FUSE 别名会对 root 返回 EACCES，
       因此优先使用可直接访问的 /data/media/0。 */
    char shared_root[PATH_LEN];
    if (resolve_shared_scan_root("/sdcard", shared_root, sizeof(shared_root)) != 0) {
        fprintf(stderr, "ERR inaccessible shared-storage root for residue scan: %s\n",
            strerror(errno));
        return 1;
    }
    char roots_buf[5][PATH_LEN];
    static const char *kinds[5] = {"external_data", "external_data", "external_media", "private_data", "de_data"};
    int n0 = snprintf(roots_buf[0], sizeof(roots_buf[0]), "%s/Android/data", shared_root);
    int n1 = snprintf(roots_buf[1], sizeof(roots_buf[1]), "%s/Android/obb", shared_root);
    int n2 = snprintf(roots_buf[2], sizeof(roots_buf[2]), "%s/Android/media", shared_root);
    int n3 = snprintf(roots_buf[3], sizeof(roots_buf[3]), "/data/user/0");
    int n4 = snprintf(roots_buf[4], sizeof(roots_buf[4]), "/data/user_de/0");
    if (n0 < 0 || (size_t)n0 >= sizeof(roots_buf[0]) ||
        n1 < 0 || (size_t)n1 >= sizeof(roots_buf[1]) ||
        n2 < 0 || (size_t)n2 >= sizeof(roots_buf[2]) ||
        n3 < 0 || (size_t)n3 >= sizeof(roots_buf[3]) ||
        n4 < 0 || (size_t)n4 >= sizeof(roots_buf[4])) return 1;
    const char *roots[5] = {roots_buf[0], roots_buf[1], roots_buf[2], roots_buf[3], roots_buf[4]};
    printf("{\"ok\":true,\"candidates\":[");
    int first = 1;
    for (int r = 0; r < 5; r++) {
        DIR *d = opendir(roots[r]);
        if (!d) {
            /* 不存在属于正常情况；权限或 I/O 错误必须暴露，不能伪装成无残留。 */
            if (errno != ENOENT && errno != ENOTDIR) g_err_count++;
            continue;
        }
        struct dirent *e;
        while ((e = readdir(d)) != NULL) {
            if (tree_budget_exhausted()) break;
            g_tree_entries++;
            if (e->d_name[0] == '.') continue;
            /* 应用私有目录只收包名样式的条目，避免把系统自己建立的目录当成残留。 */
            if (r >= 3 && !looks_like_package(e->d_name)) continue;
            if (find_app(e->d_name)) continue;   /* 应用还在，跳过 */
            char full[PATH_LEN];
            int written = snprintf(full, sizeof(full), "%s/%s", roots[r], e->d_name);
            if (written < 0 || (size_t)written >= sizeof(full)) {
                g_err_count++;
                continue;
            }
            if (!is_dir(full) || is_symlink(full)) continue;
            uint64_t sz = dir_size(full, 0);
            if (sz == 0) continue; /* 已清空的残留根目录不再重复展示 */
            if (!first) putchar(',');
            first = 0;
            printf("{\"path\":");
            json_str(full);
            printf(",\"kind\":\"%s\"", kinds[r]);
            /* 体积分级：大目录很可能是游戏预下载/资源包，删了要重新下载几十 GB，
               单独标 L4 并给出原因，前端默认不勾选。 */
            const char *risk = "L3";
            const char *note = "应用已卸载，可能是遗留数据";
            if (sz > 2ULL * 1024 * 1024 * 1024) {
                risk = "L4";
                note = "超过 2GB，多半是游戏预下载或资源包，删掉需重新下载";
            } else if (sz > 512ULL * 1024 * 1024) {
                risk = "L4";
                note = "超过 512MB，可能是预加载内容，确认后再清理";
            }
            if (r >= 3) note = "应用已卸载后留下的私有数据目录";
            printf(",\"size\":%llu,\"category\":\"uninstalled_leftover\",\"risk\":\"%s\",\"note\":",
                   (unsigned long long)sz, risk);
            json_str(note);
            printf(",\"cleanup_allowed\":false,\"manual_confirm_only\":true}");
        }
        closedir(d);
    }
    printf("],\"scanned_entries\":%ld,\"truncated\":%s,\"errors\":%ld}\n",
           g_tree_entries, g_tree_truncated ? "true" : "false", g_err_count);
    return 0;
}

/*
 * 品牌检测.
 *
 * 清理规则不能长成"只有小米能用"的样子：不同 ROM 的日志目录、临时文件、
 * 缓存位置差别很大，所以这里统一从 build.prop 读出身份，让上层按 brand
 * 选择规则表，而不是在每个函数里写 if (小米)。
 *
 * 取值优先级：ro.product.brand 是厂商短名（xiaomi/huawei/oppo/vivo...），
 * ro.product.manufacturer 兜底，两者都缺时标 unknown，绝不猜。
 */
/*
 * 读系统属性。
 *
 * 产品身份（brand/manufacturer/model）不一定在 /system/build.prop 里：
 * 小米把它们放在 /product、/vendor 或由 init 覆写，所以文件读不到时回退 getprop。
 * 两条路都失败才算 unknown，不编造。
 */
static int read_prop_file(const char *file, const char *key, char *out, size_t n) {
    FILE *f = fopen(file, "r");
    if (!f) return -1;
    char line[512];
    size_t klen = strlen(key);
    int found = -1;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, key, klen) == 0 && line[klen] == '=') {
            char *v = line + klen + 1;
            char *nl = strpbrk(v, "\r\n");
            if (nl) *nl = '\0';
            snprintf(out, n, "%s", v);
            found = 0;
            break;
        }
    }
    fclose(f);
    return found;
}

static int read_prop(const char *key, char *out, size_t n) {
    static const char *files[] = {
        "/system/build.prop",
        "/product/build.prop",
        "/vendor/build.prop",
        "/system/etc/build.prop",
        "/system/etc/prop.default",
        "/odm/build.prop",
    };
    for (size_t i = 0; i < sizeof(files) / sizeof(files[0]); i++) {
        if (read_prop_file(files[i], key, out, n) == 0 && out[0]) return 0;
    }
    char cmd[256];
    snprintf(cmd, sizeof(cmd), "getprop %s 2>/dev/null", key);
    FILE *p = popen(cmd, "r");
    if (p) {
        char buf[256] = {0};
        if (fgets(buf, sizeof(buf), p)) {
            char *nl = strpbrk(buf, "\r\n");
            if (nl) *nl = '\0';
            if (buf[0]) {
                snprintf(out, n, "%s", buf);
                pclose(p);
                return 0;
            }
        }
        pclose(p);
    }
    return -1;
}

static int cmd_brand(void) {
    char brand[64] = "unknown", manuf[64] = "unknown";
    char model[96] = "unknown", rel[32] = "unknown", sdk[16] = "unknown";
    read_prop("ro.product.brand", brand, sizeof(brand));
    read_prop("ro.product.manufacturer", manuf, sizeof(manuf));
    read_prop("ro.product.model", model, sizeof(model));
    read_prop("ro.build.version.release", rel, sizeof(rel));
    read_prop("ro.build.version.sdk", sdk, sizeof(sdk));

    /* 厂商归一化后供规则表匹配 */
    char vendor[32];
    detect_vendor(vendor, sizeof(vendor));

    printf("{\"brand\":");
    json_str(brand);
    printf(",\"manufacturer\":");
    json_str(manuf);
    printf(",\"model\":");
    json_str(model);
    printf(",\"vendor\":");
    json_str(vendor);
    printf(",\"android\":");
    json_str(rel);
    printf(",\"sdk\":");
    json_str(sdk);
    printf("}\n");
    return 0;
}


/* ---------- 系统垃圾（规则驱动） ---------- */

#define RULE_LINE 1024
#define DEFAULT_RULES "/data/adb/modules/Clear_Rubbish/engine/rules/system_paths.conf"


/* 收集规则文件中指定段落的行 */
typedef struct { char path[PATH_LEN]; char risk[8]; char desc[128]; } Rule;
static Rule g_rules[256];
static int g_rule_count = 0;

static int load_rules(const char *file, const char *vendor) {
    FILE *f = fopen(file, "r");
    if (!f) { fprintf(stderr, "ERR open rules: %s: %s\n", file, strerror(errno)); return -1; }
    char line[RULE_LINE];
    char sec[32] = "";
    int in_active = 0;
    g_rule_count = 0;
    while (fgets(line, sizeof(line), f)) {
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '#' || *p == '\n' || *p == '\0') continue;
        if (*p == '[') {
            char *end = strchr(p, ']');
            if (!end) continue;
            *end = '\0';
            snprintf(sec, sizeof(sec), "%s", p + 1);
            /* 只启用 common / 本机 vendor / apps 三段 */
            in_active = (!strcmp(sec, "common") || !strcmp(sec, "apps") ||
                         (vendor && !strcmp(sec, vendor)));
            continue;
        }
        if (!in_active) continue;
        /* 路径|风险|说明 */
        char *bar1 = strchr(p, '|');
        if (!bar1) continue;
        *bar1 = '\0';
        char *risk = bar1 + 1;
        char *bar2 = strchr(risk, '|');
        char *desc = "";
        if (bar2) { *bar2 = '\0'; desc = bar2 + 1; }
        char *nl = strpbrk(desc, "\r\n");
        if (nl) *nl = '\0';
        if (g_rule_count >= 256) break;
        Rule *r = &g_rules[g_rule_count];
        snprintf(r->path, sizeof(r->path), "%.500s", p);
        snprintf(r->risk, sizeof(r->risk), "%s", risk);
        snprintf(r->desc, sizeof(r->desc), "%s", desc);
        g_rule_count++;
    }
    fclose(f);
    return g_rule_count;
}

/* 一条系统规则展开后的具体目录：带通配符的规则会对应多条。 */
typedef struct {
    char path[PATH_LEN];
    uint64_t size;
    int rule;
} SysMatch;
#define SYSMATCH_MAX 4096
static SysMatch g_sysmatches[SYSMATCH_MAX];
static int g_sysmatch_count = 0;

static void sys_match_add(const char *path, uint64_t size, int rule) {
    SysMatch *m;
    if (g_sysmatch_count >= SYSMATCH_MAX) return;
    m = &g_sysmatches[g_sysmatch_count++];
    snprintf(m->path, sizeof(m->path), "%.500s", path);
    m->size = size;
    m->rule = rule;
}

static int g_expanding_rule = -1;

/* 展开一级通配：把星号前的父目录列出来逐个拼接。每条命中的具体路径都记入 g_sysmatches。 */
static void expand_and_scan(const char *pattern, uint64_t *total, int *hits) {
    const char *star = strchr(pattern, '*');
    if (!star) {
        if (is_dir(pattern)) {
            int errors = 0, partial = 0;
            uint64_t sz = cache_size_one(pattern, &errors, &partial);
            if (errors || partial) g_err_count++;
            if (sz > 0) {
                sys_match_add(pattern, sz, g_expanding_rule);
                *total += sz; (*hits)++;
            }
        }
        return;
    }
    /* 取 '*' 前最后一个 '/' 作为父目录，段内模式用 name_matchi 匹配真实条目名 */
    char parent[PATH_LEN], seg_pat[DEEP_NAME_MAX];
    const char *seg_start, *seg_end;
    size_t plen = (size_t)(star - pattern), slen;
    while (plen > 0 && pattern[plen - 1] != '/') plen--;
    if (plen == 0) return;
    snprintf(parent, sizeof(parent), "%.*s", (int)(plen > 1 ? plen - 1 : 1), pattern);
    seg_start = pattern + plen;
    seg_end = strchr(seg_start, '/');
    slen = seg_end ? (size_t)(seg_end - seg_start) : strlen(seg_start);
    if (slen == 0 || slen >= sizeof(seg_pat)) return;
    memcpy(seg_pat, seg_start, slen);
    seg_pat[slen] = '\0';
    DIR *d = opendir(parent);
    if (!d) return;
    struct dirent *e;
    char full[PATH_LEN * 2];
    while ((e = readdir(d)) != NULL) {
        int flen;
        struct stat st;
        if (e->d_name[0] == '.') continue;
        if (!name_matchi(seg_pat, e->d_name)) continue;
        if (seg_end) flen = snprintf(full, sizeof(full), "%s/%s%s", parent, e->d_name, seg_end);
        else flen = snprintf(full, sizeof(full), "%s/%s", parent, e->d_name);
        if (flen <= 0 || (size_t)flen >= sizeof(full)) continue;
        if (lstat(full, &st) != 0 || S_ISLNK(st.st_mode)) continue;
        if (S_ISDIR(st.st_mode)) {
            int errors = 0, partial = 0;
            uint64_t sz = cache_size_one(full, &errors, &partial);
            if (errors || partial) g_err_count++;
            if (sz > 0) {
                sys_match_add(full, sz, g_expanding_rule);
                *total += sz; (*hits)++;
            }
        } else if (S_ISREG(st.st_mode) && st.st_size > 0) {
            sys_match_add(full, (uint64_t)st.st_size, g_expanding_rule);
            *total += (uint64_t)st.st_size; (*hits)++;
        }
    }
    closedir(d);
}
static int path_is_allowed(const char *path);
static int load_whitelist(const char *file);
static int restore_target_allowed(const char *path);

/* 规则路径是否匹配一个具体路径：段与段比较，* 匹配一级目录名中的任意字符。 */
static int pattern_match_path(const char *pattern, const char *path) {
    char pr[PATH_LEN * 2], pp[PATH_LEN * 2];
    char rs[DEEP_SEGS_MAX][DEEP_NAME_MAX], ps[48][DEEP_NAME_MAX];
    int rn, pn;
    snprintf(pr, sizeof(pr), "%.1023s", pattern);
    snprintf(pp, sizeof(pp), "%.1023s", path);
    rn = split_segments(pr, rs, DEEP_SEGS_MAX);
    pn = split_segments(pp, ps, 48);
    if (rn <= 0 || pn <= 0) return 0;
    return segs_match(rs, rn, (const char (*)[DEEP_NAME_MAX])ps, pn);
}

/* 这些位置即使写进规则表也不允许清理：删掉会破坏 Root 环境、应用安装或系统配置。
 * 规则表里明确列出的少数系统日志位置除外。 */
static int system_forbidden(const char *path) {
    static const char *allow_exact[] = {"/data/system/dropbox", "/data/misc/logd", NULL};
    static const char *forbidden_exact[] = {"/cache", "/data/log", NULL};
    static const char *forbidden_prefix[] = {
        "/data/adb", "/data/app", "/data/dalvik-cache", "/data/system", "/data/misc", NULL
    };
    char copy[PATH_LEN * 2], segs[48][DEEP_NAME_MAX];
    int i, n;
    for (i = 0; allow_exact[i]; i++)
        if (!strcmp(path, allow_exact[i])) return 0;
    for (i = 0; forbidden_exact[i]; i++)
        if (!strcmp(path, forbidden_exact[i])) return 1;
    for (i = 0; forbidden_prefix[i]; i++) {
        size_t l = strlen(forbidden_prefix[i]);
        if (!strncmp(path, forbidden_prefix[i], l) && (path[l] == '\0' || path[l] == '/')) return 1;
    }
    snprintf(copy, sizeof(copy), "%s", path);
    n = split_segments(copy, segs, 48);
    for (i = 0; i < n; i++)
        if (strcasestr(segs[i], "database") || !strcasecmp(segs[i], "shared_prefs") ||
            !strcasecmp(segs[i], "no_backup") || !strcasecmp(segs[i], "nt_db")) return 1;
    return 0;
}

/* 清理执行时核对：路径必须正好是规则表里 L1/L2 规则（含通配展开）指向的位置。 */
static int system_rule_allows(const char *path) {
    int i;
    if (g_rule_count <= 0) return 0;
    if (system_forbidden(path) || whitelist_path_match(path)) return 0;
    for (i = 0; i < g_rule_count; i++) {
        const Rule *r = &g_rules[i];
        if (strcmp(r->risk, "L1") && strcmp(r->risk, "L2")) continue;
        if (pattern_match_path(r->path, path)) return 1;
    }
    return 0;
}

static int cmp_sysmatch(const void *a, const void *b) {
    const SysMatch *x = (const SysMatch *)a, *y = (const SysMatch *)b;
    if (x->size < y->size) return 1;
    if (x->size > y->size) return -1;
    return strcmp(x->path, y->path);
}

/* 系统垃圾扫描。L1/L2 规则命中的具体目录可以清理；L3 只展示。
 * 引擎自带的规则表是受信数据，所以规则里的精确路径本身就是允许名单。 */
static int cmd_system(const char *rules_file, const char *whitelist_file) {
    char vendor[32];
    uint64_t total = 0, cleanable = 0;
    int n, i, first = 1;
    tree_budget_reset();
    g_err_count = 0;
    detect_vendor(vendor, sizeof(vendor));

    if (load_whitelist(whitelist_file) < 0) {
        printf("{\"ok\":false,\"error\":\"whitelist_invalid\"}\n");
        return 2;
    }
    n = load_rules(rules_file, vendor);
    if (n < 0) return 2;

    g_sysmatch_count = 0;
    for (i = 0; i < g_rule_count; i++) {
        Rule *r = &g_rules[i];
        if (!strcmp(r->risk, "L4")) continue;   /* 保护项不参与扫描输出 */
        g_expanding_rule = i;
        int hits = 0;
        expand_and_scan(r->path, &total, &hits);
    }
    qsort(g_sysmatches, g_sysmatch_count, sizeof(SysMatch), cmp_sysmatch);

    printf("{\"ok\":true,\"vendor\":");
    json_str(vendor);
    printf(",\"rules\":%d,\"total_size\":%llu,\"items\":[", n, (unsigned long long)total);
    for (i = 0; i < g_sysmatch_count; i++) {
        SysMatch *m = &g_sysmatches[i];
        const Rule *r = &g_rules[m->rule];
        int cleanup_allowed = (!strcmp(r->risk, "L1") || !strcmp(r->risk, "L2")) &&
            !whitelist_path_match(m->path) && !system_forbidden(m->path);
        if (cleanup_allowed) cleanable += m->size;
        if (!first) putchar(',');
        first = 0;
        printf("{\"path\":");
        json_str(m->path);
        printf(",\"size\":%llu,\"hits\":1,\"risk\":", (unsigned long long)m->size);
        json_str(r->risk);
        printf(",\"desc\":");
        json_str(r->desc);
        printf(",\"category\":\"system_junk\",\"cleanup_allowed\":%s}",
               cleanup_allowed ? "true" : "false");
    }
    printf("],\"cleanable_size\":%llu,\"errors\":%ld}\n", (unsigned long long)cleanable, g_err_count);
    return 0;
}


/* ---------- 清理执行器 ---------- */
/*
 * 与扫描彻底分离：这里不产生任何候选，只处理调用方明确递过来的路径，
 * 而且每一条都要过五道检查才允许动手：
 *   1. 绝对路径，不含 .. / 引号 / 反引号 / 管道符
 *   2. 落在允许清理的根目录内（缓存根 + 规则表里的系统垃圾路径）
 *   3. 逐级检查没有符号链接（防止 /data/user/0/x/cache -> ../.. 逃逸）
 *   4. 不在保护清单里
 *   5. 目标存在且是目录或普通文件
 * 缓存路径还会取出包名，再核对一次包名型白名单。
 * 默认 dry-run，必须显式 --apply 才真正删除。删除目录时清空内容但保留目录本身，
 * 免得应用下次启动因为缓存目录缺失而重建失败。
 */

/* 这里只列出已确认可作为清理候选的系统日志子目录。
 * 应用私有目录不在此列表中，必须通过下方精确 cache 路径校验。
 * 不允许把 /cache、/data/log、/data/user/0 等父目录作为递归清理根。
 */
static const char *g_allowed_roots[] = {
    /* Exact log roots: cleaning empties their contents but preserves the root. */
    "/data/anr",
    "/data/tombstones",
    "/data/vendor/log",
    "/data/miui/logs",
    "/data/miui/debug_log",
    "/data/oppo/log",
    "/data/oplus/log",
    "/data/vivo/log",
    "/data/log/hwlog",
    "/data/hwlog",
    "/data/log/dumpstate",
    "/storage/emulated/0/MIUI/debug_log",
    "/storage/emulated/0/MIUI/log",
};
#define ALLOWED_ROOT_COUNT ((int)(sizeof(g_allowed_roots)/sizeof(g_allowed_roots[0])))

static const char *g_protected_prefix[] = {
    "/data/system",
    "/data/misc",
    "/data/adb",
    "/data/app",
    "/data/dalvik-cache",
    "/data/data/com.tencent.mm/MicroMsg",
    "/data/user/0/com.tencent.mm/MicroMsg",
    /* QQ 只保护聊天数据库所在的目录。以前把整个 QQ 目录都列为保护范围，
       结果 QQ 的 cache 目录在列表里显示为可清理，执行时却被拦截。 */
    "/data/data/com.tencent.mobileqq/databases",
    "/data/user/0/com.tencent.mobileqq/databases",
    "/data/data/com.tencent.mobileqq/files/nt_databases",
    "/data/user/0/com.tencent.mobileqq/files/nt_databases",
    "/data/media/0/DCIM",
    "/data/media/0/Pictures",
    "/data/media/0/Movies",
    "/data/media/0/Documents",
    "/storage/emulated/0/DCIM",
    "/storage/emulated/0/Pictures",
    "/storage/emulated/0/Movies",
    "/storage/emulated/0/Documents",
};
#define PROTECTED_COUNT ((int)(sizeof(g_protected_prefix)/sizeof(g_protected_prefix[0])))

/* 逐级检查符号链接；返回 1 表示发现软链（应拒绝） */
/*
 * 系统标准挂载别名本身就是符号链接（/sdcard、/storage/emulated、/data/user），
 * 这些不是逃逸，放行；其余任何一级出现软链都视为不可信。
 */
static const char *g_symlink_known[] = {
    "/sdcard", "/storage/emulated", "/storage/self", "/data/user", "/data/data", "/data/user/0",
};
#define SYMLINK_KNOWN_COUNT ((int)(sizeof(g_symlink_known)/sizeof(g_symlink_known[0])))

static int symlink_is_known(const char *p) {
    for (int i = 0; i < SYMLINK_KNOWN_COUNT; i++)
        if (!strcmp(p, g_symlink_known[i])) return 1;
    return 0;
}

static int path_has_symlink(const char *path) {
    char buf[PATH_LEN * 2];
    snprintf(buf, sizeof(buf), "%s", path);
    for (char *p = buf + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            struct stat st;
            if (lstat(buf, &st) == 0 && S_ISLNK(st.st_mode) && !symlink_is_known(buf)) return 1;
            *p = '/';
        }
    }
    struct stat st;
    if (lstat(buf, &st) == 0 && S_ISLNK(st.st_mode) && !symlink_is_known(buf)) return 1;
    return 0;
}

/* 通用段保护：这些名字作为路径段出现就一律拒绝（含末尾无斜杠的情况） */
static const char *g_protected_segment[] = {
    "MicroMsg",
    "databases",
    "shared_prefs",
    "app_webview",
    "files",        /* 应用私有 files 永远是用户数据，不是缓存 */
    "no_backup",
    "app_flutter",
    "code_cache",   /* 代码缓存不进基础缓存自动清理，仅在开启深度清理时按深度规则处理 */
};
#define PROTECTED_SUBSTR_COUNT ((int)(sizeof(g_protected_segment)/sizeof(g_protected_segment[0])))

/* 判断 path 中是否出现某个完整路径段（不区分大小写，适配 Android 大小写不敏感共享存储） */
static int has_segment(const char *path, const char *seg) {
    size_t sl = strlen(seg);
    const char *p = path;
    if (sl == 0) return 0;
    while (*p) {
        const char *slash = strchr(p, '/');
        size_t len = slash ? (size_t)(slash - p) : strlen(p);
        if (len == sl && strncasecmp(p, seg, sl) == 0) return 1;
        if (!slash) break;
        p = slash + 1;
    }
    return 0;
}

/* 统一词法规范化：折叠 //、去末尾 /、拒绝 . / .. 段；
 * map_aliases 非 0 时将 /data/data、/sdcard、/storage/emulated/<uid> 统一映射为物理路径供白名单/保护比较。
 * 返回 0 成功，-1 非法或超长。 */
static int canonicalize_lexical_path(const char *in, char *out, size_t cap, int map_aliases) {
    char tmp[PATH_LEN * 2];
    size_t w = 0;
    const char *p = in;
    if (!in || in[0] != '/' || cap < 2) return -1;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *seg = p;
        while (*p && *p != '/') p++;
        size_t slen = (size_t)(p - seg);
        if ((slen == 1 && seg[0] == '.') || (slen == 2 && seg[0] == '.' && seg[1] == '.'))
            return -1;
        if (w + 1 + slen >= sizeof(tmp)) return -1;
        tmp[w++] = '/';
        memcpy(tmp + w, seg, slen);
        w += slen;
    }
    if (w == 0) { tmp[w++] = '/'; }
    tmp[w] = '\0';
    if (map_aliases) {
        if (!strncmp(tmp, "/data/data", 10) && (tmp[10] == '/' || tmp[10] == '\0')) {
            int n = snprintf(out, cap, "/data/user/0%s", tmp + 10);
            return (n > 0 && (size_t)n < cap) ? 0 : -1;
        }
        if (!strncmp(tmp, "/sdcard", 7) && (tmp[7] == '/' || tmp[7] == '\0')) {
            int n = snprintf(out, cap, "/data/media/0%s", tmp + 7);
            return (n > 0 && (size_t)n < cap) ? 0 : -1;
        }
        if (!strncmp(tmp, "/storage/emulated/", 18)) {
            const char *uend = NULL;
            const char *u = tmp + 18;
            if (*u >= '0' && *u <= '9') {
                uend = u;
                while (*uend >= '0' && *uend <= '9') uend++;
                if (*uend == '/' || *uend == '\0') {
                    int n = snprintf(out, cap, "/data/media/%.*s%s", (int)(uend - u), u, uend);
                    return (n > 0 && (size_t)n < cap) ? 0 : -1;
                }
            }
        }
    }
    if (w + 1 > cap) return -1;
    memcpy(out, tmp, w + 1);
    return 0;
}

/* ---------- 白名单 ---------- */
/*
 * 白名单之前只在界面显示数量，清理链路根本没读它。这里补上：
 *   以 / 开头的条目按路径前缀匹配
 *   其余条目按包名匹配（命中则整个应用的缓存都不动）
 * 任何一条命中都拒绝删除。
 */
#define MAX_WL 1024
static char g_wl_paths[MAX_WL][PATH_LEN];
static int g_wl_path_count = 0;
static char g_wl_pkgs[MAX_WL][PKG_LEN];
static int g_wl_pkg_count = 0;

/* 返回 0 表示白名单可用（文件不存在/无条目时由调用方显式传入 NULL 表示空名单）。
 * 打不开、读失败、超长或条目超过上限都返回 -1，所有清理/隔离命令必须据此拒绝执行。 */
static int load_whitelist(const char *file) {
    g_wl_path_count = 0;
    g_wl_pkg_count = 0;
    if (!file) return 0;
    FILE *f = fopen(file, "r");
    if (!f) {
        fprintf(stderr, "ERR whitelist_invalid: cannot open %s: %s\n", file, strerror(errno));
        return -1;
    }
    char *line = NULL;
    size_t line_cap = 0;
    ssize_t line_len;
    int rc = 0;
    while ((line_len = getline(&line, &line_cap, f)) >= 0) {
        char *p = line;
        if (line_len > 0 && line[line_len - 1] == '\n') line[--line_len] = '\0';
        while (*p == ' ' || *p == '\t') p++;
        char *nl = strpbrk(p, "\r\n");
        if (nl) *nl = '\0';
        size_t len = strlen(p);
        while (len > 0 && (p[len - 1] == ' ' || p[len - 1] == '\t')) p[--len] = '\0';
        if (!*p || *p == '#') continue;
        if (len >= PATH_LEN) {
            fprintf(stderr, "ERR whitelist_invalid: entry too long\n");
            rc = -1;
            break;
        }
        if (*p == '/') {
            /* 去掉末尾常见通配符（如 /sdcard/.neoplayer_private 或 /data/media/0 后的星号），
             * 让前缀白名单能按用户预期生效。 */
            while (len > 1 && (p[len - 1] == '*' || p[len - 1] == '/')) {
                if (p[len - 1] == '*') p[--len] = '\0';
                else if (len > 1 && p[len - 1] == '/') p[--len] = '\0';
                else break;
            }
            if (g_wl_path_count >= MAX_WL || len >= PATH_LEN) {
                fprintf(stderr, "ERR whitelist_invalid: too many path entries\n");
                rc = -1;
                break;
            }
            snprintf(g_wl_paths[g_wl_path_count], PATH_LEN, "%s", p);
            g_wl_path_count++;
        } else if (*p == '.' && p[1] != '\0' && p[1] != '.' && !strchr(p, '/')) {
            /* 根目录隐藏文件夹名（如 .neoplayer_private）自动按共享存储根目录路径加入白名单 */
            if (g_wl_path_count >= MAX_WL ||
                strlen(p) + strlen("/data/media/0/") >= PATH_LEN) {
                fprintf(stderr, "ERR whitelist_invalid: too many path entries\n");
                rc = -1;
                break;
            }
            snprintf(g_wl_paths[g_wl_path_count], PATH_LEN, "/data/media/0/%s", p);
            g_wl_path_count++;
        } else {
            if (g_wl_pkg_count >= MAX_WL || len >= PKG_LEN) {
                fprintf(stderr, "ERR whitelist_invalid: too many package entries\n");
                rc = -1;
                break;
            }
            snprintf(g_wl_pkgs[g_wl_pkg_count], PKG_LEN, "%s", p);
            g_wl_pkg_count++;
        }
    }
    if (rc == 0 && ferror(f)) {
        fprintf(stderr, "ERR whitelist_invalid: read error\n");
        rc = -1;
    }
    free(line);
    if (fclose(f) != 0 && rc == 0) {
        fprintf(stderr, "ERR whitelist_invalid: close error\n");
        rc = -1;
    }
    if (rc < 0) {
        g_wl_path_count = 0;
        g_wl_pkg_count = 0;
    }
    return rc;
}

/* /data/data/<包名> 与 /data/user/0/<包名> 是同一个目录。比较前统一成 /data/user/0，
 * 这样用户按任意一种写法填写的白名单都能生效。 */
static void canon_app_path(const char *path, char *out, size_t cap) {
    if (canonicalize_lexical_path(path, out, cap, 1) != 0)
        snprintf(out, cap, "%.1020s", path ? path : "");
}

static int whitelist_path_match(const char *path) {
    char canon[PATH_LEN * 2], wcanon[PATH_LEN * 2];
    int is_shared;
    if (g_wl_path_count == 0) return 0;
    canon_app_path(path, canon, sizeof(canon));
    is_shared = (strncmp(canon, "/data/media/", 12) == 0);
    for (int i = 0; i < g_wl_path_count; i++) {
        size_t l;
        canon_app_path(g_wl_paths[i], wcanon, sizeof(wcanon));
        l = strlen(wcanon);
        if (l == 0) continue;
        if (l == 1 && wcanon[0] == '/') {
            if (canon[0] == '/') return 1;
            continue;
        }
        if (is_shared) {
            if (strncasecmp(canon, wcanon, l) == 0 && (canon[l] == '\0' || canon[l] == '/'))
                return 1;
        } else {
            if (strncmp(canon, wcanon, l) == 0 && (canon[l] == '\0' || canon[l] == '/'))
                return 1;
        }
    }
    return 0;
}

static int whitelist_pkg_match(const char *pkg) {
    for (int i = 0; i < g_wl_pkg_count; i++)
        if (!strcmp(g_wl_pkgs[i], pkg)) return 1;
    return 0;
}

/* 应用私有目录只允许精确的 cache 子目录，不能接受其父目录、
 * cache 的上级目录、code_cache 或任意自定义子目录。
 */
static int numeric_segment(const char *start, const char **end_out) {
    const char *p = start;
    if (*p < '0' || *p > '9') return 0;
    while (*p >= '0' && *p <= '9') p++;
    if (end_out) *end_out = p;
    return 1;
}

static int exact_user_pkg_cache(const char *path, const char *root) {
    size_t n = strlen(root);
    if (strncmp(path, root, n) != 0) return 0;
    const char *user_end = NULL;
    if (!numeric_segment(path + n, &user_end) || *user_end != '/') return 0;
    const char *pkg = user_end + 1;
    const char *slash = strchr(pkg, '/');
    if (!slash || slash == pkg || strcmp(slash, "/cache") != 0) return 0;
    return 1;
}

static int exact_shared_user_cache(const char *path, const char *root) {
    size_t n = strlen(root);
    if (strncmp(path, root, n) != 0) return 0;
    const char *user_end = NULL;
    if (!numeric_segment(path + n, &user_end) || *user_end != '/') return 0;
    static const char middle[] = "/Android/data/";
    if (strncmp(user_end, middle, sizeof(middle) - 1) != 0) return 0;
    const char *pkg = user_end + sizeof(middle) - 1;
    const char *slash = strchr(pkg, '/');
    if (!slash || slash == pkg || strcmp(slash, "/cache") != 0) return 0;
    return 1;
}

static int is_exact_app_cache_path(const char *path) {
    return exact_user_pkg_cache(path, "/data/user/") ||
           exact_user_pkg_cache(path, "/data/user_de/");
}

static int exact_pkg_cache(const char *path, const char *root) {
    size_t n = strlen(root);
    if (strncmp(path, root, n) != 0) return 0;
    const char *pkg = path + n;
    const char *slash = strchr(pkg, '/');
    return slash && slash != pkg && strcmp(slash, "/cache") == 0;
}

static int is_exact_shared_cache_path(const char *path) {
    return exact_shared_user_cache(path, "/data/media/") ||
           exact_shared_user_cache(path, "/storage/emulated/") ||
           exact_pkg_cache(path, "/sdcard/Android/data/");
}

static int is_manual_corpse_path(const char *path) {
    static const char *roots[] = {"/sdcard/Android/data/", "/sdcard/Android/obb/", "/sdcard/Android/media/",
        "/storage/emulated/0/Android/data/", "/storage/emulated/0/Android/obb/", "/storage/emulated/0/Android/media/",
        "/data/media/0/Android/data/", "/data/media/0/Android/obb/", "/data/media/0/Android/media/",
        "/data/user/0/", "/data/user_de/0/"};
    const char *pkg = NULL;
    for (size_t i = 0; i < sizeof(roots) / sizeof(roots[0]); i++) {
        size_t n = strlen(roots[i]);
        if (strncmp(path, roots[i], n) == 0) { pkg = path + n; break; }
    }
    if (!pkg || !*pkg || strchr(pkg, '/') || strlen(pkg) >= PKG_LEN || !strchr(pkg, '.')) return 0;
    for (const char *p = pkg; *p; p++)
        if (!( (*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z') ||
               (*p >= '0' && *p <= '9') || *p == '_' || *p == '.' )) return 0;
    return load_packages() >= 0 && find_app(pkg) == NULL;
}

/* 路径段中是否出现 ".."。文件名里的连续点（如 a..b）不是目录穿越，不应被误拦。 */
static int has_dotdot_segment(const char *path) {
    const char *p = path;
    while (*p) {
        const char *seg = p;
        while (*p && *p != '/') p++;
        if (p - seg == 2 && seg[0] == '.' && seg[1] == '.') return 1;
        while (*p == '/') p++;
    }
    return 0;
}

static int is_manual_shared_file_path(const char *path) {
    static const char *protected[] = {
        "DCIM", "Pictures", "Movies", "Documents", "Android",
        "Music", "Recordings", "Download", "Tencent"
    };
    char canon[PATH_LEN * 2];
    const char *rel = NULL;
    if (canonicalize_lexical_path(path, canon, sizeof(canon), 1) != 0) return 0;
    if (strncmp(canon, "/data/media/", 12) == 0) {
        const char *uend = NULL;
        if (numeric_segment(canon + 12, &uend) && *uend == '/' && uend[1] != '\0')
            rel = uend + 1;
    }
    if (!rel) return 0;
    /* 保护共享存储根目录下的所有隐藏目录/隐私保险箱（如 .neoplayer_private、.autopurge_quarantine 等） */
    if (rel[0] == '.') return 0;
    for (size_t i = 0; i < sizeof(protected) / sizeof(protected[0]); i++)
        if (has_segment(rel, protected[i])) return 0;
    return 1;
}

/*
 * 从精确缓存路径中取出包名，供执行端核对包名型白名单。
 * 不是缓存路径时返回 0。
 */
static int cache_path_package(const char *path, char *pkg, size_t cap) {
    static const char *user_roots[] = {"/data/user/", "/data/user_de/", NULL};
    static const char shared_mark[] = "/Android/data/";
    const char *start = NULL;
    for (int i = 0; user_roots[i]; i++) {
        size_t n = strlen(user_roots[i]);
        const char *end = NULL;
        if (strncmp(path, user_roots[i], n) != 0) continue;
        if (!numeric_segment(path + n, &end) || *end != '/') return 0;
        start = end + 1;
        break;
    }
    if (!start) {
        if (!is_exact_shared_cache_path(path)) return 0;
        const char *mark = strstr(path, shared_mark);
        if (!mark) return 0;
        start = mark + sizeof(shared_mark) - 1;
    }
    const char *slash = strrchr(start, '/');
    if (!slash || slash == start || strcmp(slash, "/cache") != 0) return 0;
    size_t len = (size_t)(slash - start);
    if (len == 0 || len >= cap) return 0;
    memcpy(pkg, start, len);
    pkg[len] = '\0';
    return 1;
}

static int path_is_allowed_impl(const char *path, int use_whitelist) {
    /* 目录段保护放在最前面：数据库、偏好、应用数据目录任何类别都不碰。 */
    for (int i = 0; i < PROTECTED_SUBSTR_COUNT; i++)
        if (has_segment(path, g_protected_segment[i])) return 0;
    if (use_whitelist && whitelist_path_match(path)) return 0;

    /* 仅允许用户明确勾选的卸载残留：Android/data 或 obb 下单个包名目录，
       且包名必须已从系统包清单确认不存在。 */
    if (is_manual_corpse_path(path) || is_manual_shared_file_path(path)) return 1;

    if (is_exact_app_cache_path(path) || is_exact_shared_cache_path(path))
        return 1;
    /* 规则表里 L1/L2 的系统日志位置：规则表是模块自带的受信数据。 */
    if (system_rule_allows(path)) return 1;
    for (int i = 0; i < PROTECTED_COUNT; i++)
        if (str_prefix(path, g_protected_prefix[i])) return 0;

    for (int i = 0; i < ALLOWED_ROOT_COUNT; i++) {
        const char *r = g_allowed_roots[i];
        size_t rl = strlen(r);
        if (strncmp(path, r, rl) == 0 && (path[rl] == '\0' || path[rl] == '/')) return 1;
    }
    return 0;
}

static int path_is_allowed(const char *path) {
    return path_is_allowed_impl(path, 1);
}

/* 恢复隔离内容时允许写回原本可清理的路径；即使该路径后来被加入白名单，
 * 也不应阻止用户找回自己的文件。仍拒绝系统保护目录、未知根目录和软链接。 */
static int restore_target_allowed(const char *path) {
    return path_is_allowed_impl(path, 0);
}

/* 基于目录 fd 的递归清理。
 * openat(O_NOFOLLOW) 防止目录项被替换成软链后逃逸；
 * unlinkat 相对已打开的父目录操作，避免拼接路径产生的 TOCTOU 窗口。
 * 仅清空已打开目录，不跟随任何符号链接。
 * cutoff 非 0 时保留修改时间不早于 cutoff 的文件；因此没能清空的子目录不算失败。 */
static uint64_t clear_dir_fd(int dirfd, const char *path, dev_t root_dev, int *removed, int *removed_dirs, int *failed, int *kept, time_t cutoff, int depth) {
    int scanfd;
    DIR *d;
    uint64_t freed = 0;
    struct dirent *e;
    if (depth > 40) { (*failed)++; return 0; }
    scanfd = dup(dirfd);
    if (scanfd < 0) { (*failed)++; return 0; }
    d = fdopendir(scanfd);
    if (!d) { close(scanfd); (*failed)++; return 0; }
    while ((e = readdir(d)) != NULL) {
        struct stat st;
        char child[PATH_LEN * 2];
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (fstatat(dirfd, e->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
            (*failed)++;
            continue;
        }
        if (path) {
            int n = snprintf(child, sizeof(child), "%s/%s", path, e->d_name);
            if (n <= 0 || (size_t)n >= sizeof(child)) {
                /* 路径过长时无法核对白名单，保留该条目而不是冒险删除。 */
                (*failed)++;
                continue;
            }
            if (whitelist_path_match(child)) {
                (*kept)++;
                continue;
            }
        } else {
            child[0] = '\0';
        }
        if (S_ISLNK(st.st_mode)) {
            if (unlinkat(dirfd, e->d_name, 0) == 0) (*removed)++;
            else (*failed)++;
            continue;
        }
        if (S_ISDIR(st.st_mode)) {
            int childfd;
            struct stat opened;
            /* 不跨越挂载点：目录内挂载的其他文件系统一律跳过 */
            if (st.st_dev != root_dev) { (*kept)++; continue; }
            childfd = openat(dirfd, e->d_name,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (childfd < 0) { (*failed)++; continue; }
            if (fstat(childfd, &opened) != 0 ||
                opened.st_dev != root_dev ||
                opened.st_dev != st.st_dev || opened.st_ino != st.st_ino) {
                close(childfd);
                (*failed)++;
                continue;
            }
            freed += clear_dir_fd(childfd, path ? child : NULL, root_dev, removed, removed_dirs, failed, kept, cutoff, depth + 1);
            close(childfd);
            if (unlinkat(dirfd, e->d_name, AT_REMOVEDIR) == 0) (*removed_dirs)++;
            else if (!cutoff || (errno != ENOTEMPTY && errno != EEXIST)) (*failed)++;
        } else if (S_ISREG(st.st_mode)) {
            if (cutoff && st.st_mtime >= cutoff) { (*kept)++; continue; }
            if (unlinkat(dirfd, e->d_name, 0) == 0) {
                freed += (uint64_t)st.st_size;
                (*removed)++;
            } else (*failed)++;
        } else {
            /* socket、FIFO、设备节点等特殊文件一律保留 */
            (*failed)++;
        }
    }
    closedir(d);
    return freed;
}

/* Android 各版本里 /data/user/0 与 /data/data 互为别名，其中一个是指向另一个的系统符号链接。
 * 逐级 no-follow 打开遇到它会失败，所以只对这两个 root 才能创建的位置做一次解析，
 * 并且只接受"指向另一个别名"的链接；其它目标不解析，留给逐级检查去拒绝。 */
static void resolve_known_alias(const char *path, char *out, size_t cap) {
    static const char *aliases[] = {"/data/user/0", "/data/data"};
    size_t i, n = strlen(path);
    if (n >= cap) { out[0] = '\0'; return; }
    memcpy(out, path, n + 1);
    for (i = 0; i < 2; i++) {
        size_t al = strlen(aliases[i]);
        struct stat st;
        char target[PATH_LEN];
        ssize_t tl;
        if (strncmp(path, aliases[i], al) != 0 || (path[al] != '/' && path[al] != '\0')) continue;
        if (lstat(aliases[i], &st) != 0 || !S_ISLNK(st.st_mode)) continue;
        tl = readlink(aliases[i], target, sizeof(target) - 1);
        if (tl <= 0) continue;
        target[tl] = '\0';
        if (strcmp(target, aliases[1 - i]) != 0) continue;
        snprintf(out, cap, "%s%s", aliases[1 - i], path + al);
        return;
    }
}

/* 从根目录逐级 openat(O_NOFOLLOW)，目录清理不再通过完整路径跟随中间软链接。 */
static int open_dir_nofollow_path(const char *path) {
    char resolved[PATH_LEN * 2], copy[PATH_LEN * 2];
    if (!path || path[0] != '/' || strlen(path) >= PATH_LEN * 2) return -1;
    resolve_known_alias(path, resolved, sizeof(resolved));
    snprintf(copy, sizeof(copy), "%s", resolved);
    int dirfd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dirfd < 0) return -1;
    char *save = NULL;
    char *part = strtok_r(copy + 1, "/", &save);
    while (part) {
        if (!*part || !strcmp(part, ".") || !strcmp(part, "..")) {
            close(dirfd);
            errno = EINVAL;
            return -1;
        }
        int nextfd = openat(dirfd, part,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (nextfd < 0) {
            close(dirfd);
            return -1;
        }
        close(dirfd);
        dirfd = nextfd;
        part = strtok_r(NULL, "/", &save);
    }
    return dirfd;
}

/* 清空目录内容并保留目录本身。cutoff 为时间界限，0 表示全部清空。 */
static uint64_t clear_dir_contents_age(const char *path, time_t cutoff, int *removed, int *removed_dirs, int *kept, int *failed, int protect_whitelist) {
    int fd = open_dir_nofollow_path(path);
    struct stat opened;
    uint64_t freed;
    if (fd < 0) { (*failed)++; return 0; }
    if (fstat(fd, &opened) != 0 || !S_ISDIR(opened.st_mode)) {
        close(fd);
        (*failed)++;
        return 0;
    }
    freed = clear_dir_fd(fd, protect_whitelist ? path : NULL, opened.st_dev, removed, removed_dirs, failed, kept, cutoff, 0);
    close(fd);
    return freed;
}

/* 统计一个目录。返回 -1 表示目录不存在、不可读，或路径里有未知符号链接。 */
static int size_path(const char *path, time_t cutoff, long budget, SizeInfo *info) {
    int fd = open_dir_nofollow_path(path);
    struct stat st;
    memset(info, 0, sizeof *info);
    if (fd < 0) { info->errors++; return -1; }
    if (fstat(fd, &st) != 0 || !S_ISDIR(st.st_mode)) {
        close(fd);
        info->errors++;
        return -1;
    }
    size_dir_fd(fd, 0, cutoff, budget, info);
    close(fd);
    return 0;
}

/* 所有普通文件统一使用逐级 no-follow 父目录 fd + unlinkat，避免 TOCTOU。
 * cutoff 非 0 时保留修改时间不早于 cutoff 的文件，设 *kept = 1 并返回 0。 */
static int unlink_regular_file_nofollow(const char *path, time_t cutoff, uint64_t *size_out, int *kept_out) {
    char resolved[PATH_LEN * 2], copy[PATH_LEN * 2];
    if (kept_out) *kept_out = 0;
    if (!path || strlen(path) >= sizeof(copy)) return -1;
    resolve_known_alias(path, resolved, sizeof(resolved));
    snprintf(copy, sizeof(copy), "%s", resolved);
    char *slash = strrchr(copy, '/');
    if (!slash || slash == copy || !slash[1]) return -1;
    char *base = slash + 1;
    *slash = '\0';

    int dirfd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dirfd < 0) return -1;
    char *save = NULL;
    char *part = strtok_r(copy + 1, "/", &save);
    while (part) {
        if (!strcmp(part, ".") || !strcmp(part, "..") || !*part) {
            close(dirfd);
            return -1;
        }
        int nextfd = openat(dirfd, part,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (nextfd < 0) {
            close(dirfd);
            return -1;
        }
        close(dirfd);
        dirfd = nextfd;
        part = strtok_r(NULL, "/", &save);
    }

    struct stat st;
    if (fstatat(dirfd, base, &st, AT_SYMLINK_NOFOLLOW) != 0 || !S_ISREG(st.st_mode)) {
        close(dirfd);
        return -1;
    }
    if (cutoff && st.st_mtime >= cutoff) {
        close(dirfd);
        if (kept_out) *kept_out = 1;
        if (size_out) *size_out = 0;
        return 0;
    }
    if (unlinkat(dirfd, base, 0) != 0) {
        close(dirfd);
        return -1;
    }
    close(dirfd);
    if (size_out) *size_out = (uint64_t)st.st_size;
    return 0;
}

/* ======================================================================
 * 清理档位与深度规则库
 *
 * 规则库把"应用目录里哪些东西是可以重新生成的缓存"写成数据，而不是写死在代码里。
 * 每条规则：  作用域:路径模式|档位|类别|说明|选项
 *   作用域   ce:    /data/user/0/<包名>            应用的 CE 私有目录
 *            de:    /data/user_de/0/<包名>         应用的 DE 私有目录
 *            ext:   <共享存储>/Android/data/<包名>  应用的外部目录
 *            sys:   其后是绝对路径                  系统位置或用户名单
 *   路径模式  * 匹配一级目录名；** 匹配零到多级目录
 *   档位     basic    普通垃圾：日志、崩溃报告、升级包、缩略图
 *            deep     可重新下载的缓存：代码缓存、网页缓存、广告缓存、插件与离线资源
 *            special  用户数据类：聊天图片、视频、文件，必须由用户逐类选择
 *            list     用户自己的黑名单或 MT 名单
 *   选项     age=N     只处理 N 天前的文件（保护正在使用的文件）
 *            remove    连条目本身一起删除（默认只清空目录内容并保留目录）
 *            pkg=包名  只对这个包生效
 *
 * 扫描与删除分离：deep 只负责找出候选并统计大小；clean、runclean 和 lists 在删除前
 * 都会把每个路径重新与规则匹配一次，并再做一遍保护检查。
 * ====================================================================== */

#define DEEP_RULES_MAX 1024
#define DEEP_ITEMS_MAX 20000
#define DEEP_STARSTAR_DEPTH 6
#define DEEP_ITEM_ENTRY_BUDGET 400000L
#define DEEP_TOTAL_ENTRY_BUDGET 3000000L
#define DEEP_TIME_BUDGET_SECONDS 45
#define PATH_SEGS_MAX 48
#define DEEP_RULES_DEFAULT "/data/adb/modules/Clear_Rubbish/engine/rules/deep_paths.conf"

#define TIER_BASIC   1
#define TIER_DEEP    2
#define TIER_SPECIAL 4
#define TIER_LIST    8

enum { SCOPE_CE = 1, SCOPE_DE = 2, SCOPE_EXT = 3, SCOPE_SYS = 4 };

typedef struct {
    int scope;
    int tier;
    int remove;
    int min_age_days;
    int running_ok;         /* 1 = 应用运行时也可以清理（纯资源缓存，不涉及已加载的代码） */
    int cost_high;          /* 1 = 重下成本较高（贴图/特效/离线资源），省流模式跳过 */
    char category[40];
    char desc[128];
    char pkg[PKG_LEN];
    char segs[DEEP_SEGS_MAX][DEEP_NAME_MAX];
    int nseg;
} DeepRule;
static DeepRule g_deep_rules[DEEP_RULES_MAX];
static int g_deep_rule_count = 0;

static int g_clean_tiers = TIER_BASIC;   /* clean 命令允许处理的档位 */
static int g_clean_include_running = 0;
static int g_clean_skip_running = 0;     /* 应用缓存也跳过正在运行的应用 */
static int g_data_saver = 0;             /* 1 = 省流模式：跳过 cost=high 的深度规则 */

typedef struct { const char *name; const char *label; } CategoryLabel;
static const CategoryLabel g_cat_labels[] = {
    {"app_cache", "应用缓存"}, {"system_junk", "系统垃圾"}, {"logs", "应用日志"},
    {"crash", "崩溃报告"}, {"upgrade", "升级安装包"}, {"thumbs", "缩略图缓存"},
    {"webview", "网页缓存"}, {"code_cache", "代码缓存"}, {"ad_cache", "广告与推荐缓存"},
    {"plugin", "插件与离线资源"}, {"media_cache", "音视频缓存"},
    {"chat_image", "聊天图片"}, {"chat_video", "聊天视频"}, {"chat_file", "聊天文件"},
    {"blacklist", "黑名单规则"}, {"mtlist", "MT 名单规则"}, {"leftover", "卸载残留"},
    {"manual_file", "手动选择的文件"}, {"list", "名单规则"}, {"trash", "系统回收站"},
};

static const char *category_label(const char *name) {
    size_t i;
    for (i = 0; i < sizeof(g_cat_labels) / sizeof(g_cat_labels[0]); i++)
        if (!strcmp(g_cat_labels[i].name, name)) return g_cat_labels[i].label;
    return name;
}

static const char *tier_name(int tier) {
    if (tier & TIER_SPECIAL) return "special";
    if (tier & TIER_DEEP) return "deep";
    if (tier & TIER_LIST) return "list";
    return "basic";
}

/* "basic,deep" 形式的档位列表，用于输出。 */
static const char *tier_list(int tier) {
    static char buf[48];
    buf[0] = '\0';
    if (tier & TIER_BASIC) strcat(buf, ",basic");
    if (tier & TIER_DEEP) strcat(buf, ",deep");
    if (tier & TIER_SPECIAL) strcat(buf, ",special");
    if (tier & TIER_LIST) strcat(buf, ",list");
    return buf[0] ? buf + 1 : "none";
}

/* "basic,deep" 这样的档位列表转成位标志；有不认识的词时返回 0。 */
static int tier_from_names(const char *names) {
    char copy[64], *save = NULL, *part;
    int tiers = 0;
    snprintf(copy, sizeof(copy), "%.60s", names);
    for (part = strtok_r(copy, ",+ ", &save); part; part = strtok_r(NULL, ",+ ", &save)) {
        if (!strcmp(part, "basic")) tiers |= TIER_BASIC;
        else if (!strcmp(part, "deep")) tiers |= TIER_DEEP;
        else if (!strcmp(part, "special")) tiers |= TIER_SPECIAL;
        else if (!strcmp(part, "list")) tiers |= TIER_LIST;
        else if (!strcmp(part, "all")) tiers |= TIER_BASIC | TIER_DEEP | TIER_SPECIAL | TIER_LIST;
        else return 0;
    }
    return tiers;
}

static int deep_rule_add(int scope, const char *path, int tier, const char *category,
                         const char *desc, const char *pkg, int min_age_days, int remove, int running_ok) {
    DeepRule *r;
    char copy[PATH_LEN * 2];
    int i;
    if (g_deep_rule_count >= DEEP_RULES_MAX) return -1;
    if (!path || path[0] == '\0') return -1;
    if ((scope == SCOPE_SYS) != (path[0] == '/')) return -1;
    r = &g_deep_rules[g_deep_rule_count];
    memset(r, 0, sizeof *r);
    snprintf(copy, sizeof(copy), "%s", path);
    r->nseg = split_segments(copy, r->segs, DEEP_SEGS_MAX);
    if (r->nseg <= 0) return -1;
    /* 首段必须限定范围：否则一条 ** 规则就会遍历整个应用目录。 */
    if (!strcmp(r->segs[0], "**")) return -1;
    for (i = 0; i < r->nseg; i++)
        if (!strcmp(r->segs[i], ".") || !strcmp(r->segs[i], "..") ||
            strpbrk(r->segs[i], "\"'`|;&$<>\\")) return -1;
    r->scope = scope;
    r->tier = tier;
    r->min_age_days = min_age_days;
    r->remove = remove;
    r->running_ok = running_ok;
    snprintf(r->category, sizeof(r->category), "%.36s", category && *category ? category : "other");
    snprintf(r->desc, sizeof(r->desc), "%.120s", desc ? desc : "");
    if (pkg && *pkg) snprintf(r->pkg, sizeof(r->pkg), "%.150s", pkg);
    g_deep_rule_count++;
    return g_deep_rule_count - 1;
}

static int deep_rules_load(const char *file) {
    FILE *f;
    char line[RULE_LINE * 2];
    int lineno = 0, added = 0;
    if (!file) return 0;
    f = fopen(file, "r");
    if (!f) {
        fprintf(stderr, "ERR open deep rules: %s: %s\n", file, strerror(errno));
        return -1;
    }
    while (fgets(line, sizeof(line), f)) {
        char *p = line, *fields[5], *bar, *opt, *osave;
        int nf = 0, scope = 0, tier = 0, age = 0, remove = 0, prefix = 3, running_ok = 0;
        char pkg[PKG_LEN] = "";
        lineno++;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '#' || *p == '\n' || *p == '\0') continue;
        {
            char *nl = strpbrk(p, "\r\n");
            if (nl) *nl = '\0';
        }
        /* 手工按 | 切分，保证空的说明字段不会让后面的字段错位；拒绝超过 5 列的畸形行。 */
        for (nf = 0; nf < 5; nf++) {
            fields[nf] = p;
            bar = strchr(p, '|');
            if (!bar) { nf++; break; }
            if (nf == 4) {
                fprintf(stderr, "WARN deep rules line %d: extra '|' field rejected\n", lineno);
                nf = -1;
                break;
            }
            *bar = '\0';
            p = bar + 1;
        }
        if (nf < 3) {
            if (nf >= 0)
                fprintf(stderr, "WARN deep rules line %d: need scope:path|tier|category[|desc[|options]]\n", lineno);
            continue;
        }
        if (!strncmp(fields[0], "ce:", 3)) { scope = SCOPE_CE; prefix = 3; }
        else if (!strncmp(fields[0], "de:", 3)) { scope = SCOPE_DE; prefix = 3; }
        else if (!strncmp(fields[0], "ext:", 4)) { scope = SCOPE_EXT; prefix = 4; }
        else if (!strncmp(fields[0], "sys:", 4)) { scope = SCOPE_SYS; prefix = 4; }
        else {
            fprintf(stderr, "WARN deep rules line %d: unknown scope\n", lineno);
            continue;
        }
        tier = tier_from_names(fields[1]);
        if (!tier) {
            fprintf(stderr, "WARN deep rules line %d: unknown tier\n", lineno);
            continue;
        }
        int cost_high = 0;
        if (nf >= 5 && *fields[4]) {
            for (opt = strtok_r(fields[4], ",", &osave); opt; opt = strtok_r(NULL, ",", &osave)) {
                if (!strncmp(opt, "age=", 4)) {
                    char *endp = NULL;
                    long v = strtol(opt + 4, &endp, 10);
                    if (endp && *endp == '\0' && v >= 0 && v <= 3650) age = (int)v;
                }
                else if (!strcmp(opt, "remove")) remove = 1;
                else if (!strcmp(opt, "running=ok")) running_ok = 1;
                else if (!strcmp(opt, "cost=high")) cost_high = 1;
                else if (!strncmp(opt, "pkg=", 4)) snprintf(pkg, sizeof(pkg), "%s", opt + 4);
            }
        }
        if (age < 0 || age > 3650) age = 0;
        {
            int idx = deep_rule_add(scope, fields[0] + prefix, tier, fields[2], nf >= 4 ? fields[3] : "",
                                    pkg, age, remove, running_ok);
            if (idx < 0)
                fprintf(stderr, "WARN deep rules line %d ignored\n", lineno);
            else {
                g_deep_rules[idx].cost_high = cost_high;
                added++;
            }
        }
    }
    fclose(f);
    return added;
}

/* 判断一个具体路径属于哪个作用域，并取出包名。返回路径段数，-1 表示段数过多。 */
static int split_path_scope(char *path, int *scope, char *pkg, size_t cap,
                            char segs[][DEEP_NAME_MAX], int *rootsegs) {
    int n = split_segments(path, segs, PATH_SEGS_MAX);
    *scope = SCOPE_SYS;
    *rootsegs = 0;
    if (cap) pkg[0] = '\0';
    if (n < 0) return -1;
    if (n >= 4 && !strcmp(segs[0], "data") && !strcmp(segs[1], "user") && !strcmp(segs[2], "0")) {
        *scope = SCOPE_CE; *rootsegs = 3;
    } else if (n >= 3 && !strcmp(segs[0], "data") && !strcmp(segs[1], "data")) {
        *scope = SCOPE_CE; *rootsegs = 2;
    } else if (n >= 4 && !strcmp(segs[0], "data") && !strcmp(segs[1], "user_de") && !strcmp(segs[2], "0")) {
        *scope = SCOPE_DE; *rootsegs = 3;
    } else if (n >= 4 && !strcmp(segs[0], "sdcard") && !strcmp(segs[1], "Android") && !strcmp(segs[2], "data")) {
        *scope = SCOPE_EXT; *rootsegs = 3;
    } else if (n >= 6 && !strcmp(segs[0], "storage") && !strcmp(segs[1], "emulated") &&
               !strcmp(segs[3], "Android") && !strcmp(segs[4], "data")) {
        *scope = SCOPE_EXT; *rootsegs = 5;
    } else if (n >= 6 && !strcmp(segs[0], "data") && !strcmp(segs[1], "media") &&
               !strcmp(segs[3], "Android") && !strcmp(segs[4], "data")) {
        *scope = SCOPE_EXT; *rootsegs = 5;
    }
    if (*scope != SCOPE_SYS) {
        if (n <= *rootsegs) { *scope = SCOPE_SYS; *rootsegs = 0; }
        else snprintf(pkg, cap, "%s", segs[*rootsegs]);
    }
    return n;
}

/* 在指定档位里找出与具体路径匹配的规则，返回规则下标；没有则 -1。
 * 名单规则（sys）与完整路径比较；应用作用域的规则只与根之后的相对路径比较。 */
static int deep_match_path(const char *path, int tiers, int *scope_out, char *pkg_out, size_t cap, int *uid_out) {
    char copy[PATH_LEN * 2], segs[PATH_SEGS_MAX][DEEP_NAME_MAX], pkg[PKG_LEN];
    int scope, rootsegs = 0, n, i, uid = -1;
    snprintf(copy, sizeof(copy), "%s", path);
    n = split_path_scope(copy, &scope, pkg, sizeof(pkg), segs, &rootsegs);
    if (scope_out) *scope_out = scope;
    if (pkg_out && cap) snprintf(pkg_out, cap, "%s", pkg);
    if (uid_out) *uid_out = uid;
    if (n < 0) return -1;
    if (scope != SCOPE_SYS && *pkg) {
        App *app = find_app(pkg);
        if (app) uid = app->uid;
        if (uid_out) *uid_out = uid;
    }
    for (i = 0; i < g_deep_rule_count; i++) {
        const DeepRule *r = &g_deep_rules[i];
        int off = (r->scope == SCOPE_SYS) ? 0 : rootsegs + 1;
        if (!(r->tier & tiers)) continue;
        if (r->scope != SCOPE_SYS && r->scope != scope) continue;
        if (*r->pkg && strcmp(r->pkg, pkg) != 0) continue;
        if (off >= n) continue;
        if (segs_match(r->segs, r->nseg, (const char (*)[DEEP_NAME_MAX])(segs + off), n - off)) return i;
    }
    return -1;
}

/* 规则命中后仍要过的硬性保护。返回拒绝原因，NULL 表示可以清理。
 * trusted 为 1 表示规则来自模块自带的规则库，0 表示来自用户名单。 */
static const char *deep_guard(const char *path, int scope, const char *pkg,
                              char segs[][DEEP_NAME_MAX], int n, int rootsegs, int trusted) {
    int i;
    if (!trusted)
        for (i = 0; i < PROTECTED_COUNT; i++)
            if (str_prefix(path, g_protected_prefix[i])) return "protected_path";
    for (i = 0; i < n; i++)
        if (strcasestr(segs[i], "database") || !strcasecmp(segs[i], "shared_prefs") ||
            !strcasecmp(segs[i], "no_backup") || !strcasecmp(segs[i], "nt_db")) return "protected_path";
    if (scope == SCOPE_SYS) {
        static const char *forbidden[] = {
            "/data/adb", "/data/app", "/data/dalvik-cache", "/data/system", "/data/misc",
            "/data/vendor", "/product", "/odm", "/oem", "/apex", "/metadata", "/proc", "/sys", "/dev",
            NULL
        };
        if (!str_prefix(path, "/data/") && !str_prefix(path, "/data/media/0") &&
            !str_prefix(path, "/storage/emulated/0") && !str_prefix(path, "/sdcard/")) return "protected_path";
        if (!strcmp(path, "/data") || !strcmp(path, "/data/media") || !strcmp(path, "/data/media/0") ||
            !strcmp(path, "/storage/emulated/0") || !strcmp(path, "/sdcard")) return "protected_path";
        for (i = 0; forbidden[i]; i++) {
            size_t l = strlen(forbidden[i]);
            if (!strncmp(path, forbidden[i], l) && (path[l] == '\0' || path[l] == '/')) return "protected_path";
        }
        return NULL;
    }
    if (!*pkg) return "unknown_package";
    /* 整个 files 或 cache 目录不能由深度规则处理：缓存走精确 cache 路径，files 是应用数据。 */
    if (n == rootsegs + 2 && (!strcmp(segs[rootsegs + 1], "files") || !strcmp(segs[rootsegs + 1], "cache")))
        return "app_data_root";
    return NULL;
}

/* ---------- 目录列表缓存 ---------- */
typedef struct { char name[DEEP_NAME_MAX]; unsigned char type; } DirEnt;
typedef struct {
    char path[PATH_LEN * 2];
    DirEnt *ents;
    int n;
    unsigned char failed;
    unsigned hash;
} DirList;
#define DIRCACHE_SIZE 16384
static DirList *g_dirmap[DIRCACHE_SIZE];

static unsigned str_hash(const char *s) {
    unsigned h = 5381;
    while (*s) h = h * 33 + (unsigned char)*s++;
    return h;
}

static unsigned char mode_to_dtype(mode_t mode) {
    switch (mode & S_IFMT) {
        case S_IFDIR: return DT_DIR;
        case S_IFREG: return DT_REG;
        case S_IFLNK: return DT_LNK;
        default: return DT_UNKNOWN;
    }
}

/* 列出目录内容并缓存。符号链接只记录类型，永远不会被跟随。 */
static DirList *dir_list(const char *path) {
    unsigned h = str_hash(path), slot = h & (DIRCACHE_SIZE - 1), probes = 0;
    DIR *d;
    struct dirent *e;
    int fd, cap = 64;
    DirList *dl;
    while (g_dirmap[slot] && probes < DIRCACHE_SIZE) {
        if (g_dirmap[slot]->hash == h && !strcmp(g_dirmap[slot]->path, path)) return g_dirmap[slot];
        slot = (slot + 1) & (DIRCACHE_SIZE - 1);
        probes++;
    }
    dl = calloc(1, sizeof *dl);
    if (!dl) return NULL;
    snprintf(dl->path, sizeof(dl->path), "%.1020s", path);
    dl->hash = h;
    dl->ents = malloc((size_t)cap * sizeof(DirEnt));
    if (!dl->ents) { free(dl); return NULL; }
    d = opendir(path);
    if (!d) dl->failed = 1;
    else {
        fd = dirfd(d);
        while ((e = readdir(d)) != NULL) {
            DirEnt *de;
            if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
            if (dl->n >= cap) {
                DirEnt *grown = realloc(dl->ents, (size_t)cap * 2 * sizeof(DirEnt));
                if (!grown) break;
                dl->ents = grown;
                cap *= 2;
            }
            de = &dl->ents[dl->n];
            snprintf(de->name, DEEP_NAME_MAX, "%s", e->d_name);
            de->type = e->d_type;
            if (de->type == DT_UNKNOWN) {
                struct stat st;
                if (fstatat(fd, e->d_name, &st, AT_SYMLINK_NOFOLLOW) == 0) de->type = mode_to_dtype(st.st_mode);
                else de->type = DT_UNKNOWN;
            }
            dl->n++;
        }
        closedir(d);
    }
    if (probes < DIRCACHE_SIZE && !g_dirmap[slot]) g_dirmap[slot] = dl;
    return dl;
}

static unsigned char dir_entry_type(const DirList *dl, const char *name) {
    int i;
    if (!dl) return 0;
    for (i = 0; i < dl->n; i++)
        if (!strcmp(dl->ents[i].name, name)) return dl->ents[i].type;
    return 0;
}

/* ---------- 候选条目 ---------- */
typedef struct {
    char path[PATH_LEN * 2];
    char pkg[PKG_LEN];
    int uid;
    int rule;
    int is_dir;
    int running;
    int blocked;          /* 0 可清理；非 0 表示只展示 */
    const char *reason;
    uint64_t bytes, recent;
    long entries;
} DeepItem;
static DeepItem *g_items = NULL;
static int g_item_count = 0, g_item_cap = 0;
static int *g_item_index = NULL;       /* 路径哈希到条目下标，用于去重 */
static long g_deep_entries = 0, g_deep_errors = 0;
static int g_deep_truncated = 0;
static time_t g_deep_started = 0;

static int deep_budget_exhausted(void) {
    if (g_deep_entries >= DEEP_TOTAL_ENTRY_BUDGET ||
        (g_deep_started && time(NULL) - g_deep_started >= DEEP_TIME_BUDGET_SECONDS)) {
        g_deep_truncated = 1;
        return 1;
    }
    return 0;
}

static void deep_reset(void) {
    free(g_items);
    free(g_item_index);
    g_items = NULL;
    g_item_index = NULL;
    g_item_count = 0;
    g_item_cap = 0;
    g_deep_entries = 0;
    g_deep_errors = 0;
    g_deep_truncated = 0;
    g_deep_started = time(NULL);
}

static int deep_find(const char *path) {
    unsigned h, slot;
    int i;
    if (!g_item_index || g_item_cap <= 0) return -1;
    h = str_hash(path);
    slot = h % (unsigned)g_item_cap;
    for (i = 0; i < g_item_cap; i++) {
        int s = (int)((slot + (unsigned)i) % (unsigned)g_item_cap);
        if (g_item_index[s] < 0) return -1;
        if (!strcmp(g_items[g_item_index[s]].path, path)) return g_item_index[s];
    }
    return -1;
}

static void deep_index_insert(int index) {
    unsigned h = str_hash(g_items[index].path) % (unsigned)g_item_cap;
    int i;
    for (i = 0; i < g_item_cap; i++) {
        int s = (int)((h + (unsigned)i) % (unsigned)g_item_cap);
        if (g_item_index[s] < 0) { g_item_index[s] = index; return; }
    }
}

static void deep_emit(const char *path, const char *pkg, int uid, int rule, unsigned char type) {
    DeepItem *it;
    if (type != DT_DIR && type != DT_REG) return;
    if (deep_find(path) >= 0) return;
    if (g_item_count >= DEEP_ITEMS_MAX) { g_deep_truncated = 1; return; }
    if (g_item_count + 1 >= g_item_cap) {
        int newcap = g_item_cap ? g_item_cap * 2 : 4096;
        DeepItem *grown = realloc(g_items, (size_t)newcap * sizeof(DeepItem));
        int *idx = malloc((size_t)newcap * sizeof(int));
        int j;
        if (!grown || !idx) { free(idx); return; }
        g_items = grown;
        free(g_item_index);
        g_item_index = idx;
        g_item_cap = newcap;
        for (j = 0; j < newcap; j++) g_item_index[j] = -1;
        for (j = 0; j < g_item_count; j++) deep_index_insert(j);
    }
    it = &g_items[g_item_count];
    memset(it, 0, sizeof *it);
    snprintf(it->path, sizeof(it->path), "%s", path);
    snprintf(it->pkg, sizeof(it->pkg), "%s", pkg ? pkg : "");
    it->uid = uid;
    it->rule = rule;
    it->is_dir = (type == DT_DIR);
    deep_index_insert(g_item_count);
    g_item_count++;
}

static void deep_join(char *out, size_t cap, const char *base, const char *name) {
    if (!*base || !strcmp(base, "/")) snprintf(out, cap, "/%s", name);
    else snprintf(out, cap, "%s/%s", base, name);
}

/* 按规则的路径模式逐段展开，遇到的实际目录或文件记为候选。 */
static void deep_expand_rule(int ri, const char *pkg, int uid, int seg, const char *base, int depth) {
    const DeepRule *r = &g_deep_rules[ri];
    const DirList *dl;
    const char *pat;
    int last, i;
    if (g_item_count >= DEEP_ITEMS_MAX) { g_deep_truncated = 1; return; }
    if (seg >= r->nseg) return;
    pat = r->segs[seg];
    last = (seg == r->nseg - 1);
    if (!strcmp(pat, "**")) {
        deep_expand_rule(ri, pkg, uid, seg + 1, base, depth);           /* ** 可以匹配零级 */
        if (depth >= DEEP_STARSTAR_DEPTH) return;      /* ** 最多向下 6 级，这是规则库的固定范围 */
        dl = dir_list(base);
        if (!dl || dl->failed) { if (seg > 0) g_deep_errors++; return; }
        for (i = 0; i < dl->n; i++) {
            char child[PATH_LEN * 2];
            if (dl->ents[i].type != DT_DIR) continue;
            deep_join(child, sizeof(child), base, dl->ents[i].name);
            deep_expand_rule(ri, pkg, uid, seg, child, depth + 1);
        }
        return;
    }
    dl = dir_list(base);
    if (!dl || dl->failed) { if (seg > 0) g_deep_errors++; return; }
    if (!strchr(pat, '*')) {
        char child[PATH_LEN * 2];
        unsigned char t = dir_entry_type(dl, pat);
        if (t != DT_DIR && t != DT_REG) return;
        deep_join(child, sizeof(child), base, pat);
        if (last) { deep_emit(child, pkg, uid, ri, t); return; }
        if (t != DT_DIR) return;
        deep_expand_rule(ri, pkg, uid, seg + 1, child, depth);
        return;
    }
    for (i = 0; i < dl->n; i++) {
        char child[PATH_LEN * 2];
        unsigned char t = dl->ents[i].type;
        if (!name_matchi(pat, dl->ents[i].name)) continue;
        if (t != DT_DIR && t != DT_REG) continue;
        deep_join(child, sizeof(child), base, dl->ents[i].name);
        if (last) { deep_emit(child, pkg, uid, ri, t); continue; }
        if (t != DT_DIR) continue;
        deep_expand_rule(ri, pkg, uid, seg + 1, child, depth);
    }
}

/* 扫描：应用作用域的规则对每个已安装应用展开，名单规则从根目录展开。 */
static void deep_scan(int tiers) {
    int i, ri;
    char media_root[PATH_LEN] = "";
    char root[PATH_LEN];
    deep_reset();
    if (!g_run_uids_ready) collect_running_uids();
    for (i = 0; i < g_app_count; i++) {
        App *a = &g_apps[i];
        int user = a->uid >= 10000 ? a->uid / 100000 : 0;
        if (user != 0) continue;                 /* 深度规则只处理主用户 */
        for (ri = 0; ri < g_deep_rule_count; ri++) {
            const DeepRule *r = &g_deep_rules[ri];
            if (!(r->tier & tiers) || r->scope == SCOPE_SYS) continue;
            if (*r->pkg && strcmp(r->pkg, a->pkg)) continue;
            if (r->scope == SCOPE_CE) snprintf(root, sizeof(root), "/data/user/0/%.150s", a->pkg);
            else if (r->scope == SCOPE_DE) snprintf(root, sizeof(root), "/data/user_de/0/%.150s", a->pkg);
            else {
                if (!media_root[0] && resolve_user_media_root(0, media_root, sizeof(media_root)) != 0) continue;
                snprintf(root, sizeof(root), "%.300s/Android/data/%.150s", media_root, a->pkg);
            }
            deep_expand_rule(ri, a->pkg, a->uid, 0, root, 0);
        }
    }
    for (ri = 0; ri < g_deep_rule_count; ri++) {
        if (!(g_deep_rules[ri].tier & tiers) || g_deep_rules[ri].scope != SCOPE_SYS) continue;
        deep_expand_rule(ri, "", -1, 0, "/", 0);
    }
}

static int cmp_item_path(const void *a, const void *b) {
    return strcmp(((const DeepItem *)a)->path, ((const DeepItem *)b)->path);
}

static int cmp_item_size(const void *a, const void *b) {
    const DeepItem *x = (const DeepItem *)a, *y = (const DeepItem *)b;
    if (x->bytes < y->bytes) return 1;
    if (x->bytes > y->bytes) return -1;
    return strcmp(x->path, y->path);
}

/* 展开结果的后处理：去掉被更大候选包含的重复项，过保护检查、白名单和运行状态，再统计大小。 */
static void deep_finalize(int include_running, int compute_sizes) {
    int i, j;
    time_t now = time(NULL);
    qsort(g_items, g_item_count, sizeof(DeepItem), cmp_item_path);
    for (i = 0; i < g_item_count; i++) {
        DeepItem *it = &g_items[i];
        size_t pl = strlen(it->path);
        if (it->blocked) continue;
        for (j = i - 1; j >= 0 && j > i - 64; j--) {
            size_t al = strlen(g_items[j].path);
            if (g_items[j].blocked || al >= pl) continue;
            if (!strncmp(it->path, g_items[j].path, al) && it->path[al] == '/') {
                it->blocked = 1;
                it->reason = "covered";
                break;
            }
        }
    }
    g_deep_started = time(NULL);
    for (i = 0; i < g_item_count; i++) {
        DeepItem *it = &g_items[i];
        const DeepRule *r = &g_deep_rules[it->rule];
        char copy[PATH_LEN * 2], segs[PATH_SEGS_MAX][DEEP_NAME_MAX], pkg[PKG_LEN];
        int scope, rootsegs = 0, n;
        const char *g;
        time_t cutoff = r->min_age_days ? now - (time_t)r->min_age_days * 86400 : 0;
        if (it->blocked) continue;
        snprintf(copy, sizeof(copy), "%s", it->path);
        n = split_path_scope(copy, &scope, pkg, sizeof(pkg), segs, &rootsegs);
        g = (n < 0) ? "protected_path" : deep_guard(it->path, scope, pkg, segs, n, rootsegs, r->tier != TIER_LIST);
        if (g) { it->blocked = 1; it->reason = g; continue; }
        if (compute_sizes) {
            if (deep_budget_exhausted()) { it->blocked = 1; it->reason = "scan_incomplete"; continue; }
            if (it->is_dir) {
                SizeInfo info;
                if (size_path(it->path, cutoff, DEEP_ITEM_ENTRY_BUDGET, &info) != 0) {
                    it->blocked = 1; it->reason = "unreadable"; continue;
                }
                it->bytes = info.bytes;
                it->recent = info.recent;
                it->entries = info.entries;
                g_deep_entries += info.entries;
                g_deep_errors += info.errors;
                if (info.truncated) { it->blocked = 1; it->reason = "too_large"; }
            } else {
                struct stat st;
                if (lstat(it->path, &st) != 0 || !S_ISREG(st.st_mode)) {
                    it->blocked = 1; it->reason = "unreadable"; continue;
                }
                if (cutoff && st.st_mtime >= cutoff) {
                    it->recent = (uint64_t)st.st_size;
                    it->blocked = 1;
                    it->reason = "too_recent";
                } else it->bytes = (uint64_t)st.st_size;
            }
        }
        /* 大小统计完以后再判断白名单、省流模式和运行状态：被挡住的条目也带着大小展示。 */
        it->running = (it->uid >= 0) && uid_is_running(it->uid);
        if (!it->blocked && g_data_saver && r->cost_high) {
            it->blocked = 1; it->reason = "data_saver";
        } else if (!it->blocked &&
            (whitelist_path_match(it->path) || (*pkg && whitelist_pkg_match(pkg)))) {
            it->blocked = 1; it->reason = "whitelisted";
        } else if (!it->blocked && it->running && !(r->tier & TIER_BASIC) && !r->running_ok && !include_running) {
            it->blocked = 1; it->reason = "app_running";
        }
    }
}

/* ---------- 按类别汇总 ---------- */
typedef struct {
    const char *category;
    const char *label;
    uint64_t bytes, cleanable;
    int count, cleanable_count, failed;
} CatStat;
static CatStat g_cats[48];
static int g_cat_count = 0;

static CatStat *cat_stat(const char *category) {
    int i;
    for (i = 0; i < g_cat_count; i++)
        if (!strcmp(g_cats[i].category, category)) return &g_cats[i];
    if (g_cat_count >= (int)(sizeof(g_cats) / sizeof(g_cats[0]))) return &g_cats[0];
    memset(&g_cats[g_cat_count], 0, sizeof(CatStat));
    g_cats[g_cat_count].category = category;
    g_cats[g_cat_count].label = category_label(category);
    g_cat_count++;
    return &g_cats[g_cat_count - 1];
}

static int cmp_cat(const void *a, const void *b) {
    const CatStat *x = (const CatStat *)a, *y = (const CatStat *)b;
    if (x->bytes < y->bytes) return 1;
    if (x->bytes > y->bytes) return -1;
    return strcmp(x->category, y->category);
}

static void print_cat_stats(const char *key, int with_failed) {
    int i;
    qsort(g_cats, g_cat_count, sizeof(CatStat), cmp_cat);
    printf(",\"%s\":[", key);
    for (i = 0; i < g_cat_count; i++) {
        if (i) putchar(',');
        printf("{\"category\":");
        json_str(g_cats[i].category);
        printf(",\"label\":");
        json_str(g_cats[i].label);
        if (with_failed)
            printf(",\"size\":%llu,\"count\":%d,\"failed\":%d}",
                   (unsigned long long)g_cats[i].bytes, g_cats[i].count, g_cats[i].failed);
        else
            printf(",\"size\":%llu,\"count\":%d,\"cleanable_size\":%llu,\"cleanable_count\":%d}",
                   (unsigned long long)g_cats[i].bytes, g_cats[i].count,
                   (unsigned long long)g_cats[i].cleanable, g_cats[i].cleanable_count);
    }
    putchar(']');
}

/* ---------- 删除前复核与执行 ---------- */
typedef struct {
    const char *status;      /* deleted / partial / would_delete / rejected */
    const char *reason;
    const char *category;
    const char *desc;
    uint64_t freed;
    int removed, removed_dirs, kept, failed;
} CleanResult;

static int g_run_rejected = 0, g_run_items = 0, g_run_failed = 0, g_run_removed = 0, g_run_removed_dirs = 0;
static uint64_t g_run_total = 0;

static void runclean_accum(const CleanResult *res) {
    CatStat *c;
    if (!strcmp(res->status, "rejected")) { g_run_rejected++; return; }
    c = cat_stat(res->category);
    c->count++;
    c->bytes += res->freed;
    c->cleanable = c->bytes;
    c->cleanable_count = c->count;
    g_run_items++;
    g_run_total += res->freed;
    g_run_removed += res->removed;
    g_run_removed_dirs += res->removed_dirs;
    if (!strcmp(res->status, "partial")) { c->failed++; g_run_failed++; }
}

/* 把用户名单（黑名单、MT 名单）的每一行转成一条名单规则。 */
static int lists_load(const char * const files[], const char * const categories[], int nlists) {
    int k, added = 0;
    for (k = 0; k < nlists; k++) {
        FILE *f = fopen(files[k], "r");
        char line[PATH_LEN * 2];
        if (!f) {
            fprintf(stderr, "ERR open list: %s: %s\n", files[k], strerror(errno));
            return -1;
        }
        while (fgets(line, sizeof(line), f)) {
            char *p = line, *norm;
            char joined[PATH_LEN * 2];
            while (*p == ' ' || *p == '\t') p++;
            if (*p == '#' || *p == '\n' || *p == '\0') continue;
            {
                char *nl = strpbrk(p, "\r\n");
                if (nl) *nl = '\0';
            }
            if (p[0] != '/') continue;
            /* 统一词法规范化并映射 /sdcard 与 /storage/emulated/0 到物理路径 */
            if (canonicalize_lexical_path(p, joined, sizeof(joined), 1) != 0) {
                fprintf(stderr, "WARN list %s: ignored invalid path: %s\n", files[k], p);
                continue;
            }
            norm = joined;
            if (deep_rule_add(SCOPE_SYS, norm, TIER_LIST, categories[k], "名单规则", "", 0, 0, 1) < 0)
                fprintf(stderr, "WARN list %s: ignored line: %s\n", files[k], p);
            else added++;
        }
        fclose(f);
    }
    return added;
}

/* 删除一个已经清空的目录本身：逐级 no-follow 打开父目录后 unlinkat(AT_REMOVEDIR)。 */
static int unlink_emptied_dir_nofollow(const char *path) {
    char resolved[PATH_LEN * 2], copy[PATH_LEN * 2];
    char *slash, *base, *save = NULL, *part;
    int dirfd, rc;
    if (!path || strlen(path) >= sizeof(copy)) return -1;
    resolve_known_alias(path, resolved, sizeof(resolved));
    snprintf(copy, sizeof(copy), "%s", resolved);
    slash = strrchr(copy, '/');
    if (!slash || slash == copy || !slash[1]) return -1;
    base = slash + 1;
    *slash = '\0';
    dirfd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dirfd < 0) return -1;
    for (part = strtok_r(copy + 1, "/", &save); part; part = strtok_r(NULL, "/", &save)) {
        int nextfd;
        if (!strcmp(part, ".") || !strcmp(part, "..") || !*part) { close(dirfd); return -1; }
        nextfd = openat(dirfd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (nextfd < 0) { close(dirfd); return -1; }
        close(dirfd);
        dirfd = nextfd;
    }
    rc = unlinkat(dirfd, base, AT_REMOVEDIR);
    close(dirfd);
    return rc;
}

/* 处理一条待清理路径：先复核类别与保护规则，再按需删除。
 * 所有删除（WebUI 提交的 clean、一键清理、名单执行）都经过这里。 */
static int clean_one(const char *raw_line, int apply, uint64_t known_size, CleanResult *res) {
    const char *reject = NULL;
    const DeepRule *rule = NULL;
    struct stat st;
    time_t cutoff = 0;
    int scope = SCOPE_SYS, rootsegs = 0, n = 0, uid = -1, ri = -1, is_manual_file = 0;
    char canon_buf[PATH_LEN * 2], pkg[PKG_LEN] = "", copy[PATH_LEN * 2], segs[PATH_SEGS_MAX][DEEP_NAME_MAX], cpkg[PKG_LEN];
    const char *line = raw_line;
    memset(res, 0, sizeof *res);
    res->status = "rejected";
    res->reason = "";
    res->category = "system_junk";
    res->desc = "";
    if (!raw_line || !raw_line[0] || raw_line[0] == '#') { res->reason = "empty"; return 0; }
    if (raw_line[0] != '/') reject = "not_absolute";
    else if (has_dotdot_segment(raw_line)) reject = "path_traversal";
    else if (strpbrk(raw_line, "\"'`|;&$<>")) reject = "illegal_char";
    else if (canonicalize_lexical_path(raw_line, canon_buf, sizeof(canon_buf), 0) != 0) reject = "path_traversal";
    else line = canon_buf;

    if (!reject) {
        if (cache_path_package(line, cpkg, sizeof(cpkg)) && path_is_allowed(line)) {
            res->category = "app_cache";
        } else if (system_rule_allows(line) && !whitelist_path_match(line)) {
            res->category = "system_junk";
        } else if (is_manual_corpse_path(line) && !whitelist_path_match(line)) {
            res->category = "leftover";
        } else {
            ri = deep_match_path(line, g_clean_tiers, &scope, pkg, sizeof(pkg), &uid);
            if (ri >= 0) {
                rule = &g_deep_rules[ri];
                res->category = rule->category;
                res->desc = rule->desc;
                cutoff = rule->min_age_days ? time(NULL) - (time_t)rule->min_age_days * 86400 : 0;
            } else if (path_is_allowed(line)) {
                if (is_manual_shared_file_path(line)) { res->category = "manual_file"; is_manual_file = 1; }
                else res->category = "system_junk";
            } else {
                reject = "outside_allowed_roots";
            }
        }
    }
    if (!reject && path_has_symlink(line)) reject = "symlink_component";
    if (!reject && lstat(line, &st) != 0) reject = "not_found";
    if (!reject && is_manual_file && !S_ISREG(st.st_mode)) reject = "manual_file_only";
    if (!reject && !S_ISDIR(st.st_mode) && !S_ISREG(st.st_mode)) reject = "not_regular";
    if (!reject && cache_path_package(line, cpkg, sizeof(cpkg))) {
        App *a = find_app(cpkg);
        if (whitelist_pkg_match(cpkg)) reject = "whitelisted_package";
        else if (g_clean_skip_running && a && uid_is_running(a->uid)) reject = "app_running";
    }
    if (!reject && rule) {
        const char *g;
        snprintf(copy, sizeof(copy), "%s", line);
        n = split_path_scope(copy, &scope, pkg, sizeof(pkg), segs, &rootsegs);
        g = (n < 0) ? "protected_path" : deep_guard(line, scope, pkg, segs, n, rootsegs, rule->tier != TIER_LIST);
        if (g) reject = g;
        else if (g_data_saver && rule->cost_high) reject = "data_saver";
        else if (whitelist_path_match(line) || (*pkg && whitelist_pkg_match(pkg))) reject = "whitelisted";
        else if (!(rule->tier & (TIER_BASIC | TIER_LIST)) && !rule->running_ok &&
                 !g_clean_include_running && uid >= 0 && uid_is_running(uid)) reject = "app_running";
    }
    if (reject) {
        res->reason = reject;
        return 0;
    }
    if (!apply) {
        /* 调用方已经按规则统计过大小（含时间条件）时直接沿用，避免重复扫描。 */
        uint64_t sz = (known_size != (uint64_t)-1) ? known_size
            : (S_ISDIR(st.st_mode) ? dir_size(line, 0) : (uint64_t)st.st_size);
        res->status = "would_delete";
        res->freed = sz;
        return 0;
    }
    {
        int removed = 0, removed_dirs = 0, failed = 0, kept = 0;
        uint64_t freed;
        if (S_ISDIR(st.st_mode)) {
            freed = clear_dir_contents_age(line, cutoff, &removed, &removed_dirs, &kept, &failed, 1);
            /* 规则标明 remove，或这是已卸载应用的残留目录：清空后连目录本身一起删除。 */
            if ((rule && rule->remove) || !strcmp(res->category, "leftover")) {
                if (failed == 0 && kept == 0) {
                    if (unlink_emptied_dir_nofollow(line) == 0) removed_dirs++;
                    else failed++;
                }
            }
        } else {
            freed = 0;
            if (unlink_regular_file_nofollow(line, cutoff, &freed, &kept) != 0) { freed = 0; failed = 1; }
            else if (!kept) removed = 1;
        }
        res->removed = removed;
        res->removed_dirs = removed_dirs;
        res->kept = kept;
        res->failed = failed;
        res->freed = freed;
        res->status = (failed == 0) ? "deleted" : "partial";
    }
    return 0;
}

/* 从标准输入读取路径并清理。默认只预演，必须显式 --apply 才真正删除。 */
static int cmd_clean(int apply) {
    char line[PATH_LEN * 2];
    time_t started = time(NULL);
    int first = 1, ok_count = 0, fail_count = 0, skip_count = 0, total_removed = 0;
    uint64_t total_freed = 0;
    int total_removed_dirs = 0;
    /* 加载应用清单以支持 --skip-running 及深度规则的运行状态判断；沙箱测试缺少 packages.list 时不阻断执行 */
    load_packages();
    printf("{\"ok\":true,\"dry_run\":%s,\"results\":[", apply ? "false" : "true");
    while (fgets(line, sizeof(line), stdin)) {
        CleanResult res;
        char *nl = strpbrk(line, "\r\n");
        if (nl) *nl = '\0';
        clean_one(line, apply, (uint64_t)-1, &res);
        if (!strcmp(res.reason, "empty")) continue;

        if (!first) putchar(',');
        first = 0;
        printf("{\"path\":");
        json_str(line);
        printf(",\"category\":\"%s\",\"desc\":", res.category);
        json_str(res.desc);
        if (!strcmp(res.status, "rejected")) {
            skip_count++;
            printf(",\"status\":\"rejected\",\"reason\":\"%s\"}", res.reason);
            continue;
        }
        total_freed += res.freed;
        total_removed += res.removed;
        total_removed_dirs += res.removed_dirs;
        if (!strcmp(res.status, "would_delete")) {
            printf(",\"status\":\"would_delete\",\"size\":%llu}", (unsigned long long)res.freed);
            continue;
        }
        if (!strcmp(res.status, "deleted")) ok_count++;
        else fail_count++;
        printf(",\"status\":\"%s\",\"size\":%llu,\"removed\":%d,\"removed_dirs\":%d,\"kept\":%d,\"failed\":%d}",
               res.status, (unsigned long long)res.freed, res.removed, res.removed_dirs, res.kept, res.failed);
    }
    printf("],\"deleted\":%d,\"failed\":%d,\"rejected\":%d,\"freed_size\":%llu,\"freed_bytes\":%llu,\"removed\":%d,\"removed_dirs\":%d,\"elapsed_ms\":%lld}\n",
           ok_count, fail_count, skip_count, (unsigned long long)total_freed, (unsigned long long)total_freed, total_removed, total_removed_dirs,
           (long long)(time(NULL) - started) * 1000);
    return 0;
}

/* ---------- 深度扫描命令 ---------- */
static int cmd_deep(int tiers, long min_bytes, int limit, int offset, const char *category,
                    const char *rules_file, int include_running) {
    uint64_t total = 0;
    int i, begin, emitted, shown, blocked = 0, running = 0;
    if (load_packages() < 0) return 2;
    if (deep_rules_load(rules_file) < 0) return 2;
    lower_priority(0);
    deep_scan(tiers);
    deep_finalize(include_running, 1);
    qsort(g_items, g_item_count, sizeof(DeepItem), cmp_item_size);
    g_cat_count = 0;
    for (i = 0; i < g_item_count; i++) {
        DeepItem *it = &g_items[i];
        const char *cat = g_deep_rules[it->rule].category;
        if (it->blocked) { blocked++; continue; }
        if (it->bytes < (uint64_t)min_bytes) continue;
        if (!it->bytes && !it->recent) continue;
        if (category && strcmp(category, cat)) continue;
        cat_stat(cat)->count++;
        cat_stat(cat)->bytes += it->bytes;
        cat_stat(cat)->cleanable += it->bytes;
        cat_stat(cat)->cleanable_count++;
        total += it->bytes;
    }
    printf("{\"ok\":true,\"tiers\":\"%s\",\"total_size\":%llu,\"items\":[",
           tier_list(tiers), (unsigned long long)total);
    begin = (offset > 0) ? offset : 0;
    shown = 0;
    emitted = 0;
    for (i = 0; i < g_item_count && (!limit || emitted < limit); i++) {
        DeepItem *it = &g_items[i];
        const DeepRule *r = &g_deep_rules[it->rule];
        if (it->blocked) continue;
        if (it->bytes < (uint64_t)min_bytes) continue;
        if (!it->bytes && !it->recent && min_bytes == 0) continue;     /* 没有可清理内容的空目录不展示 */
        if (category && strcmp(category, r->category)) continue;
        shown++;
        if (shown <= begin) continue;
        if (emitted) putchar(',');
        if (it->running) running++;
        printf("{\"path\":");
        json_str(it->path);
        printf(",\"size\":%llu,\"recent\":%llu,\"category\":\"%s\",\"label\":",
               (unsigned long long)it->bytes, (unsigned long long)it->recent, r->category);
        json_str(category_label(r->category));
        printf(",\"tier\":\"%s\",\"package\":", tier_name(r->tier));
        json_str(it->pkg);
        printf(",\"desc\":");
        json_str(r->desc);
        printf(",\"mode\":\"%s\",\"running\":%s,\"cleanup_allowed\":true}",
               r->remove ? "remove" : "clear", it->running ? "true" : "false");
        emitted++;
    }
    /* 被挡住的条目也输出（最多 300 条），界面据此说明"应用正在运行"或"已在白名单"。 */
    for (i = 0, shown = 0; i < g_item_count && shown < 300; i++) {
        DeepItem *it = &g_items[i];
        const DeepRule *r = &g_deep_rules[it->rule];
        if (!it->blocked || !strcmp(it->reason, "covered")) continue;
        if (it->bytes < (uint64_t)min_bytes) continue;
        if (!it->bytes && !it->recent) continue;
        if (category && strcmp(category, r->category)) continue;
        if (emitted) putchar(',');
        printf("{\"path\":");
        json_str(it->path);
        printf(",\"size\":%llu,\"category\":\"%s\",\"label\":", (unsigned long long)it->bytes, r->category);
        json_str(category_label(r->category));
        printf(",\"tier\":\"%s\",\"package\":", tier_name(r->tier));
        json_str(it->pkg);
        printf(",\"desc\":");
        json_str(r->desc);
        printf(",\"running\":%s,\"cleanup_allowed\":false,\"reason\":\"%s\"}",
               it->running ? "true" : "false", it->reason);
        emitted++;
        shown++;
    }
    printf("],\"shown\":%d,\"blocked\":%d,\"running\":%d,\"scanned_entries\":%ld,\"truncated\":%s,\"errors\":%ld",
           emitted, blocked, running, g_deep_entries, g_deep_truncated ? "true" : "false", g_deep_errors);
    print_cat_stats("categories", 0);
    printf("}\n");
    return 0;
}

/* 名单执行：把黑名单 / MT 名单交给引擎。不加 --apply 时只列出命中项和大小。 */
static int cmd_lists(int apply, const char * const files[], const char * const categories[], int nlists,
                     const char *whitelist_file, int limit) {
    int i, emitted = 0, blocked = 0, rejected = 0, failed = 0, removed = 0, removed_dirs = 0;
    uint64_t total = 0, freed_total = 0;
    if (load_packages() < 0) return 2;
    if (load_whitelist(whitelist_file) < 0) {
        printf("{\"ok\":false,\"error\":\"whitelist_invalid\"}\n");
        return 2;
    }
    g_clean_tiers = TIER_LIST;
    g_clean_skip_running = 0;
    if (lists_load(files, categories, nlists) < 0) return 2;
    lower_priority(1);
    deep_scan(TIER_LIST);
    deep_finalize(0, 1);
    qsort(g_items, g_item_count, sizeof(DeepItem), cmp_item_size);
    printf("{\"ok\":true,\"dry_run\":%s,\"items\":[", apply ? "false" : "true");
    for (i = 0; i < g_item_count; i++) {
        DeepItem *it = &g_items[i];
        const DeepRule *r = &g_deep_rules[it->rule];
        CleanResult res;
        const char *status = "";
        if (it->blocked) {
            /* 被保护规则拦下的名单条目也列出来，方便用户核对名单。 */
            blocked++;
            if (!apply && emitted < limit && strcmp(it->reason, "covered")) {
                if (emitted) putchar(',');
                printf("{\"path\":");
                json_str(it->path);
                printf(",\"size\":%llu,\"category\":\"%s\",\"status\":\"blocked\",\"reason\":\"%s\"}",
                       (unsigned long long)it->bytes, r->category, it->reason);
                emitted++;
            }
            continue;
        }
        if (!apply) {
            total += it->bytes;
            cat_stat(r->category)->count++;
            cat_stat(r->category)->bytes += it->bytes;
        } else {
            clean_one(it->path, 1, it->bytes, &res);
            status = res.status;
            if (!strcmp(status, "rejected")) { rejected++; it->reason = res.reason; }
            else {
                freed_total += res.freed;
                removed += res.removed;
                removed_dirs += res.removed_dirs;
                cat_stat(r->category)->count++;
                cat_stat(r->category)->bytes += res.freed;
                if (strcmp(status, "deleted")) { failed++; cat_stat(r->category)->failed++; }
            }
        }
        if (emitted < limit) {
            if (emitted) putchar(',');
            printf("{\"path\":");
            json_str(it->path);
            printf(",\"size\":%llu,\"category\":\"%s\",\"status\":\"%s\"",
                   (unsigned long long)it->bytes, r->category, apply ? status : "would_delete");
            if (it->reason && *it->reason) printf(",\"reason\":\"%s\"", it->reason);
            putchar('}');
            emitted++;
        }
    }
    printf("],\"shown\":%d,\"blocked\":%d,\"rejected\":%d,\"failed\":%d,\"total_size\":%llu,\"freed_size\":%llu,\"freed_bytes\":%llu,\"removed\":%d,\"removed_dirs\":%d",
           emitted, blocked, rejected, failed, (unsigned long long)total, (unsigned long long)freed_total, (unsigned long long)freed_total, removed, removed_dirs);
    print_cat_stats("categories", 1);
    printf("}\n");
    return 0;
}

/* ---------- 一键清理：扫描、复核、删除在同一步完成，按类别汇总 ---------- */
static int cmd_runclean(int apply, int tiers, const char *deep_rules_file, const char *rules_file,
                        const char *whitelist_file, int skip_running) {
    CacheEntry *entries = NULL;
    char vendor[32];
    time_t started = time(NULL);
    int i, count;

    lower_priority(1);
    if (load_packages() < 0) return 2;
    if (load_whitelist(whitelist_file) < 0) {
        printf("{\"ok\":false,\"error\":\"whitelist_invalid\"}\n");
        return 2;
    }
    if (deep_rules_load(deep_rules_file) < 0) return 2;
    g_clean_tiers = (tiers | TIER_BASIC) & ~TIER_LIST;
    g_clean_skip_running = skip_running;
    detect_vendor(vendor, sizeof(vendor));
    if (load_rules(rules_file, vendor) < 0) { fprintf(stderr, "ERR load system rules\n"); return 2; }
    g_cat_count = 0;
    g_run_rejected = g_run_items = g_run_failed = g_run_removed = g_run_removed_dirs = 0;
    g_run_total = 0;

    /* 1. 应用缓存 */
    tree_budget_reset();
    g_err_count = 0;
    count = scan_cache_entries(0, skip_running, &entries);
    if (count < 0 || !entries) { fprintf(stderr, "ERR oom\n"); return 2; }
    for (i = 0; i < count; i++) {
        CacheEntry *e = &entries[i];
        int k;
        if (e->partial) continue;
        for (k = 0; k < 3; k++) {
            const char *p = (k == 0) ? e->p1 : (k == 1) ? e->p2 : e->p3;
            uint64_t sz = (k == 0) ? e->s1 : (k == 1) ? e->s2 : e->s3;
            CleanResult res;
            if (!sz) continue;
            clean_one(p, apply, sz, &res);
            runclean_accum(&res);
        }
    }
    free(entries);

    /* 2. 系统垃圾（规则表里 L1/L2 的具体目录） */
    g_sysmatch_count = 0;
    for (i = 0; i < g_rule_count; i++) {
        int hits = 0;
        uint64_t sz = 0;
        if (!strcmp(g_rules[i].risk, "L4")) continue;
        g_expanding_rule = i;
        expand_and_scan(g_rules[i].path, &sz, &hits);
    }
    for (i = 0; i < g_sysmatch_count; i++) {
        SysMatch *m = &g_sysmatches[i];
        const Rule *r = &g_rules[m->rule];
        CleanResult res;
        if (strcmp(r->risk, "L1") && strcmp(r->risk, "L2")) continue;
        if (system_forbidden(m->path) || whitelist_path_match(m->path)) continue;
        clean_one(m->path, apply, m->size, &res);
        runclean_accum(&res);
    }

    /* 3. 深度规则（普通垃圾、可重新生成的缓存、用户选定的类别） */
    {
        /* 普通垃圾始终处理；深度和专项按用户开启的档位。 */
        deep_scan(TIER_BASIC | (tiers & (TIER_DEEP | TIER_SPECIAL)));
        deep_finalize(0, 1);
        for (i = 0; i < g_item_count; i++) {
            DeepItem *it = &g_items[i];
            CleanResult res;
            if (it->blocked || it->bytes == 0) continue;
            clean_one(it->path, apply, it->bytes, &res);
            runclean_accum(&res);
        }
    }
    printf("{\"ok\":true,\"dry_run\":%s", apply ? "false" : "true");
    print_cat_stats("categories", 1);
    printf(",\"total_items\":%d,\"total_bytes\":%llu,\"freed_bytes\":%llu,\"removed\":%d,\"removed_dirs\":%d,\"rejected\":%d,\"failed\":%d,\"cache_truncated\":%s,\"deep_truncated\":%s,\"elapsed_ms\":%lld}\n",
           g_run_items, (unsigned long long)g_run_total, (unsigned long long)g_run_total, g_run_removed, g_run_removed_dirs, g_run_rejected, g_run_failed,
           g_tree_truncated ? "true" : "false", g_deep_truncated ? "true" : "false",
           (long long)(time(NULL) - started) * 1000);
    return 0;
}

/* ---------- 存储分析 ---------- */

typedef struct { char path[PATH_LEN]; uint64_t size; } BigFile;
#define TOPN 50
static BigFile g_top[TOPN];
static int g_top_count = 0;

static void top_insert(const char *path, uint64_t size) {
    if (g_top_count < TOPN) {
        snprintf(g_top[g_top_count].path, sizeof(g_top[g_top_count].path), "%.500s", path);
        g_top[g_top_count].size = size;
        g_top_count++;
    } else {
        int min_i = 0;
        for (int i = 1; i < TOPN; i++) if (g_top[i].size < g_top[min_i].size) min_i = i;
        if (size <= g_top[min_i].size) return;
        snprintf(g_top[min_i].path, sizeof(g_top[min_i].path), "%.500s", path);
        g_top[min_i].size = size;
    }
}

/* 类型统计：按扩展名归到有限几类，避免为每个后缀都建一个桶 */
static uint64_t g_type_bytes[8];
static long g_type_count[8];
static const char *g_type_name[8] = {"image", "video", "audio", "archive", "apk", "doc", "other", "unknown"};

static const char *ext_of(const char *name) {
    const char *dot = strrchr(name, '.');
    if (!dot || dot == name) return "unknown";
    return dot + 1;
}

static int type_index(const char *ext) {
    static const char *img[] = {"jpg","jpeg","png","gif","webp","bmp","heic","heif","raw","dng",NULL};
    static const char *vid[] = {"mp4","mkv","mov","avi","webm","3gp","flv","ts","m4v",NULL};
    static const char *aud[] = {"mp3","wav","flac","aac","m4a","ogg","opus","amr","ape",NULL};
    static const char *arc[] = {"zip","rar","7z","tar","gz","bz2","xz","zst",NULL};
    static const char *doc[] = {"pdf","doc","docx","xls","xlsx","ppt","pptx","txt","md",NULL};
    char low[16];
    size_t i = 0;
    for (; ext[i] && i < sizeof(low) - 1; i++) low[i] = (char)((ext[i] >= 'A' && ext[i] <= 'Z') ? ext[i] + 32 : ext[i]);
    low[i] = '\0';
    for (int k = 0; img[k]; k++) if (!strcmp(low, img[k])) return 0;
    for (int k = 0; vid[k]; k++) if (!strcmp(low, vid[k])) return 1;
    for (int k = 0; aud[k]; k++) if (!strcmp(low, aud[k])) return 2;
    for (int k = 0; arc[k]; k++) if (!strcmp(low, arc[k])) return 3;
    if (!strcmp(low, "apk") || !strcmp(low, "apks") || !strcmp(low, "xapk") || !strcmp(low, "apkm")) return 4;
    for (int k = 0; doc[k]; k++) if (!strcmp(low, doc[k])) return 5;
    if (!strcmp(low, "unknown")) return 7;
    return 6;
}

/* 共享存储可能包含数十万条目；设置硬上限，避免 WebView / root 桥接无限等待。 */
#define STORAGE_ENTRY_BUDGET 250000
#define STORAGE_TIME_BUDGET_SECONDS 15
static uint64_t g_walk_bytes = 0;
static long g_walk_files = 0;
static long g_walk_entries = 0;
static long g_walk_errors = 0;
static int g_walk_truncated = 0;
static time_t g_walk_started = 0;

static int storage_budget_exhausted(void) {
    if (g_walk_entries >= STORAGE_ENTRY_BUDGET ||
        (g_walk_started && time(NULL) - g_walk_started >= STORAGE_TIME_BUDGET_SECONDS)) {
        g_walk_truncated = 1;
        return 1;
    }
    return 0;
}

static void walk_storage(const char *path, int depth) {
    if (depth > 20) { g_walk_truncated = 1; return; }
    if (storage_budget_exhausted()) return;
    DIR *d = opendir(path);
    if (!d) { g_walk_errors++; return; }
    struct dirent *e;
    char child[PATH_LEN * 2];
    while ((e = readdir(d)) != NULL) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (!strcmp(e->d_name, ".autopurge_quarantine")) continue;
        if (storage_budget_exhausted()) break;
        g_walk_entries++;
        int n = snprintf(child, sizeof(child), "%s/%.200s", path, e->d_name);
        if (n <= 0 || (size_t)n >= sizeof(child)) { g_walk_errors++; continue; }
        if (whitelist_path_match(child)) continue;
        struct stat st;
        if (lstat(child, &st) != 0) { g_walk_errors++; continue; }
        if (S_ISLNK(st.st_mode)) continue;
        if (S_ISDIR(st.st_mode)) {
            /* 跳过应用缓存目录，那是 AppCleaner 的活，避免同一批字节被统计两次 */
            if (strcasestr(child, "/Android/data") || strcasestr(child, "/Android/obb")) continue;
            walk_storage(child, depth + 1);
        } else if (S_ISREG(st.st_mode)) {
            uint64_t sz = (uint64_t)st.st_size;
            g_walk_bytes += sz;
            g_walk_files++;
            if (sz >= 10 * 1024 * 1024) top_insert(child, sz);
            int ti = type_index(ext_of(e->d_name));
            g_type_bytes[ti] += sz;
            g_type_count[ti]++;
        }
    }
    closedir(d);
}

static int cmp_big(const void *a, const void *b) {
    const BigFile *x = (const BigFile *)a, *y = (const BigFile *)b;
    if (x->size < y->size) return 1;
    if (x->size > y->size) return -1;
    return 0;
}

static int resolve_shared_scan_root(const char *root, char *resolved, size_t cap);

static int cmd_storage(const char *root, const char *whitelist_file) {
    char resolved[PATH_LEN];
    if (resolve_shared_scan_root(root, resolved, sizeof(resolved)) != 0) {
        fprintf(stderr, "ERR inaccessible shared-storage root: %s (%s)\n",
            root ? root : "(null)", strerror(errno));
        return 1;
    }
    if (load_whitelist(whitelist_file) < 0) {
        printf("{\"ok\":false,\"error\":\"whitelist_invalid\"}\n");
        return 2;
    }
    root = resolved;
    g_walk_bytes = 0; g_walk_files = 0; g_walk_entries = 0;
    g_walk_errors = 0; g_walk_truncated = 0; g_walk_started = time(NULL);
    g_top_count = 0;
    memset(g_type_bytes, 0, sizeof(g_type_bytes));
    memset(g_type_count, 0, sizeof(g_type_count));
    walk_storage(root, 0);
    qsort(g_top, g_top_count, sizeof(BigFile), cmp_big);

    printf("{\"ok\":true,\"root\":");
    json_str(root);
    printf(",\"total_bytes\":%llu,\"files\":%ld,\"scanned_entries\":%ld,\"truncated\":%s,\"errors\":%ld,\"top_files\":[",
           (unsigned long long)g_walk_bytes, g_walk_files, g_walk_entries,
           g_walk_truncated ? "true" : "false", g_walk_errors);
    for (int i = 0; i < g_top_count; i++) {
        if (i) putchar(',');
        printf("{\"path\":");
        json_str(g_top[i].path);
        printf(",\"size\":%llu}", (unsigned long long)g_top[i].size);
    }
    printf("],\"types\":[");
    int first = 1;
    for (int i = 0; i < 8; i++) {
        if (!g_type_count[i]) continue;
        if (!first) putchar(',');
        first = 0;
        printf("{\"type\":\"%s\",\"bytes\":%llu,\"files\":%ld}",
               g_type_name[i], (unsigned long long)g_type_bytes[i], g_type_count[i]);
    }
    printf("]}\n");
    return 0;
}



/* ---------- 重复文件识别（只读，不执行删除） ---------- */
#define DUP_ENTRY_BUDGET 100000
#define DUP_TIME_BUDGET_SECONDS 12
#define DUP_HASH_BYTE_BUDGET (128ULL * 1024ULL * 1024ULL)
#define DUP_COMPARE_BYTE_BUDGET (128ULL * 1024ULL * 1024ULL)
#define DUP_MAX_FILES 4096
#define DUP_MIN_BYTES (1024ULL * 1024ULL)

typedef struct {
    char path[PATH_LEN * 2];
    uint64_t size;
    uint64_t hash;
    int hashed;
    int emitted;
} DupFile;

static DupFile g_dup_files[DUP_MAX_FILES];
static int g_dup_count;
static long g_dup_entries;
static long g_dup_errors;
static uint64_t g_dup_hash_bytes;
static uint64_t g_dup_compare_bytes;
static int g_dup_truncated;
static time_t g_dup_started;

static int dup_budget_exhausted(void) {
    if (g_dup_entries >= DUP_ENTRY_BUDGET ||
        g_dup_hash_bytes >= DUP_HASH_BYTE_BUDGET ||
        (g_dup_started && time(NULL) - g_dup_started >= DUP_TIME_BUDGET_SECONDS)) {
        g_dup_truncated = 1;
        return 1;
    }
    return 0;
}

static void walk_duplicates(const char *path, int depth, uint64_t min_size) {
    if (depth > 20) { g_dup_truncated = 1; return; }
    if (dup_budget_exhausted()) return;
    DIR *d = opendir(path);
    if (!d) { g_dup_errors++; return; }
    struct dirent *e;
    char child[PATH_LEN * 2];
    while ((e = readdir(d)) != NULL) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (!strcmp(e->d_name, ".autopurge_quarantine")) continue;
        if (dup_budget_exhausted()) break;
        g_dup_entries++;
        int n = snprintf(child, sizeof(child), "%s/%.500s", path, e->d_name);
        if (n < 0 || (size_t)n >= sizeof(child)) { g_dup_errors++; continue; }
        if (whitelist_path_match(child)) continue;
        struct stat st;
        if (lstat(child, &st) != 0) { g_dup_errors++; continue; }
        if (S_ISLNK(st.st_mode)) continue;
        if (S_ISDIR(st.st_mode)) {
            /* 应用私有数据和 OBB 不属于普通共享文件整理范围。 */
            if (strcasestr(child, "/Android/data") || strcasestr(child, "/Android/obb")) continue;
            walk_duplicates(child, depth + 1, min_size);
        } else if (S_ISREG(st.st_mode) && (uint64_t)st.st_size >= min_size) {
            if (g_dup_count >= DUP_MAX_FILES) { g_dup_truncated = 1; continue; }
            DupFile *it = &g_dup_files[g_dup_count++];
            snprintf(it->path, sizeof(it->path), "%s", child);
            it->size = (uint64_t)st.st_size;
            it->hash = 0;
            it->hashed = 0;
            it->emitted = 0;
        }
    }
    closedir(d);
}

static int cmp_dup_size(const void *a, const void *b) {
    const DupFile *x = (const DupFile *)a, *y = (const DupFile *)b;
    if (x->size < y->size) return -1;
    if (x->size > y->size) return 1;
    return strcmp(x->path, y->path);
}

/* FNV-1a 仅用于快速分桶；最终仍逐字节核对，避免哈希碰撞导致误报。 */
static int dup_hash_file(DupFile *it) {
    FILE *f = fopen(it->path, "rb");
    if (!f) { g_dup_errors++; return -1; }
    unsigned char buf[32768];
    uint64_t h = 14695981039346656037ULL;
    size_t n;
    while ((n = fread(buf, 1, sizeof(buf), f)) > 0) {
        if (g_dup_hash_bytes + n > DUP_HASH_BYTE_BUDGET ||
            (g_dup_started && time(NULL) - g_dup_started >= DUP_TIME_BUDGET_SECONDS)) {
            g_dup_truncated = 1;
            fclose(f);
            return -1;
        }
        g_dup_hash_bytes += n;
        for (size_t i = 0; i < n; i++) {
            h ^= buf[i];
            h *= 1099511628211ULL;
        }
    }
    if (ferror(f)) { g_dup_errors++; fclose(f); return -1; }
    fclose(f);
    it->hash = h;
    it->hashed = 1;
    return 0;
}

static int dup_files_equal(const char *a, const char *b) {
    FILE *fa = fopen(a, "rb"), *fb = fopen(b, "rb");
    if (!fa || !fb) {
        if (fa) fclose(fa);
        if (fb) fclose(fb);
        g_dup_errors++;
        return 0;
    }
    unsigned char ba[32768], bb[32768];
    int equal = 1;
    for (;;) {
        if (g_dup_compare_bytes >= DUP_COMPARE_BYTE_BUDGET ||
            (g_dup_started && time(NULL) - g_dup_started >= DUP_TIME_BUDGET_SECONDS)) {
            g_dup_truncated = 1;
            equal = 0;
            break;
        }
        size_t na = fread(ba, 1, sizeof(ba), fa);
        size_t nb = fread(bb, 1, sizeof(bb), fb);
        g_dup_compare_bytes += na;
        if (na != nb || memcmp(ba, bb, na) != 0) { equal = 0; break; }
        if (na == 0) {
            if (ferror(fa) || ferror(fb)) { g_dup_errors++; equal = 0; }
            break;
        }
    }
    fclose(fa);
    fclose(fb);
    return equal;
}

static int resolve_shared_scan_root(const char *root, char *resolved, size_t cap) {
    if (!root || root[0] != '/' || strstr(root, "/../") || strstr(root, "/..")) return -1;
    if (strcmp(root, "/sdcard") == 0 ||
        strcmp(root, "/storage/emulated/0") == 0 ||
        strcmp(root, "/data/media/0") == 0) {
        /* /sdcard 与 /storage/emulated/0 在部分 ROM 上经过 FUSE；
           Root 扫描直接访问底层共享存储目录，避免 FUSE 返回 EACCES。 */
        const char *candidates[] = {"/data/media/0", "/storage/emulated/0"};
        for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
            DIR *probe = opendir(candidates[i]);
            if (!probe) continue;
            closedir(probe);
            if (strlen(candidates[i]) + 1 > cap) return -1;
            snprintf(resolved, cap, "%s", candidates[i]);
            return 0;
        }
        return -1;
    }
    /* 非生产路径仅用于隔离测试夹具；拒绝软链接根目录。 */
    struct stat st;
    if (lstat(root, &st) != 0 || !S_ISDIR(st.st_mode)) return -1;
    if (strlen(root) + 1 > cap) return -1;
    snprintf(resolved, cap, "%s", root);
    return 0;
}

static int cmd_duplicates(const char *root, uint64_t min_size, const char *whitelist_file) {
    char resolved[PATH_LEN];
    if (resolve_shared_scan_root(root, resolved, sizeof(resolved)) != 0) {
        fprintf(stderr, "ERR invalid or inaccessible shared-storage root: %s (%s)\n",
            root ? root : "(null)", strerror(errno));
        return 1;
    }
    if (load_whitelist(whitelist_file) < 0) {
        printf("{\"ok\":false,\"error\":\"whitelist_invalid\"}\n");
        return 2;
    }
    root = resolved;
    g_dup_count = 0;
    g_dup_entries = 0;
    g_dup_errors = 0;
    g_dup_hash_bytes = 0;
    g_dup_compare_bytes = 0;
    g_dup_truncated = 0;
    g_dup_started = time(NULL);
    walk_duplicates(root, 0, min_size);
    qsort(g_dup_files, g_dup_count, sizeof(DupFile), cmp_dup_size);

    /* 仅对相同大小的候选计算哈希，显著减少读盘量。 */
    for (int i = 0; i < g_dup_count;) {
        int end = i + 1;
        while (end < g_dup_count && g_dup_files[end].size == g_dup_files[i].size) end++;
        if (end - i > 1) {
            for (int j = i; j < end; j++) {
                if (dup_budget_exhausted()) break;
                dup_hash_file(&g_dup_files[j]);
            }
        }
        i = end;
        if (g_dup_truncated) break;
    }

    printf("{\"ok\":true,\"root\":");
    json_str(root);
    printf(",\"min_size\":%llu,\"scanned_entries\":%ld,\"candidate_files\":%d,\"hashed_bytes\":%llu,\"groups\":[",
        (unsigned long long)min_size, g_dup_entries, g_dup_count,
        (unsigned long long)g_dup_hash_bytes);

    int first_group = 1;
    uint64_t duplicate_bytes = 0;
    int duplicate_files = 0;
    for (int i = 0; i < g_dup_count; i++) {
        DupFile *base = &g_dup_files[i];
        struct stat bst;
        if (base->emitted || !base->hashed) continue;
        if (lstat(base->path, &bst) != 0) continue;
        int matches[DUP_MAX_FILES];
        int match_count = 0;
        matches[match_count++] = i;
        for (int j = i + 1; j < g_dup_count; j++) {
            DupFile *other = &g_dup_files[j];
            struct stat ost;
            if (other->size > base->size) break;
            if (!other->hashed || other->size != base->size || other->hash != base->hash || other->emitted) continue;
            if (lstat(other->path, &ost) == 0 && ost.st_dev == bst.st_dev && ost.st_ino == bst.st_ino) {
                other->emitted = 1; /* 硬链接同一 inode 不计为可释放重复文件 */
                continue;
            }
            if (dup_files_equal(base->path, other->path)) {
                matches[match_count++] = j;
                other->emitted = 1;
            }
            if (g_dup_truncated) break;
        }
        if (match_count < 2) continue;
        base->emitted = 1;
        if (!first_group) putchar(',');
        first_group = 0;
        printf("{\"size\":%llu,\"files\":[", (unsigned long long)base->size);
        for (int k = 0; k < match_count; k++) {
            struct stat mst;
            long long mtime = 0;
            if (lstat(g_dup_files[matches[k]].path, &mst) == 0) mtime = (long long)mst.st_mtime;
            if (k) putchar(',');
            printf("{\"path\":");
            json_str(g_dup_files[matches[k]].path);
            printf(",\"mtime\":%lld}", mtime);
        }
        printf("]}");
        duplicate_bytes += base->size * (uint64_t)(match_count - 1);
        duplicate_files += match_count;
    }
    printf("],\"compared_bytes\":%llu,\"truncated\":%s,\"errors\":%ld,\"duplicate_bytes_reclaimable\":%llu,\"duplicate_file_count\":%d}\n",
        (unsigned long long)g_dup_compare_bytes, g_dup_truncated ? "true" : "false", g_dup_errors,
        (unsigned long long)duplicate_bytes, duplicate_files);
    return 0;
}

/* ---------- 安装包发现（只读，不参与自动清理） ---------- */
#define APK_MAX 500
#define APK_SCAN_ENTRY_BUDGET 100000
#define APK_SCAN_TIME_BUDGET_SECONDS 10
typedef struct {
    char path[PATH_LEN];
    uint64_t size;
    int zip_header_valid;
} ApkEntry;
static ApkEntry g_apks[APK_MAX];
static int g_apk_count = 0;
static long g_apk_total = 0;
static long g_apk_scanned_entries = 0;
static long g_apk_errors = 0;
static int g_apk_truncated = 0;
static time_t g_apk_started = 0;

static int apk_budget_exhausted(void) {
    if (g_apk_scanned_entries >= APK_SCAN_ENTRY_BUDGET ||
        (g_apk_started && time(NULL) - g_apk_started >= APK_SCAN_TIME_BUDGET_SECONDS)) {
        g_apk_truncated = 1;
        return 1;
    }
    return 0;
}

static int is_package_archive(const char *name) {
    const char *ext = ext_of(name);
    char low[16];
    size_t i = 0;
    for (; ext[i] && i < sizeof(low) - 1; i++)
        low[i] = (char)((ext[i] >= 'A' && ext[i] <= 'Z') ? ext[i] + 32 : ext[i]);
    low[i] = '\0';
    return !strcmp(low, "apk") || !strcmp(low, "xapk") ||
           !strcmp(low, "apks") || !strcmp(low, "apkm");
}

static int zip_header_valid(const char *path) {
    unsigned char sig[4];
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    size_t n = fread(sig, 1, sizeof(sig), f);
    fclose(f);
    return n == sizeof(sig) && sig[0] == 'P' && sig[1] == 'K' &&
        ((sig[2] == 3 && sig[3] == 4) ||
         (sig[2] == 5 && sig[3] == 6) ||
         (sig[2] == 7 && sig[3] == 8));
}

static void walk_apk(const char *path, int depth, int limit) {
    if (depth > 24) { g_apk_truncated = 1; return; }
    if (apk_budget_exhausted()) return;
    DIR *d = opendir(path);
    if (!d) { g_apk_errors++; return; }
    struct dirent *e;
    char child[PATH_LEN * 2];
    while ((e = readdir(d)) != NULL) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (apk_budget_exhausted()) break;
        g_apk_scanned_entries++;
        int n = snprintf(child, sizeof(child), "%s/%.500s", path, e->d_name);
        if (n < 0 || (size_t)n >= sizeof(child)) { g_apk_errors++; continue; }
        struct stat st;
        if (lstat(child, &st) != 0) { g_apk_errors++; continue; }
        if (S_ISLNK(st.st_mode)) continue;
        if (S_ISDIR(st.st_mode)) {
            if (strcasestr(child, "/Android/data") || strcasestr(child, "/Android/obb")) continue;
            walk_apk(child, depth + 1, limit);
        } else if (S_ISREG(st.st_mode) && is_package_archive(e->d_name)) {
            g_apk_total++;
            if (g_apk_count < limit && g_apk_count < APK_MAX) {
                ApkEntry *it = &g_apks[g_apk_count++];
                snprintf(it->path, sizeof(it->path), "%.500s", child);
                it->size = (uint64_t)st.st_size;
                it->zip_header_valid = zip_header_valid(child);
            }
        }
    }
    closedir(d);
}

static int cmd_apk(const char *root, int limit) {
    char resolved[PATH_LEN];
    if (resolve_shared_scan_root(root, resolved, sizeof(resolved)) != 0) {
        fprintf(stderr, "ERR invalid or inaccessible shared-storage root: %s (%s)\n",
            root ? root : "(null)", strerror(errno));
        return 1;
    }
    root = resolved;
    if (limit < 1 || limit > APK_MAX) limit = APK_MAX;
    g_apk_count = 0;
    g_apk_total = 0;
    g_apk_scanned_entries = 0;
    g_apk_errors = 0;
    g_apk_truncated = 0;
    g_apk_started = time(NULL);
    walk_apk(root, 0, limit);
    printf("{\"ok\":true,\"root\":");
    json_str(root);
    printf(",\"total\":%ld,\"scanned_entries\":%ld,\"truncated\":%s,\"scan_truncated\":%s,\"errors\":%ld,\"items\":[",
        g_apk_total, g_apk_scanned_entries,
        (g_apk_truncated || g_apk_total > g_apk_count) ? "true" : "false",
        g_apk_truncated ? "true" : "false", g_apk_errors);
    for (int i = 0; i < g_apk_count; i++) {
        if (i) putchar(',');
        printf("{\"path\":");
        json_str(g_apks[i].path);
        printf(",\"name\":");
        json_str(strrchr(g_apks[i].path, '/') ? strrchr(g_apks[i].path, '/') + 1 : g_apks[i].path);
        printf(",\"size\":%llu,\"zip_header_valid\":%s}",
            (unsigned long long)g_apks[i].size,
            g_apks[i].zip_header_valid ? "true" : "false");
    }
    printf("]}\n");
    return 0;
}


/* ---------- 应用总占用 ---------- */
/*
 * cache 只算缓存，用户真正想知道的是"谁在占地方"。
 * 这里统计每个应用的三处实际占用：私有数据目录、外部 Android/data、Android/obb。
 * 只读，不参与清理；清理仍然只碰 cache 与规则表里的路径。
 */
typedef struct {
    char pkg[PKG_LEN];
    int uid;
    uint64_t data_size, ext_size, obb_size;
} AppSize;

static int cmp_appsize(const void *a, const void *b) {
    const AppSize *x = (const AppSize *)a, *y = (const AppSize *)b;
    uint64_t xt = x->data_size + x->ext_size + x->obb_size;
    uint64_t yt = y->data_size + y->ext_size + y->obb_size;
    if (xt < yt) return 1;
    if (xt > yt) return -1;
    return strcmp(x->pkg, y->pkg);
}

static int resolve_user_media_root(int user_id, char *resolved, size_t cap) {
    static int cached_users[64];
    static int cached_status[64];
    static char cached_roots[64][PATH_LEN];
    static int cached_count = 0;
    if (user_id < 0 || !resolved || cap == 0) return -1;
    for (int i = 0; i < cached_count; i++) {
        if (cached_users[i] != user_id) continue;
        if (cached_status[i] != 0) return -2; /* 已知不可访问，不重复计错 */
        size_t len = strlen(cached_roots[i]);
        if (len + 1 > cap) return -1;
        memcpy(resolved, cached_roots[i], len + 1);
        return 0;
    }
    if (cached_count >= 64) return -1;
    char candidate[PATH_LEN] = {0};
    int status = -1;
    if (user_id == 0) {
        status = resolve_shared_scan_root("/sdcard", candidate, sizeof(candidate));
    } else {
        char physical[PATH_LEN], fuse[PATH_LEN];
        int a = snprintf(physical, sizeof(physical), "/data/media/%d", user_id);
        int b = snprintf(fuse, sizeof(fuse), "/storage/emulated/%d", user_id);
        if (a >= 0 && (size_t)a < sizeof(physical) &&
            b >= 0 && (size_t)b < sizeof(fuse)) {
            const char *candidates[] = {physical, fuse};
            for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
                DIR *probe = opendir(candidates[i]);
                if (!probe) continue;
                closedir(probe);
                snprintf(candidate, sizeof(candidate), "%s", candidates[i]);
                status = 0;
                break;
            }
        }
    }
    int slot = cached_count++;
    cached_users[slot] = user_id;
    cached_status[slot] = status;
    if (status != 0) return -1;
    snprintf(cached_roots[slot], sizeof(cached_roots[slot]), "%s", candidate);
    size_t len = strlen(candidate);
    if (len + 1 > cap) return -1;
    memcpy(resolved, candidate, len + 1);
    return 0;
}

/* 应用占用排行要读完整个应用目录，条目远多于缓存扫描，单独给它更宽的预算。 */
#define APPSIZE_ENTRY_BUDGET 3000000L
#define APPSIZE_TIME_BUDGET_SECONDS 60

static int appsize_budget_exhausted(void) {
    if (g_tree_entries >= APPSIZE_ENTRY_BUDGET ||
        (g_tree_started && time(NULL) - g_tree_started >= APPSIZE_TIME_BUDGET_SECONDS)) {
        g_tree_truncated = 1;
        return 1;
    }
    return 0;
}

static int cmd_appsize(int limit) {
    tree_budget_reset();
    g_err_count = 0;
    if (load_packages() < 0) return 2;
    AppSize *arr = calloc(MAX_APPS, sizeof(AppSize));
    if (!arr) return 2;
    int n = 0;

    for (int i = 0; i < g_app_count; i++) {
        App *a = &g_apps[i];
        char p2[PATH_LEN], p3[PATH_LEN], media_root[PATH_LEN];
        int android_user = a->uid >= 100000 ? a->uid / 100000 : 0;
        int data_len;
        if (appsize_budget_exhausted()) break;
        data_len = snprintf(p2, sizeof(p2), "%.470s", a->data_dir);
        if (data_len < 0 || (size_t)data_len >= sizeof(p2)) {
            g_err_count++;
            continue;
        }
        uint64_t d = 0, e = 0, o = 0;
        SizeInfo si;
        if (is_dir(p2) && size_path(p2, 0, APPSIZE_ENTRY_BUDGET - g_tree_entries, &si) == 0) {
            d = si.bytes; g_tree_entries += si.entries; g_err_count += si.errors;
            if (si.truncated) g_tree_truncated = 1;
        }
        int media_rc = resolve_user_media_root(android_user, media_root, sizeof(media_root));
        if (media_rc == 0) {
            int ext_len = snprintf(p2, sizeof(p2), "%.300s/Android/data/%.150s", media_root, a->pkg);
            int obb_len = snprintf(p3, sizeof(p3), "%.300s/Android/obb/%.150s", media_root, a->pkg);
            if (ext_len < 0 || (size_t)ext_len >= sizeof(p2) ||
                obb_len < 0 || (size_t)obb_len >= sizeof(p3)) {
                g_err_count++;
            } else {
                if (is_dir(p2) && size_path(p2, 0, APPSIZE_ENTRY_BUDGET - g_tree_entries, &si) == 0) {
                    e = si.bytes; g_tree_entries += si.entries; g_err_count += si.errors;
                    if (si.truncated) g_tree_truncated = 1;
                }
                if (is_dir(p3) && size_path(p3, 0, APPSIZE_ENTRY_BUDGET - g_tree_entries, &si) == 0) {
                    o = si.bytes; g_tree_entries += si.entries; g_err_count += si.errors;
                    if (si.truncated) g_tree_truncated = 1;
                }
            }
        } else if (media_rc == -1) {
            g_err_count++;
        }
        if (d + e + o == 0) continue;

        AppSize *x = &arr[n++];
        snprintf(x->pkg, sizeof(x->pkg), "%.150s", a->pkg);
        x->uid = a->uid;
        x->data_size = d; x->ext_size = e; x->obb_size = o;
    }

    qsort(arr, n, sizeof(AppSize), cmp_appsize);

    printf("{\"ok\":true,\"apps\":%d,\"items\":[", n);
    int emitted = (limit > 0 && limit < n) ? limit : n;
    uint64_t grand = 0;
    for (int i = 0; i < n; i++) grand += arr[i].data_size + arr[i].ext_size + arr[i].obb_size;
    for (int i = 0; i < emitted; i++) {
        AppSize *x = &arr[i];
        if (i) putchar(',');
        printf("{\"package\":");
        json_str(x->pkg);
        printf(",\"uid\":%d,\"total\":%llu,\"data\":%llu,\"ext\":%llu,\"obb\":%llu}",
               x->uid, (unsigned long long)(x->data_size + x->ext_size + x->obb_size),
               (unsigned long long)x->data_size, (unsigned long long)x->ext_size,
               (unsigned long long)x->obb_size);
    }
    printf("],\"total_all\":%llu,\"scanned_entries\":%ld,\"truncated\":%s,\"errors\":%ld}\n",
           (unsigned long long)grand, g_tree_entries, g_tree_truncated ? "true" : "false", g_err_count);
    free(arr);
    return 0;
}

/* ======================================================================
 * v5.3.0 新增原生能力：
 *   - lock        内核 flock() 原子锁执行器（崩溃自动释放，彻底替代 Shell 目录锁）
 *   - rotate-log  O_NOFOLLOW 安全日志轮转（替代 578 KB 无源码 LogClear）
 *   - drill       交互式目录树下钻统计（按体积降序）
 *   - empty       空文件夹与 0 字节损坏文件扫描/清理
 *   - test-rule   单条路径/通配规则实时试跑器
 *   - quarantine  可恢复安全隔离区（move / list / restore / purge）
 * ====================================================================== */

static int cmd_lock(const char *lockfile, char **cmd_argv) {
    int fd;
    pid_t pid;
    int status = 0;
    if (!lockfile || !cmd_argv || !cmd_argv[0]) return 1;
    fd = open(lockfile, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0) {
        fprintf(stderr, "ERR open lock %s: %s\n", lockfile, strerror(errno));
        return 2;
    }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        close(fd);
        return 11; /* 调用方识别 11 = already_running */
    }
    pid = fork();
    if (pid < 0) {
        close(fd);
        return 2;
    }
    if (pid == 0) {
        execvp(cmd_argv[0], cmd_argv);
        _exit(127);
    }
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    close(fd);
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    return 1;
}

static int cmd_rotate_log(const char *raw_file, long max_mb) {
    char file[PATH_LEN * 2], bak[PATH_LEN * 2 + 4];
    struct stat st, bst;
    uint64_t limit_bytes;
    int rotated = 0;
    if (max_mb < 1) max_mb = 5;
    if (max_mb > 512) max_mb = 512;
    limit_bytes = (uint64_t)max_mb * 1024ULL * 1024ULL;
    if (canonicalize_lexical_path(raw_file, file, sizeof(file), 0) != 0 || path_has_symlink(file)) {
        printf("{\"ok\":false,\"error\":\"invalid_or_symlink\"}\n");
        return 1;
    }
    if (lstat(file, &st) != 0) {
        printf("{\"ok\":true,\"rotated\":false,\"size\":0}\n");
        return 0;
    }
    if (!S_ISREG(st.st_mode)) {
        printf("{\"ok\":false,\"error\":\"not_regular\"}\n");
        return 1;
    }
    if ((uint64_t)st.st_size >= limit_bytes) {
        int n = snprintf(bak, sizeof(bak), "%s.1", file);
        if (n > 0 && (size_t)n < sizeof(bak)) {
            if (lstat(bak, &bst) == 0 && !S_ISLNK(bst.st_mode)) unlink(bak);
            if (rename(file, bak) == 0) {
                int nfd = open(file, O_CREAT | O_WRONLY | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0644);
                if (nfd >= 0) close(nfd);
                rotated = 1;
            }
        }
    }
    printf("{\"ok\":true,\"rotated\":%s,\"size\":%llu,\"max_mb\":%ld}\n",
           rotated ? "true" : "false", (unsigned long long)st.st_size, max_mb);
    return 0;
}

typedef struct {
    char name[DEEP_NAME_MAX];
    char path[PATH_LEN * 2];
    uint64_t size;
    long long mtime;
    int is_dir;
} DrillEntry;

static int cmp_drill(const void *a, const void *b) {
    const DrillEntry *x = (const DrillEntry *)a, *y = (const DrillEntry *)b;
    if (x->size < y->size) return 1;
    if (x->size > y->size) return -1;
    return strcmp(x->name, y->name);
}

static int cmd_drill(const char *raw_path, int limit) {
    char path[PATH_LEN * 2];
    int fd, count = 0, cap = 512, emitted;
    DIR *d;
    struct dirent *e;
    DrillEntry *arr;
    uint64_t total = 0;
    if (limit <= 0 || limit > 200) limit = 50;
    if (canonicalize_lexical_path(raw_path, path, sizeof(path), 0) != 0 || path_has_symlink(path)) {
        printf("{\"ok\":false,\"error\":\"invalid_path\"}\n");
        return 1;
    }
    fd = open_dir_nofollow_path(path);
    if (fd < 0) {
        printf("{\"ok\":false,\"error\":\"cannot_open\"}\n");
        return 1;
    }
    d = fdopendir(fd);
    if (!d) { close(fd); printf("{\"ok\":false,\"error\":\"cannot_open\"}\n"); return 1; }
    arr = calloc((size_t)cap, sizeof(DrillEntry));
    if (!arr) { closedir(d); return 2; }
    lower_priority(0);
    while ((e = readdir(d)) != NULL) {
        struct stat st;
        int n;
        char child[PATH_LEN * 2];
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (count >= cap) break;
        n = snprintf(child, sizeof(child), "%s/%s", strcmp(path, "/") ? path : "", e->d_name);
        if (n <= 0 || (size_t)n >= sizeof(child)) continue;
        if (lstat(child, &st) != 0 || S_ISLNK(st.st_mode)) continue;
        DrillEntry *it = &arr[count];
        snprintf(it->name, sizeof(it->name), "%s", e->d_name);
        snprintf(it->path, sizeof(it->path), "%s", child);
        it->mtime = (long long)st.st_mtime;
        if (S_ISDIR(st.st_mode)) {
            SizeInfo si;
            it->is_dir = 1;
            it->size = (size_path(child, 0, 200000L, &si) == 0) ? si.bytes : 0;
        } else if (S_ISREG(st.st_mode)) {
            it->is_dir = 0;
            it->size = (uint64_t)st.st_size;
        } else continue;
        total += it->size;
        count++;
    }
    closedir(d);
    qsort(arr, (size_t)count, sizeof(DrillEntry), cmp_drill);
    emitted = count < limit ? count : limit;
    printf("{\"ok\":true,\"path\":");
    json_str(path);
    printf(",\"total_bytes\":%llu,\"count\":%d,\"items\":[", (unsigned long long)total, count);
    for (int i = 0; i < emitted; i++) {
        if (i) putchar(',');
        printf("{\"name\":");
        json_str(arr[i].name);
        printf(",\"path\":");
        json_str(arr[i].path);
        printf(",\"type\":\"%s\",\"size\":%llu,\"mtime\":%lld}",
               arr[i].is_dir ? "dir" : "file",
               (unsigned long long)arr[i].size, arr[i].mtime);
    }
    printf("]}\n");
    free(arr);
    return 0;
}

typedef struct {
    char path[PATH_LEN * 2];
    int is_dir;
} EmptyItem;

#define EMPTY_MAX 1000
static EmptyItem g_empties[EMPTY_MAX];
static int g_empty_count = 0;
static long g_empty_scanned = 0;

static int walk_empty(const char *path, int depth, int limit) {
    DIR *d;
    struct dirent *e;
    int entries = 0;
    if (depth > 16 || g_empty_scanned >= 80000 || g_empty_count >= limit) return 1;
    d = opendir(path);
    if (!d) return 1;
    while ((e = readdir(d)) != NULL) {
        char child[PATH_LEN * 2];
        struct stat st;
        int n;
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        entries++;
        g_empty_scanned++;
        if (g_empty_scanned >= 80000 || g_empty_count >= limit) break;
        n = snprintf(child, sizeof(child), "%s/%s", path, e->d_name);
        if (n <= 0 || (size_t)n >= sizeof(child)) continue;
        if (lstat(child, &st) != 0 || S_ISLNK(st.st_mode)) continue;
        if (!is_manual_shared_file_path(child) || whitelist_path_match(child)) continue;
        if (S_ISDIR(st.st_mode)) {
            int sub_entries = walk_empty(child, depth + 1, limit);
            if (sub_entries == 0 && g_empty_count < limit && g_empty_count < EMPTY_MAX) {
                snprintf(g_empties[g_empty_count].path, sizeof(g_empties[0].path), "%s", child);
                g_empties[g_empty_count].is_dir = 1;
                g_empty_count++;
            }
        } else if (S_ISREG(st.st_mode) && st.st_size == 0) {
            if (g_empty_count < limit && g_empty_count < EMPTY_MAX) {
                snprintf(g_empties[g_empty_count].path, sizeof(g_empties[0].path), "%s", child);
                g_empties[g_empty_count].is_dir = 0;
                g_empty_count++;
            }
        }
    }
    closedir(d);
    return entries;
}

static int cmd_empty(const char *root, int apply, int limit, const char *wl) {
    char resolved[PATH_LEN];
    int removed = 0, failed = 0, dirs = 0, files = 0;
    if (resolve_shared_scan_root(root, resolved, sizeof(resolved)) != 0) {
        printf("{\"ok\":false,\"error\":\"invalid_root\"}\n");
        return 1;
    }
    if (limit <= 0 || limit > EMPTY_MAX) limit = 200;
    if (load_whitelist(wl) < 0) {
        printf("{\"ok\":false,\"error\":\"whitelist_invalid\"}\n");
        return 2;
    }
    g_empty_count = 0;
    g_empty_scanned = 0;
    lower_priority(apply);
    walk_empty(resolved, 0, limit);
    printf("{\"ok\":true,\"root\":");
    json_str(resolved);
    printf(",\"dry_run\":%s,\"scanned_entries\":%ld,\"items\":[", apply ? "false" : "true", g_empty_scanned);
    for (int i = 0; i < g_empty_count; i++) {
        int rc = 0;
        if (g_empties[i].is_dir) dirs++; else files++;
        if (apply) {
            if (g_empties[i].is_dir) rc = unlink_emptied_dir_nofollow(g_empties[i].path);
            else {
                uint64_t fz = 0;
                int kept = 0;
                rc = unlink_regular_file_nofollow(g_empties[i].path, 0, &fz, &kept);
            }
            if (rc == 0) removed++; else failed++;
        }
        if (i) putchar(',');
        printf("{\"path\":");
        json_str(g_empties[i].path);
        printf(",\"type\":\"%s\",\"status\":\"%s\"}",
               g_empties[i].is_dir ? "dir" : "file",
               apply ? (rc == 0 ? "deleted" : "failed") : "would_delete");
    }
    printf("],\"count\":%d,\"empty_dirs\":%d,\"zero_files\":%d,\"removed\":%d,\"failed\":%d}\n",
           g_empty_count, dirs, files, removed, failed);
    return 0;
}

static int cmd_test_rule(const char *raw_rule, const char *wl) {
    char canon[PATH_LEN * 2];
    int i, cleanable = 0, blocked = 0;
    uint64_t total_bytes = 0, cleanable_bytes = 0;
    if (!raw_rule || raw_rule[0] != '/' ||
        canonicalize_lexical_path(raw_rule, canon, sizeof(canon), 1) != 0) {
        printf("{\"ok\":false,\"error\":\"invalid_rule\"}\n");
        return 1;
    }
    if (load_whitelist(wl) < 0) {
        printf("{\"ok\":false,\"error\":\"whitelist_invalid\"}\n");
        return 2;
    }
    g_deep_rule_count = 0;
    if (deep_rule_add(SCOPE_SYS, canon, TIER_LIST, "test", "规则测试", "", 0, 0, 1) < 0) {
        printf("{\"ok\":false,\"error\":\"rejected_rule\"}\n");
        return 1;
    }
    deep_scan(TIER_LIST);
    deep_finalize(0, 1);
    printf("{\"ok\":true,\"rule\":");
    json_str(canon);
    printf(",\"items\":[");
    for (i = 0; i < g_item_count; i++) {
        DeepItem *it = &g_items[i];
        total_bytes += it->bytes;
        if (it->blocked) blocked++;
        else { cleanable++; cleanable_bytes += it->bytes; }
        if (i < 50) {
            if (i) putchar(',');
            printf("{\"path\":");
            json_str(it->path);
            printf(",\"size\":%llu,\"blocked\":%s,\"reason\":",
                   (unsigned long long)it->bytes, it->blocked ? "true" : "false");
            json_str(it->reason ? it->reason : "");
            putchar('}');
        }
    }
    printf("],\"matched\":%d,\"cleanable\":%d,\"blocked\":%d,\"total_bytes\":%llu,\"cleanable_bytes\":%llu}\n",
           g_item_count, cleanable, blocked,
           (unsigned long long)total_bytes, (unsigned long long)cleanable_bytes);
    return 0;
}

static int valid_qid(const char *id) {
    if (!id || !*id || strlen(id) > 64) return 0;
    for (const char *p = id; *p; p++) {
        if (!((*p >= '0' && *p <= '9') || (*p >= 'a' && *p <= 'z') ||
              (*p >= 'A' && *p <= 'Z') || *p == '_' || *p == '-')) return 0;
    }
    return 1;
}

static int join_qpath(const char *base, const char *name, char *out, size_t cap) {
    int n = snprintf(out, cap, "%s/%s", base, name);
    return (n > 0 && (size_t)n < cap) ? 0 : -1;
}

typedef struct {
    char path[PATH_LEN * 2];
    unsigned long long size;
    long long moved_at;
    int is_dir;
} QMeta;

/* 以 O_NOFOLLOW 读取隔离条目元数据，并严格解析字段；损坏/缺失时返回 -1，
 * 调用方必须保留该条目，不能按“已过期”直接删除。 */
static int read_qmeta(const char *qroot, const char *id, QMeta *m) {
    char meta[PATH_LEN * 2 + 128], line[PATH_LEN * 2 + 128];
    int n = snprintf(meta, sizeof(meta), "%s/%s/meta.tsv", qroot, id);
    if (n <= 0 || (size_t)n >= sizeof(meta)) return -1;
    int fd = open(meta, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return -1;
    FILE *f = fdopen(fd, "r");
    if (!f) { close(fd); return -1; }
    if (!fgets(line, sizeof(line), f)) { fclose(f); return -1; }
    if (fclose(f) != 0) return -1;
    char *tab = strchr(line, '\t');
    if (!tab) return -1;
    *tab++ = '\0';
    unsigned long long sz = 0;
    long long ts = 0;
    int isd = -1, used = 0;
    if (sscanf(tab, "%llu\t%lld\t%d%n", &sz, &ts, &isd, &used) != 3) return -1;
    char *rest = tab + used;
    while (*rest == ' ' || *rest == '\t' || *rest == '\r' || *rest == '\n') rest++;
    if (*rest || (isd != 0 && isd != 1) || ts <= 0) return -1;
    if (line[0] != '/' || has_dotdot_segment(line) || strlen(line) >= sizeof(m->path)) return -1;
    if (canonicalize_lexical_path(line, m->path, sizeof(m->path), 1) != 0) return -1;
    m->size = sz;
    m->moved_at = ts;
    m->is_dir = isd;
    return 0;
}

/* 隔离是整目录 rename；必须先确认里面没有白名单路径或挂载点，
 * 否则 rename 会把白名单内容一起移走。预算耗尽/无法检查时按不安全处理。 */
static int tree_has_whitelisted_path(const char *path, int depth, long *budget) {
    if (g_wl_path_count == 0) return 0;
    if (depth > 40 || !budget || *budget <= 0) return -1;
    (*budget)--;
    int fd = open_dir_nofollow_path(path);
    struct stat rootst;
    if (fd < 0 || fstat(fd, &rootst) != 0 || !S_ISDIR(rootst.st_mode)) {
        if (fd >= 0) close(fd);
        return -1;
    }
    int scanfd = dup(fd);
    if (scanfd < 0) { close(fd); return -1; }
    DIR *d = fdopendir(scanfd);
    if (!d) { close(scanfd); close(fd); return -1; }
    int rc = 0;
    struct dirent *e;
    while ((e = readdir(d)) != NULL) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (*budget <= 0) { rc = -1; break; }
        (*budget)--;
        char child[PATH_LEN * 2];
        int n = snprintf(child, sizeof(child), "%s/%s", path, e->d_name);
        if (n <= 0 || (size_t)n >= sizeof(child)) { rc = -1; break; }
        if (whitelist_path_match(child)) { rc = 1; break; }
        struct stat st;
        if (lstat(child, &st) != 0 || st.st_dev != rootst.st_dev) { rc = -1; break; }
        if (S_ISDIR(st.st_mode)) {
            int r = tree_has_whitelisted_path(child, depth + 1, budget);
            if (r != 0) { rc = r; break; }
        }
    }
    closedir(d);
    close(fd);
    return rc;
}

#ifndef RENAME_NOREPLACE
#define RENAME_NOREPLACE (1 << 0)
#endif

static int rename_noreplace(const char *src, const char *dst) {
#ifdef SYS_renameat2
    if (syscall(SYS_renameat2, AT_FDCWD, src, AT_FDCWD, dst, RENAME_NOREPLACE) == 0) return 0;
    if (errno != ENOSYS && errno != EINVAL) return -1;
#endif
    struct stat st;
    if (lstat(dst, &st) == 0) { errno = EEXIST; return -1; }
    if (errno != ENOENT) return -1;
    return rename(src, dst);
}

static int cmd_quarantine(const char *action, const char *qdir, const char *arg, const char *wl, int days, int dry) {
    char qroot[PATH_LEN * 2];
    struct stat qpre;
    if (strcmp(action, "move") && strcmp(action, "list") &&
        strcmp(action, "restore") && strcmp(action, "purge")) {
        printf("{\"ok\":false,\"error\":\"unknown_action\"}\n");
        return 1;
    }
    if (!qdir || canonicalize_lexical_path(qdir, qroot, sizeof(qroot), 1) != 0 ||
        path_has_symlink(qroot)) {
        printf("{\"ok\":false,\"error\":\"invalid_quarantine_dir\"}\n");
        return 1;
    }
    if (!strcmp(action, "move") && load_whitelist(wl) < 0) {
        printf("{\"ok\":false,\"error\":\"whitelist_invalid\"}\n");
        return 2;
    }
    if (dry && !strcmp(action, "purge") && lstat(qroot, &qpre) != 0 && errno == ENOENT) {
        printf("{\"ok\":true,\"dry_run\":true,\"purged\":0,\"skipped\":0,\"failed\":0,\"removed\":0,\"removed_dirs\":0,\"freed_bytes\":0}\n");
        return 0;
    }
    if (mkdir(qroot, 0700) != 0 && errno != EEXIST) {
        printf("{\"ok\":false,\"error\":\"quarantine_dir_failed\"}\n");
        return 1;
    }
    struct stat qst;
    if (lstat(qroot, &qst) != 0 || !S_ISDIR(qst.st_mode) || path_has_symlink(qroot)) {
        printf("{\"ok\":false,\"error\":\"invalid_quarantine_dir\"}\n");
        return 1;
    }
    if (!strcmp(action, "move")) {
        char line[PATH_LEN * 2];
        int moved = 0, rejected = 0, seq = 0, first = 1;
        uint64_t total_bytes = 0;
        time_t now = time(NULL);
        printf("{\"ok\":true,\"action\":\"move\",\"results\":[");
        while (fgets(line, sizeof(line), stdin)) {
            char *nl = strpbrk(line, "\r\n");
            char canon[PATH_LEN * 2], entry_dir[PATH_LEN * 2], payload[PATH_LEN * 2], meta[PATH_LEN * 2], qid[64];
            CleanResult res;
            struct stat st;
            if (nl) *nl = '\0';
            if (!line[0] || line[0] == '#') continue;
            memset(&res, 0, sizeof res);
            int canon_ok = canonicalize_lexical_path(line, canon, sizeof(canon), 1) == 0;
            if (canon_ok) {
                clean_one(canon, 0, (uint64_t)-1, &res);
            } else {
                res.status = "rejected";
                res.reason = "path_traversal";
            }
            if (!first) putchar(',');
            first = 0;
            if (!canon_ok || strcmp(res.status, "would_delete") != 0 ||
                lstat(canon, &st) != 0) {
                rejected++;
                printf("{\"path\":");
                json_str(line);
                printf(",\"status\":\"rejected\",\"reason\":");
                json_str(res.reason[0] ? res.reason : "cannot_quarantine");
                putchar('}');
                continue;
            }
            if (S_ISDIR(st.st_mode)) {
                long budget = 200000;
                int wlhit = tree_has_whitelisted_path(canon, 0, &budget);
                if (wlhit != 0) {
                    rejected++;
                    printf("{\"path\":");
                    json_str(canon);
                    printf(",\"status\":\"rejected\",\"reason\":\"%s\"}",
                           wlhit > 0 ? "whitelisted_descendant" : "scan_incomplete");
                    continue;
                }
            }
            int made = 0;
            const char *qerr = "mkdir_failed";
            for (int tries = 0; tries < 100; tries++) {
                int qn = snprintf(qid, sizeof(qid), "%lld_%d_%d",
                                  (long long)now, (int)getpid(), ++seq);
                if (qn <= 0 || (size_t)qn >= sizeof(qid) ||
                    join_qpath(qroot, qid, entry_dir, sizeof(entry_dir)) != 0 ||
                    join_qpath(entry_dir, "payload", payload, sizeof(payload)) != 0 ||
                    join_qpath(entry_dir, "meta.tsv", meta, sizeof(meta)) != 0) {
                    qerr = "path_too_long";
                    break;
                }
                if (mkdir(entry_dir, 0700) == 0) { made = 1; break; }
                if (errno != EEXIST) { qerr = "mkdir_failed"; break; }
            }
            if (!made) {
                rejected++;
                printf("{\"path\":"); json_str(canon);
                printf(",\"status\":\"rejected\",\"reason\":\"%s\"}", qerr);
                continue;
            }
            int mfd = open(meta, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
            int meta_ok = 0;
            if (mfd >= 0) {
                FILE *mf = fdopen(mfd, "w");
                if (mf) {
                    int w = fprintf(mf, "%s\t%llu\t%lld\t%d\n", canon,
                                    (unsigned long long)res.freed, (long long)now,
                                    S_ISDIR(st.st_mode) ? 1 : 0);
                    if (w > 0 && fflush(mf) == 0) {
                        int sr = fsync(fileno(mf));
                        if (sr == 0 || errno == EINVAL || errno == ENOTSUP) meta_ok = 1;
                    }
                    if (fclose(mf) != 0) meta_ok = 0;
                } else {
                    close(mfd);
                }
            }
            if (!meta_ok) {
                unlink(meta);
                rmdir(entry_dir);
                rejected++;
                printf("{\"path\":"); json_str(canon);
                printf(",\"status\":\"rejected\",\"reason\":\"meta_write_failed\"}");
                continue;
            }
            if (rename(canon, payload) != 0) {
                int e = errno;
                unlink(meta);
                rmdir(entry_dir);
                rejected++;
                printf("{\"path\":"); json_str(canon);
                printf(",\"status\":\"rejected\",\"reason\":\"%s\"}",
                       e == EXDEV ? "cross_device" : "rename_failed");
                continue;
            }
            moved++;
            total_bytes += res.freed;
            printf("{\"id\":\"%s\",\"path\":", qid);
            json_str(canon);
            printf(",\"status\":\"quarantined\",\"size\":%llu}", (unsigned long long)res.freed);
        }
        printf("],\"moved\":%d,\"rejected\":%d,\"total_bytes\":%llu}\n",
               moved, rejected, (unsigned long long)total_bytes);
        return 0;
    }
    if (!strcmp(action, "list")) {
        DIR *d = opendir(qroot);
        struct dirent *e;
        int count = 0, first = 1;
        uint64_t total_bytes = 0;
        printf("{\"ok\":true,\"dir\":");
        json_str(qroot);
        printf(",\"items\":[");
        if (d) {
            while ((e = readdir(d)) != NULL) {
                QMeta m;
                if (!valid_qid(e->d_name)) continue;
                if (read_qmeta(qroot, e->d_name, &m) != 0) continue;
                if (!first) putchar(',');
                first = 0;
                printf("{\"id\":\"%s\",\"path\":", e->d_name);
                json_str(m.path);
                printf(",\"size\":%llu,\"moved_at\":%lld,\"type\":\"%s\"}",
                       m.size, m.moved_at, m.is_dir ? "dir" : "file");
                total_bytes += m.size;
                count++;
            }
            closedir(d);
        }
        printf("],\"count\":%d,\"total_bytes\":%llu}\n", count, (unsigned long long)total_bytes);
        return 0;
    }
    if (!strcmp(action, "restore")) {
        char entry_dir[PATH_LEN * 2], payload[PATH_LEN * 2], meta[PATH_LEN * 2];
        QMeta m;
        struct stat est, pst, tst;
        if (!valid_qid(arg)) { printf("{\"ok\":false,\"error\":\"invalid_id\"}\n"); return 1; }
        if (join_qpath(qroot, arg, entry_dir, sizeof(entry_dir)) != 0 ||
            join_qpath(entry_dir, "payload", payload, sizeof(payload)) != 0 ||
            join_qpath(entry_dir, "meta.tsv", meta, sizeof(meta)) != 0) {
            printf("{\"ok\":false,\"error\":\"path_too_long\"}\n");
            return 1;
        }
        if (lstat(entry_dir, &est) != 0 || !S_ISDIR(est.st_mode) ||
            read_qmeta(qroot, arg, &m) != 0) {
            printf("{\"ok\":false,\"error\":\"not_found\"}\n");
            return 1;
        }
        if (lstat(payload, &pst) != 0) {
            printf("{\"ok\":false,\"error\":\"not_found\"}\n");
            return 1;
        }
        if ((S_ISDIR(pst.st_mode) ? 1 : 0) != m.is_dir ||
            (!S_ISDIR(pst.st_mode) && !S_ISREG(pst.st_mode))) {
            printf("{\"ok\":false,\"error\":\"unsafe_payload\"}\n");
            return 1;
        }
        if (path_has_symlink(m.path) || !restore_target_allowed(m.path)) {
            printf("{\"ok\":false,\"error\":\"unsafe_target\"}\n");
            return 1;
        }
        if (lstat(m.path, &tst) == 0) {
            printf("{\"ok\":false,\"error\":\"target_exists\"}\n");
            return 1;
        }
        if (errno != ENOENT) {
            printf("{\"ok\":false,\"error\":\"unsafe_target\"}\n");
            return 1;
        }
        if (rename_noreplace(payload, m.path) != 0) {
            printf("{\"ok\":false,\"error\":\"restore_failed\"}\n");
            return 1;
        }
        int cleanup_ok = 1;
        if (unlink(meta) != 0) cleanup_ok = 0;
        if (rmdir(entry_dir) != 0) cleanup_ok = 0;
        printf("{\"ok\":true,\"id\":\"%s\",\"path\":", arg);
        json_str(m.path);
        printf(",\"cleanup_failed\":%s}\n", cleanup_ok ? "false" : "true");
        return 0;
    }
    if (!strcmp(action, "purge")) {
        DIR *d = opendir(qroot);
        struct dirent *e;
        int purged = 0, skipped = 0, failed_total = 0, removed_total = 0, removed_dirs_total = 0;
        uint64_t freed = 0;
        time_t now = time(NULL);
        if (d) {
            while ((e = readdir(d)) != NULL) {
                char entry_dir[PATH_LEN * 2], payload[PATH_LEN * 2];
                QMeta m;
                struct stat est, pst;
                int removed = 0, removed_dirs = 0, kept = 0, failed = 0;
                if (!valid_qid(e->d_name)) continue;
                if (arg && *arg && strcmp(e->d_name, arg) != 0) continue;
                if (join_qpath(qroot, e->d_name, entry_dir, sizeof(entry_dir)) != 0 ||
                    join_qpath(entry_dir, "payload", payload, sizeof(payload)) != 0 ||
                    read_qmeta(qroot, e->d_name, &m) != 0 ||
                    lstat(entry_dir, &est) != 0 || !S_ISDIR(est.st_mode) ||
                    lstat(payload, &pst) != 0) {
                    skipped++;
                    continue;
                }
                if ((!arg || !*arg) && days > 0) {
                    if (m.moved_at > (long long)now) { skipped++; continue; }
                    if (now - (time_t)m.moved_at < (time_t)days * 86400) continue;
                }
                if (dry) {
                    /* 预演只读取已校验的元数据，不触碰隔离区内容。 */
                    purged++;
                    freed += m.size;
                    if (m.is_dir) removed_dirs_total++;
                    else removed_total++;
                    removed_dirs_total++;
                    continue;
                }
                uint64_t got = clear_dir_contents_age(entry_dir, 0, &removed, &removed_dirs,
                                                      &kept, &failed, 0);
                if (failed == 0 && unlink_emptied_dir_nofollow(entry_dir) == 0) {
                    purged++;
                    freed += got;
                    removed_total += removed;
                    removed_dirs_total += removed_dirs + 1;
                } else {
                    skipped++;
                    failed_total++;
                }
            }
            closedir(d);
        }
        printf("{\"ok\":true,\"dry_run\":%s,\"purged\":%d,\"skipped\":%d,\"failed\":%d,\"removed\":%d,\"removed_dirs\":%d,\"freed_bytes\":%llu}\n",
               dry ? "true" : "false", purged, skipped, failed_total, removed_total, removed_dirs_total,
               (unsigned long long)freed);
        return 0;
    }
    printf("{\"ok\":false,\"error\":\"unknown_action\"}\n");
    return 1;
}

static void usage(void) {
    fprintf(stderr,
        "autopurge_scan " VERSION "\n"
        "  apps                          列出已安装应用\n"
        "  cache [--min BYTES] [--limit N] [--offset N] [--skip-running]\n"
        "                                各应用缓存占用（按应用分别计算预算）\n"
        "  dir <PATH>                    统计单目录\n"
        "  corpse                        卸载残留候选\n"
        "  brand                         设备品牌与系统版本\n"
        "  appsize [--limit N]           各应用总占用\n"
        "  clean [--apply] [--tier T]    从 stdin 读取路径并清理（默认只预演）\n"
        "  deep [--tier T] [--category C] [--min BYTES] [--limit N] [--offset N]\n"
        "                                按深度规则库扫描可清理项\n"
        "  runclean [--apply] [--tier T] [--data-saver] 一键清理并按类别汇总\n"
        "  lists --list FILE --category NAME [--list ...] [--apply]\n"
        "                                预演或执行黑名单、MT 名单\n"
        "  storage [ROOT]                存储分析\n"
        "  duplicates [ROOT] [--min BYTES] 只读查找重复文件\n"
        "  apk [ROOT] [--limit N]        只读发现 APK/XAPK/APKS/APKM\n"
        "  empty [ROOT] [--apply] [--limit N] 空目录与 0 字节文件扫描/清理\n"
        "  drill <PATH> [--limit N]      交互式目录占用下钻\n"
        "  test-rule <RULE> [--whitelist F] 单条规则实时预演测试\n"
        "  quarantine <move|list|restore|purge> --dir D [ID|--days N] [--dry-run]\n"
        "                                可恢复安全隔离区\n"
        "  rotate-log <FILE> [--max-mb N] 安全日志轮转\n"
        "  lock <LOCKFILE> -- <CMD...>   内核 flock 原子锁执行\n"
        "  system [--rules F]            系统垃圾扫描（规则驱动）\n"
        "  version\n"
        "  公共选项：--whitelist F  --rules F  --deep-rules F  --packages F\n"
        "  档位：basic,deep,special,list\n");
}

/* 所有命令共用：--packages 指定应用清单文件（默认 /data/system/packages.list）。 */
static void parse_common(int argc, char **argv) {
    int i;
    for (i = 2; i < argc; i++)
        if (!strcmp(argv[i], "--packages") && i + 1 < argc) g_packages_file = argv[++i];
}

int main(int argc, char **argv) {
    if (argc < 2) { usage(); return 1; }
    const char *c = argv[1];
    parse_common(argc, argv);
    if (!strcmp(c, "version")) { printf("{\"version\":\"" VERSION "\"}\n"); return 0; }
    if (!strcmp(c, "apps")) {
        int count_only = 0;
        for (int i = 2; i < argc; i++) if (!strcmp(argv[i], "--count")) count_only = 1;
        return cmd_apps(count_only);
    }
    if (!strcmp(c, "cache")) {
        long min = 0;
        int skip_running = 0, limit = 0, offset = 0;
        const char *wl = NULL;
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--min") && i + 1 < argc) min = atol(argv[++i]);
            else if (!strcmp(argv[i], "--limit") && i + 1 < argc) limit = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--offset") && i + 1 < argc) offset = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--skip-running")) skip_running = 1;
            else if (!strcmp(argv[i], "--whitelist") && i + 1 < argc) wl = argv[++i];
        }
        if (load_whitelist(wl) < 0) {
            printf("{\"ok\":false,\"error\":\"whitelist_invalid\"}\n");
            return 2;
        }
        lower_priority(0);
        return cmd_cache(min, skip_running, limit, offset);
    }
    if (!strcmp(c, "dir")) {
        if (argc < 3) { usage(); return 1; }
        return cmd_dir(argv[2]);
    }
    if (!strcmp(c, "corpse")) return cmd_corpse();
    if (!strcmp(c, "brand")) return cmd_brand();
    if (!strcmp(c, "appsize")) {
        int limit = 0;
        for (int i = 2; i < argc; i++) if (!strcmp(argv[i], "--limit") && i + 1 < argc) limit = atoi(argv[++i]);
        return cmd_appsize(limit);
    }
    if (!strcmp(c, "storage")) {
        const char *root = argc > 2 && argv[2][0] != '-' ? argv[2] : "/sdcard";
        const char *wl = NULL;
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--whitelist") && i + 1 < argc) wl = argv[++i];
        }
        if (root[0] != '/') { fprintf(stderr, "ERR need absolute root\n"); return 1; }
        return cmd_storage(root, wl);
    }
    if (!strcmp(c, "duplicates")) {
        const char *root = argc > 2 && argv[2][0] != '-' ? argv[2] : "/sdcard";
        const char *wl = NULL;
        uint64_t min_size = DUP_MIN_BYTES;
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--min") && i + 1 < argc) min_size = (uint64_t)strtoull(argv[++i], NULL, 10);
            else if (!strcmp(argv[i], "--whitelist") && i + 1 < argc) wl = argv[++i];
        }
        return cmd_duplicates(root, min_size, wl);
    }
    if (!strcmp(c, "apk")) {
        const char *root = argc > 2 && argv[2][0] != '-' ? argv[2] : "/sdcard";
        int limit = APK_MAX;
        for (int i = 2; i < argc; i++)
            if (!strcmp(argv[i], "--limit") && i + 1 < argc) limit = atoi(argv[++i]);
        return cmd_apk(root, limit);
    }
    if (!strcmp(c, "empty")) {
        const char *root = argc > 2 && argv[2][0] != '-' ? argv[2] : "/sdcard";
        const char *wl = NULL;
        int apply = 0, limit = 200;
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--apply")) apply = 1;
            else if (!strcmp(argv[i], "--limit") && i + 1 < argc) limit = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--whitelist") && i + 1 < argc) wl = argv[++i];
        }
        return cmd_empty(root, apply, limit, wl);
    }
    if (!strcmp(c, "drill")) {
        int limit = 50;
        if (argc < 3) { usage(); return 1; }
        for (int i = 3; i < argc; i++)
            if (!strcmp(argv[i], "--limit") && i + 1 < argc) limit = atoi(argv[++i]);
        return cmd_drill(argv[2], limit);
    }
    if (!strcmp(c, "test-rule")) {
        const char *wl = NULL;
        if (argc < 3) { usage(); return 1; }
        for (int i = 3; i < argc; i++)
            if (!strcmp(argv[i], "--whitelist") && i + 1 < argc) wl = argv[++i];
        return cmd_test_rule(argv[2], wl);
    }
    if (!strcmp(c, "rotate-log")) {
        long max_mb = 5;
        if (argc < 3) { usage(); return 1; }
        for (int i = 3; i < argc; i++)
            if (!strcmp(argv[i], "--max-mb") && i + 1 < argc) max_mb = atol(argv[++i]);
        return cmd_rotate_log(argv[2], max_mb);
    }
    if (!strcmp(c, "lock")) {
        int sep = -1;
        if (argc < 5) { usage(); return 1; }
        for (int i = 3; i < argc; i++)
            if (!strcmp(argv[i], "--")) { sep = i; break; }
        if (sep < 0 || sep + 1 >= argc) { usage(); return 1; }
        return cmd_lock(argv[2], &argv[sep + 1]);
    }
    if (!strcmp(c, "quarantine")) {
        const char *action = argc > 2 ? argv[2] : "";
        const char *qdir = "/data/media/0/.autopurge_quarantine";
        const char *arg = NULL, *wl = NULL, *rf = DEFAULT_RULES, *dr = DEEP_RULES_DEFAULT;
        int days = 3;
        char vendor[32];
        for (int i = 3; i < argc; i++) {
            if (!strcmp(argv[i], "--dir") && i + 1 < argc) qdir = argv[++i];
            else if (!strcmp(argv[i], "--days") && i + 1 < argc) days = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--whitelist") && i + 1 < argc) wl = argv[++i];
            else if (!strcmp(argv[i], "--rules") && i + 1 < argc) rf = argv[++i];
            else if (!strcmp(argv[i], "--deep-rules") && i + 1 < argc) dr = argv[++i];
            else if (!strcmp(argv[i], "--tier") && i + 1 < argc) g_clean_tiers = tier_from_names(argv[++i]);
            else if (!strcmp(argv[i], "--packages") && i + 1 < argc) i++;
            else if (argv[i][0] != '-') arg = argv[i];
        }
        if (!strcmp(action, "move") || !strcmp(action, "restore")) {
            detect_vendor(vendor, sizeof(vendor));
            load_rules(rf, vendor);
            if (dr) deep_rules_load(dr);
            load_packages();
        }
        int dry = 0;
        for (int i = 3; i < argc; i++)
            if (!strcmp(argv[i], "--dry-run")) dry = 1;
        return cmd_quarantine(action, qdir, arg, wl, days, dry);
    }
    if (!strcmp(c, "clean")) {
        int apply = 0;
        const char *wl = NULL, *rf = DEFAULT_RULES, *dr = NULL, *tiers = NULL;
        char vendor[32];
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--apply")) apply = 1;
            else if (!strcmp(argv[i], "--whitelist") && i + 1 < argc) wl = argv[++i];
            else if (!strcmp(argv[i], "--rules") && i + 1 < argc) rf = argv[++i];
            else if (!strcmp(argv[i], "--deep-rules") && i + 1 < argc) dr = argv[++i];
            else if ((!strcmp(argv[i], "--tier") || !strcmp(argv[i], "--tiers")) && i + 1 < argc) tiers = argv[++i];
            else if (!strcmp(argv[i], "--skip-running")) g_clean_skip_running = 1;
            else if (!strcmp(argv[i], "--include-running")) g_clean_include_running = 1;
            else if (!strcmp(argv[i], "--data-saver")) g_data_saver = 1;
        }
        if (tiers) {
            g_clean_tiers = tier_from_names(tiers);
            if (!g_clean_tiers) { fprintf(stderr, "ERR unknown tier: %s\n", tiers); return 1; }
        }
        if (load_whitelist(wl) < 0) {
            printf("{\"ok\":false,\"error\":\"whitelist_invalid\"}\n");
            return 2;
        }
        detect_vendor(vendor, sizeof(vendor));
        load_rules(rf, vendor);            /* 系统日志位置以规则表为准 */
        if (dr && deep_rules_load(dr) < 0) return 2;
        lower_priority(apply);
        return cmd_clean(apply);
    }
    if (!strcmp(c, "system")) {
        const char *rf = DEFAULT_RULES;
        const char *wl = NULL;
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--rules") && i + 1 < argc) rf = argv[++i];
            else if (!strcmp(argv[i], "--whitelist") && i + 1 < argc) wl = argv[++i];
        }
        lower_priority(0);
        return cmd_system(rf, wl);
    }
    if (!strcmp(c, "deep")) {
        int tiers = TIER_BASIC | TIER_DEEP, limit = 0, offset = 0, include_running = 0;
        long min = 0;
        const char *category = NULL, *dr = DEEP_RULES_DEFAULT, *wl = NULL, *t = NULL;
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--min") && i + 1 < argc) min = atol(argv[++i]);
            else if (!strcmp(argv[i], "--limit") && i + 1 < argc) limit = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--offset") && i + 1 < argc) offset = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--category") && i + 1 < argc) category = argv[++i];
            else if (!strcmp(argv[i], "--deep-rules") && i + 1 < argc) dr = argv[++i];
            else if (!strcmp(argv[i], "--whitelist") && i + 1 < argc) wl = argv[++i];
            else if ((!strcmp(argv[i], "--tier") || !strcmp(argv[i], "--tiers")) && i + 1 < argc) t = argv[++i];
            else if (!strcmp(argv[i], "--include-running")) include_running = 1;
            else if (!strcmp(argv[i], "--data-saver")) g_data_saver = 1;
        }
        if (t) {
            tiers = tier_from_names(t);
            if (!tiers) { fprintf(stderr, "ERR unknown tier: %s\n", t); return 1; }
        }
        if (load_whitelist(wl) < 0) {
            printf("{\"ok\":false,\"error\":\"whitelist_invalid\"}\n");
            return 2;
        }
        return cmd_deep(tiers, min, limit, offset, category, dr, include_running);
    }
    if (!strcmp(c, "lists")) {
        const char *files[4], *cats[4], *wl = NULL;
        int n = 0, apply = 0, limit = 500;
        memset(files, 0, sizeof files);
        memset(cats, 0, sizeof cats);
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--apply")) apply = 1;
            else if (!strcmp(argv[i], "--whitelist") && i + 1 < argc) wl = argv[++i];
            else if (!strcmp(argv[i], "--limit") && i + 1 < argc) limit = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--list") && i + 1 < argc && n < 4) files[n] = argv[++i];
            else if (!strcmp(argv[i], "--category") && i + 1 < argc && n < 4) cats[n++] = argv[++i];
        }
        if (n == 0 || !files[0]) { fprintf(stderr, "ERR need --list FILE --category NAME\n"); return 1; }
        for (int i = 0; i < n; i++) { if (!files[i]) files[i] = files[0]; if (!cats[i]) cats[i] = cats[0]; }
        return cmd_lists(apply, files, cats, n, wl, limit > 0 ? limit : 500);
    }
    if (!strcmp(c, "runclean")) {
        int apply = 0, skip_running = 0;
        const char *wl = NULL, *dr = DEEP_RULES_DEFAULT, *rf = DEFAULT_RULES, *t = NULL;
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--apply")) apply = 1;
            else if (!strcmp(argv[i], "--whitelist") && i + 1 < argc) wl = argv[++i];
            else if (!strcmp(argv[i], "--rules") && i + 1 < argc) rf = argv[++i];
            else if (!strcmp(argv[i], "--deep-rules") && i + 1 < argc) dr = argv[++i];
            else if ((!strcmp(argv[i], "--tier") || !strcmp(argv[i], "--tiers")) && i + 1 < argc) t = argv[++i];
            else if (!strcmp(argv[i], "--skip-running")) skip_running = 1;
            else if (!strcmp(argv[i], "--data-saver")) g_data_saver = 1;
        }
        int tiers = TIER_BASIC;
        if (t) {
            tiers = tier_from_names(t);
            if (!tiers) { fprintf(stderr, "ERR unknown tier: %s\n", t); return 1; }
        }
        return cmd_runclean(apply, tiers, dr, rf, wl, skip_running);
    }
    usage();
    return 1;
}
