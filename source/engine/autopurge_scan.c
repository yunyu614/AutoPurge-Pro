/*
 * autopurge_scan — AutoPurge Pro 独立扫描引擎
 *
 * 设计原则（与 v2 的最大区别）：
 *   1. 只读。这里没有任何删除调用，扫描结果只是候选，删除由执行器另行决策。
 *   2. 不依赖 WebUI / 前台进程，可被 Shell、cron、调试终端直接调用。
 *   3. 输出单一 JSON 文档到 stdout，错误写 stderr，退出码区分失败类型。
 *   4. 应用清单来自 /data/system/packages.list（root 可读，比 pm 命令可靠），
 *      解析失败时明确报错，不假装"识别完整"。
 *
 * 用法：
 *   autopurge_scan apps                应用清单
 *   autopurge_scan cache [--min SIZE]  各应用缓存占用
 *   autopurge_scan dir <PATH>          单目录递归统计
 *   autopurge_scan corpse              卸载残留候选
 *   autopurge_scan version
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

#define MAX_APPS 4096
#define PKG_LEN 160
#define PATH_LEN 512
#define VERSION "5.0.4-ui"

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
    for (; *s; s++) {
        unsigned char c = (unsigned char)*s;
        if (c == '"' || c == '\\') { putchar('\\'); putchar(c); }
        else if (c == '\n') fputs("\\n", stdout);
        else if (c == '\t') fputs("\\t", stdout);
        else if (c < 0x20) printf("\\u%04x", c);
        else putchar(c);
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
    FILE *f = fopen("/data/system/packages.list", "r");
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
/*
 * 运行中应用检测。
 *
 * 跳过运行中的应用是缓存清理的基本礼貌：进程正占着文件时删掉，轻则应用重建缓存，
 * 重则读写到断裂的文件导致崩溃。这里扫 /proc 的 cmdline 收集当前进程名，
 * 只做集合归属判断，不关心 PID 归属。
 */
#define MAX_RUNNING 512
static char g_running[MAX_RUNNING][PKG_LEN];
static int g_running_count = 0;

static void collect_running(void) {
    DIR *d = opendir("/proc");
    if (!d) return;
    struct dirent *e;
    g_running_count = 0;
    while ((e = readdir(d)) != NULL && g_running_count < MAX_RUNNING) {
        if (e->d_name[0] < '0' || e->d_name[0] > '9') continue;
        char path[64];
        snprintf(path, sizeof(path), "/proc/%.32s/cmdline", e->d_name);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        char buf[PKG_LEN] = {0};
        size_t n = fread(buf, 1, sizeof(buf) - 1, f);
        fclose(f);
        if (n == 0) continue;
        /* cmdline 用 \0 分隔，第一个字段就是进程名 */
        if (buf[0] == '/' || buf[0] == '[') continue;
        snprintf(g_running[g_running_count], PKG_LEN, "%s", buf);
        g_running_count++;
    }
    closedir(d);
}

static int is_running(const char *pkg) {
    size_t pkg_len = pkg ? strlen(pkg) : 0;
    if (pkg_len == 0) return 0;
    for (int i = 0; i < g_running_count; i++) {
        const char *name = g_running[i];
        /* Android 多进程组件常以 package:remote / package:service 命名。
         * 只接受精确包名或冒号分隔的进程后缀，避免误匹配 com.foo 与 com.foobar。 */
        if (!strcmp(name, pkg)) return 1;
        if (strncmp(name, pkg, pkg_len) == 0 && name[pkg_len] == ':') return 1;
    }
    return 0;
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
} CacheEntry;

static int cmp_cache(const void *a, const void *b) {
    const CacheEntry *x = (const CacheEntry *)a, *y = (const CacheEntry *)b;
    if (x->sum < y->sum) return 1;
    if (x->sum > y->sum) return -1;
    return strcmp(x->pkg, y->pkg);
}

static int cmd_cache(long min_bytes, int skip_running, int limit, int offset) {
    tree_budget_reset();
    g_err_count = 0;
    if (load_packages() < 0) return 2;
    CacheEntry *entries = calloc(MAX_APPS, sizeof(CacheEntry));
    if (!entries) { fprintf(stderr, "ERR oom\n"); return 2; }
    int count = 0;
    uint64_t total_all = 0;

    for (int i = 0; i < g_app_count; i++) {
        App *a = &g_apps[i];
        if (skip_running && is_running(a->pkg)) continue;
        if (whitelist_pkg_match(a->pkg)) continue;

        char p1[PATH_LEN], p2[PATH_LEN], p3[PATH_LEN], media_root[PATH_LEN];
        int android_user = a->uid >= 100000 ? a->uid / 100000 : 0;
        /* packages.list 的 dataDir 是该应用当前用户的 CE 私有目录；
         * DE 与共享存储目录按 UID 中的 Android userId 派生。
         * 外部缓存复用物理 media 根解析，避免 HyperOS 的 FUSE 别名 EACCES。
         */
        int p1_len = snprintf(p1, sizeof(p1), "%.470s/cache", a->data_dir);
        int p2_len = snprintf(p2, sizeof(p2), "/data/user_de/%d/%.120s/cache", android_user, a->pkg);
        int p3_len = -1;
        int media_status = resolve_user_media_root(android_user, media_root, sizeof(media_root));
        if (media_status == 0)
            p3_len = snprintf(p3, sizeof(p3), "%.300s/Android/data/%.120s/cache", media_root, a->pkg);
        if (p1_len < 0 || (size_t)p1_len >= sizeof(p1) ||
            p2_len < 0 || (size_t)p2_len >= sizeof(p2) ||
            (media_status == 0 && (p3_len < 0 || (size_t)p3_len >= sizeof(p3)))) {
            g_err_count++;
            continue;
        }
        if (media_status == -1) g_err_count++; /* 首次探测失败；缓存的后续失败不重复计数 */

        uint64_t s1 = is_dir(p1) ? dir_size(p1, 0) : 0;
        uint64_t s2 = is_dir(p2) ? dir_size(p2, 0) : 0;
        uint64_t s3 = media_status == 0 && is_dir(p3) ? dir_size(p3, 0) : 0;
        uint64_t sum = s1 + s2 + s3;
        if (sum == 0 || (long)sum < min_bytes) continue;

        CacheEntry *e = &entries[count++];
        snprintf(e->pkg, sizeof(e->pkg), "%.150s", a->pkg);
        e->uid = a->uid;
        e->sum = sum; e->s1 = s1; e->s2 = s2; e->s3 = s3;
        snprintf(e->p1, sizeof(e->p1), "%s", p1);
        snprintf(e->p2, sizeof(e->p2), "%s", p2);
        snprintf(e->p3, sizeof(e->p3), "%s", p3);
        total_all += sum;
    }

    qsort(entries, count, sizeof(CacheEntry), cmp_cache);

    printf("{\"ok\":true,\"scanned_apps\":%d,\"total_size\":%llu,\"matched\":%d,\"scanned_entries\":%ld,\"truncated\":%s,\"items\":[",
           g_app_count, (unsigned long long)total_all, count, g_tree_entries,
           g_tree_truncated ? "true" : "false");
    int begin = (offset > 0 && offset < count) ? offset : 0;
    int emitted = (limit > 0 && begin + limit < count) ? limit : (count - begin);
    for (int i = begin; i < begin + emitted; i++) {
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
        printf("],\"category\":\"app_cache\",\"risk\":\"L1\",\"cleanup_allowed\":true}");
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
    char roots_buf[2][PATH_LEN];
    int n0 = snprintf(roots_buf[0], sizeof(roots_buf[0]), "%s/Android/data", shared_root);
    int n1 = snprintf(roots_buf[1], sizeof(roots_buf[1]), "%s/Android/obb", shared_root);
    if (n0 < 0 || (size_t)n0 >= sizeof(roots_buf[0]) ||
        n1 < 0 || (size_t)n1 >= sizeof(roots_buf[1])) return 1;
    const char *roots[2] = {roots_buf[0], roots_buf[1]};
    printf("{\"ok\":true,\"candidates\":[");
    int first = 1;
    for (int r = 0; r < 2; r++) {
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

    /* 品牌归一化：不同 ROM 的 brand 值五花八门，落到统一标签上供规则表匹配 */
    char vendor[32];
    const char *b = brand[0] != 'u' ? brand : manuf;
    /* 厂商短名大小写不一（Redmi / redmi / REDMI 都有），统一忽略大小写比较 */
    if (strcasestr(b, "xiaomi") || strcasestr(b, "redmi") || strcasestr(b, "poco")) snprintf(vendor, sizeof(vendor), "xiaomi");
    else if (strcasestr(b, "huawei") || strcasestr(b, "honor")) snprintf(vendor, sizeof(vendor), "huawei");
    else if (strcasestr(b, "oppo") || strcasestr(b, "realme") || strcasestr(b, "oneplus")) snprintf(vendor, sizeof(vendor), "oppo");
    else if (strcasestr(b, "vivo") || strcasestr(b, "iqoo")) snprintf(vendor, sizeof(vendor), "vivo");
    else if (strcasestr(b, "samsung")) snprintf(vendor, sizeof(vendor), "samsung");
    else if (strcasestr(b, "google")) snprintf(vendor, sizeof(vendor), "google");
    else if (strcasestr(b, "motorola") || strcasestr(b, "moto")) snprintf(vendor, sizeof(vendor), "motorola");
    else if (strcasestr(b, "nokia")) snprintf(vendor, sizeof(vendor), "nokia");
    else if (strcasestr(b, "sony")) snprintf(vendor, sizeof(vendor), "sony");
    else if (strcasestr(b, "asus")) snprintf(vendor, sizeof(vendor), "asus");
    else if (strcasestr(b, "meizu") || strcasestr(b, "flyme")) snprintf(vendor, sizeof(vendor), "meizu");
    else if (strcasestr(b, "lenovo") || strcasestr(b, "zuk")) snprintf(vendor, sizeof(vendor), "lenovo");
    else snprintf(vendor, sizeof(vendor), "generic");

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

/* 展开一级通配：把星号前的父目录列出来逐个拼接 */
static void expand_and_scan(const char *pattern, uint64_t *total, int *hits) {
    const char *star = strchr(pattern, '*');
    if (!star) {
        if (is_dir(pattern)) {
            uint64_t sz = dir_size(pattern, 0);
            if (sz > 0) { *total += sz; (*hits)++; }
        }
        return;
    }
    /* 取 '*' 前最后一个 '/' 作为父目录 */
    char parent[PATH_LEN];
    size_t plen = (size_t)(star - pattern);
    while (plen > 0 && pattern[plen - 1] != '/') plen--;
    if (plen == 0) return;
    snprintf(parent, sizeof(parent), "%.*s", (int)(plen - 1), pattern);
    const char *suffix = star + 1;   /* '*' 后面的部分 */
    DIR *d = opendir(parent);
    if (!d) return;
    struct dirent *e;
    char full[PATH_LEN * 2];
    while ((e = readdir(d)) != NULL) {
        if (e->d_name[0] == '.') continue;
        snprintf(full, sizeof(full), "%s/%s%s", parent, e->d_name, suffix);
        if (!is_dir(full) || is_symlink(full)) continue;
        uint64_t sz = dir_size(full, 0);
        if (sz > 0) { *total += sz; (*hits)++; }
    }
    closedir(d);
}

static int path_is_allowed(const char *path);
static void load_whitelist(const char *file);

static int cmd_system(const char *rules_file, const char *whitelist_file) {
    char brand[64] = "unknown", manuf[64] = "unknown";
    read_prop("ro.product.brand", brand, sizeof(brand));
    read_prop("ro.product.manufacturer", manuf, sizeof(manuf));
    char vendor[32];
    const char *b = brand[0] != 'u' ? brand : manuf;
    if (strcasestr(b, "xiaomi") || strcasestr(b, "redmi") || strcasestr(b, "poco")) snprintf(vendor, sizeof(vendor), "xiaomi");
    else if (strcasestr(b, "huawei") || strcasestr(b, "honor")) snprintf(vendor, sizeof(vendor), "huawei");
    else if (strcasestr(b, "oppo") || strcasestr(b, "realme") || strcasestr(b, "oneplus")) snprintf(vendor, sizeof(vendor), "oppo");
    else if (strcasestr(b, "vivo") || strcasestr(b, "iqoo")) snprintf(vendor, sizeof(vendor), "vivo");
    else if (strcasestr(b, "samsung")) snprintf(vendor, sizeof(vendor), "samsung");
    else snprintf(vendor, sizeof(vendor), "generic");

    load_whitelist(whitelist_file);
    int n = load_rules(rules_file, vendor);
    if (n < 0) return 2;

    printf("{\"ok\":true,\"vendor\":");
    json_str(vendor);
    printf(",\"rules\":%d,\"items\":[", n);
    int first = 1;
    uint64_t total = 0;
    for (int i = 0; i < g_rule_count; i++) {
        Rule *r = &g_rules[i];
        if (!strcmp(r->risk, "L4")) continue;   /* 保护项不参与扫描输出 */
        uint64_t sz = 0;
        int hits = 0;
        expand_and_scan(r->path, &sz, &hits);
        if (sz == 0) continue;
        total += sz;
        if (!first) putchar(',');
        first = 0;
        printf("{\"path\":");
        json_str(r->path);
        printf(",\"size\":%llu,\"hits\":%d,\"risk\":", (unsigned long long)sz, hits);
        json_str(r->risk);
        printf(",\"desc\":");
        json_str(r->desc);
        int cleanup_allowed = (!strcmp(r->risk, "L1") || !strcmp(r->risk, "L2")) &&
            !strchr(r->path, 42) && path_is_allowed(r->path);
        printf(",\"category\":\"system_junk\",\"cleanup_allowed\":%s}",
            cleanup_allowed ? "true" : "false");
    }
    printf("],\"total_size\":%llu,\"errors\":%ld}\n", (unsigned long long)total, g_err_count);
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
    "/data/data/com.tencent.mobileqq",
    "/data/user/0/com.tencent.mobileqq",
    "/data/user/0/com.tencent.mm/MicroMsg",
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

static int str_prefix(const char *s, const char *prefix) {
    return strncmp(s, prefix, strlen(prefix)) == 0;
}

/* 逐级检查符号链接；返回 1 表示发现软链（应拒绝） */
/*
 * 系统标准挂载别名本身就是符号链接（/sdcard、/storage/emulated、/data/user），
 * 这些不是逃逸，放行；其余任何一级出现软链都视为不可信。
 */
static const char *g_symlink_known[] = {
    "/sdcard", "/storage/emulated", "/storage/self", "/data/user", "/data/data",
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
    "code_cache",   /* 代码缓存删了要重新 dex，收益低风险高，不进自动清理 */
};
#define PROTECTED_SUBSTR_COUNT ((int)(sizeof(g_protected_segment)/sizeof(g_protected_segment[0])))

/* 判断 path 中是否出现某个完整路径段 */
static int has_segment(const char *path, const char *seg) {
    size_t sl = strlen(seg);
    const char *p = path;
    while ((p = strstr(p, seg)) != NULL) {
        int left_ok = (p == path) || (p[-1] == '/');
        int right_ok = (p[sl] == '\0') || (p[sl] == '/');
        if (left_ok && right_ok) return 1;
        p += sl;
    }
    return 0;
}

/* ---------- 白名单 ---------- */
/*
 * 白名单之前只在界面显示数量，清理链路根本没读它。这里补上：
 *   以 / 开头的条目按路径前缀匹配
 *   其余条目按包名匹配（命中则整个应用的缓存都不动）
 * 任何一条命中都拒绝删除。
 */
#define MAX_WL 256
static char g_wl_paths[MAX_WL][PATH_LEN];
static int g_wl_path_count = 0;
static char g_wl_pkgs[MAX_WL][PKG_LEN];
static int g_wl_pkg_count = 0;

static void load_whitelist(const char *file) {
    g_wl_path_count = 0;
    g_wl_pkg_count = 0;
    if (!file) return;
    FILE *f = fopen(file, "r");
    if (!f) return;
    char line[PATH_LEN];
    while (fgets(line, sizeof(line), f)) {
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        char *nl = strpbrk(p, "\r\n");
        if (nl) *nl = '\0';
        if (!*p || *p == '#') continue;
        if (*p == '/') {
            if (g_wl_path_count < MAX_WL) {
                snprintf(g_wl_paths[g_wl_path_count], PATH_LEN, "%.400s", p);
                g_wl_path_count++;
            }
        } else {
            if (g_wl_pkg_count < MAX_WL) {
                snprintf(g_wl_pkgs[g_wl_pkg_count], PKG_LEN, "%.150s", p);
                g_wl_pkg_count++;
            }
        }
    }
    fclose(f);
}

static int whitelist_path_match(const char *path) {
    for (int i = 0; i < g_wl_path_count; i++) {
        const char *w = g_wl_paths[i];
        size_t l = strlen(w);
        if (l == 0) continue;
        if (strncmp(path, w, l) == 0) return 1;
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
    static const char *roots[] = {"/sdcard/Android/data/", "/sdcard/Android/obb/",
        "/storage/emulated/0/Android/data/", "/storage/emulated/0/Android/obb/",
        "/data/media/0/Android/data/", "/data/media/0/Android/obb/"};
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

static int is_manual_shared_file_path(const char *path) {
    static const char *roots[] = {"/sdcard/", "/storage/emulated/0/", "/data/media/0/"};
    static const char *protected[] = {
        "/DCIM", "/Pictures", "/Movies", "/Documents", "/Android"
    };
    int under_root = 0;
    for (size_t i = 0; i < sizeof(roots) / sizeof(roots[0]); i++) {
        size_t n = strlen(roots[i]);
        if (strncmp(path, roots[i], n) == 0 && path[n] != '\0') { under_root = 1; break; }
    }
    if (!under_root || strstr(path, "/../") || strstr(path, "/..")) return 0;
    for (size_t i = 0; i < sizeof(protected) / sizeof(protected[0]); i++)
        if (strstr(path, protected[i]) != NULL) return 0;
    return 1;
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

static int path_is_allowed(const char *path) {
    for (int i = 0; i < PROTECTED_COUNT; i++)
        if (str_prefix(path, g_protected_prefix[i])) return 0;
    for (int i = 0; i < PROTECTED_SUBSTR_COUNT; i++)
        if (has_segment(path, g_protected_segment[i])) return 0;
    if (whitelist_path_match(path)) return 0;

    /* 仅允许用户明确勾选的卸载残留：Android/data 或 obb 下单个包名目录，
       且包名必须已从系统包清单确认不存在。 */
    if (is_manual_corpse_path(path) || is_manual_shared_file_path(path)) return 1;

    if (is_exact_app_cache_path(path) || is_exact_shared_cache_path(path))
        return 1;

    for (int i = 0; i < ALLOWED_ROOT_COUNT; i++) {
        const char *r = g_allowed_roots[i];
        size_t rl = strlen(r);
        if (strncmp(path, r, rl) == 0 && (path[rl] == '\0' || path[rl] == '/')) return 1;
    }
    return 0;
}

/* 基于目录 fd 的递归清理。
 * openat(O_NOFOLLOW) 防止目录项被替换成软链后逃逸；
 * unlinkat 相对已打开的父目录操作，避免拼接路径产生的 TOCTOU 窗口。
 * 仅清空已打开目录，不跟随任何符号链接。
 */
static uint64_t clear_dir_fd(int dirfd, int *removed, int *failed) {
    int scanfd = dup(dirfd);
    if (scanfd < 0) { (*failed)++; return 0; }
    DIR *d = fdopendir(scanfd);
    if (!d) { close(scanfd); (*failed)++; return 0; }
    uint64_t freed = 0;
    struct dirent *e;
    while ((e = readdir(d)) != NULL) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        struct stat st;
        if (fstatat(dirfd, e->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
            (*failed)++;
            continue;
        }
        if (S_ISLNK(st.st_mode)) {
            if (unlinkat(dirfd, e->d_name, 0) == 0) (*removed)++;
            else (*failed)++;
            continue;
        }
        if (S_ISDIR(st.st_mode)) {
            int childfd = openat(dirfd, e->d_name,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (childfd < 0) { (*failed)++; continue; }
            struct stat opened;
            if (fstat(childfd, &opened) != 0 ||
                opened.st_dev != st.st_dev || opened.st_ino != st.st_ino) {
                close(childfd);
                (*failed)++;
                continue;
            }
            freed += clear_dir_fd(childfd, removed, failed);
            close(childfd);
            if (unlinkat(dirfd, e->d_name, AT_REMOVEDIR) != 0) (*failed)++;
        } else if (S_ISREG(st.st_mode)) {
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

/* 从根目录逐级 openat(O_NOFOLLOW)，目录清理不再通过完整路径跟随中间软链接。 */
static int open_dir_nofollow_path(const char *path) {
    if (!path || path[0] != '/' || strlen(path) >= PATH_LEN * 2) return -1;
    char copy[PATH_LEN * 2];
    snprintf(copy, sizeof(copy), "%s", path);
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

static uint64_t clear_dir_contents(const char *path, int *removed, int *failed) {
    int fd = open_dir_nofollow_path(path);
    if (fd < 0) { (*failed)++; return 0; }
    struct stat opened;
    if (fstat(fd, &opened) != 0 || !S_ISDIR(opened.st_mode)) {
        close(fd);
        (*failed)++;
        return 0;
    }
    uint64_t freed = clear_dir_fd(fd, removed, failed);
    close(fd);
    return freed;
}

/* 所有普通文件统一使用逐级 no-follow 父目录 fd + unlinkat，避免 TOCTOU。 */
static int unlink_regular_file_nofollow(const char *path, uint64_t *size_out) {
    char copy[PATH_LEN * 2];
    if (!path || strlen(path) >= sizeof(copy)) return -1;
    snprintf(copy, sizeof(copy), "%s", path);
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
    if (fstatat(dirfd, base, &st, AT_SYMLINK_NOFOLLOW) != 0 ||
        !S_ISREG(st.st_mode) || unlinkat(dirfd, base, 0) != 0) {
        close(dirfd);
        return -1;
    }
    close(dirfd);
    if (size_out) *size_out = (uint64_t)st.st_size;
    return 0;
}

static int cmd_clean(int apply) {
    char line[PATH_LEN * 2];
    printf("{\"ok\":true,\"dry_run\":%s,\"results\":[", apply ? "false" : "true");
    int first = 1;
    uint64_t total_freed = 0;
    int ok_count = 0, fail_count = 0, skip_count = 0;
    while (fgets(line, sizeof(line), stdin)) {
        char *nl = strpbrk(line, "\r\n");
        if (nl) *nl = '\0';
        if (!line[0] || line[0] == '#') continue;

        const char *reject = NULL;
        if (line[0] != '/') reject = "not_absolute";
        else if (has_dotdot_segment(line)) reject = "path_traversal";
        else if (strpbrk(line, "\"'`|;&$<>")) reject = "illegal_char";
        else if (!path_is_allowed(line)) reject = "outside_allowed_roots";
        else if (path_has_symlink(line)) reject = "symlink_component";

        struct stat st;
        if (!reject && lstat(line, &st) != 0) reject = "not_found";
        if (!reject && is_manual_shared_file_path(line) && !S_ISREG(st.st_mode)) reject = "manual_file_only";
        if (!reject && !S_ISDIR(st.st_mode) && !S_ISREG(st.st_mode)) reject = "not_regular";
        char pkg[PKG_LEN];
        if (!reject && cache_path_package(line, pkg, sizeof(pkg)) &&
            whitelist_pkg_match(pkg)) reject = "whitelisted_package";

        if (!first) putchar(',');
        first = 0;
        printf("{\"path\":");
        json_str(line);

        if (reject) {
            skip_count++;
            printf(",\"status\":\"rejected\",\"reason\":\"%s\"}", reject);
            continue;
        }
        if (!apply) {
            uint64_t sz = S_ISDIR(st.st_mode) ? dir_size(line, 0) : (uint64_t)st.st_size;
            printf(",\"status\":\"would_delete\",\"size\":%llu}", (unsigned long long)sz);
            total_freed += sz;
            continue;
        }
        int removed = 0, failed = 0;
        uint64_t freed;
        if (S_ISDIR(st.st_mode)) {
            freed = clear_dir_contents(line, &removed, &failed);
        } else {
            freed = 0;
            if (unlink_regular_file_nofollow(line, &freed) != 0) { freed = 0; failed = 1; }
            else removed = 1;
        }
        if (failed == 0) {
            ok_count++;
            total_freed += freed;
            printf(",\"status\":\"deleted\",\"size\":%llu,\"removed\":%d}", (unsigned long long)freed, removed);
        } else {
            fail_count++;
            printf(",\"status\":\"partial\",\"size\":%llu,\"removed\":%d,\"failed\":%d}",
                   (unsigned long long)freed, removed, failed);
        }
    }
    printf("],\"deleted\":%d,\"failed\":%d,\"rejected\":%d,\"freed_size\":%llu}\n",
           ok_count, fail_count, skip_count, (unsigned long long)total_freed);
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
        if (storage_budget_exhausted()) break;
        g_walk_entries++;
        int n = snprintf(child, sizeof(child), "%s/%.200s", path, e->d_name);
        if (n <= 0 || (size_t)n >= sizeof(child)) { g_walk_errors++; continue; }
        struct stat st;
        if (lstat(child, &st) != 0) { g_walk_errors++; continue; }
        if (S_ISLNK(st.st_mode)) continue;
        if (S_ISDIR(st.st_mode)) {
            /* 跳过应用缓存目录，那是 AppCleaner 的活，避免同一批字节被统计两次 */
            if (strstr(child, "/Android/data/") || strstr(child, "/Android/obb/")) continue;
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

static int cmd_storage(const char *root) {
    char resolved[PATH_LEN];
    if (resolve_shared_scan_root(root, resolved, sizeof(resolved)) != 0) {
        fprintf(stderr, "ERR inaccessible shared-storage root: %s (%s)\n",
            root ? root : "(null)", strerror(errno));
        return 1;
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
        if (dup_budget_exhausted()) break;
        g_dup_entries++;
        int n = snprintf(child, sizeof(child), "%s/%.500s", path, e->d_name);
        if (n < 0 || (size_t)n >= sizeof(child)) { g_dup_errors++; continue; }
        struct stat st;
        if (lstat(child, &st) != 0) { g_dup_errors++; continue; }
        if (S_ISLNK(st.st_mode)) continue;
        if (S_ISDIR(st.st_mode)) {
            /* 应用私有数据和 OBB 不属于普通共享文件整理范围。 */
            if (strstr(child, "/Android/data/") || strstr(child, "/Android/obb/")) continue;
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

static int cmd_duplicates(const char *root, uint64_t min_size) {
    char resolved[PATH_LEN];
    if (resolve_shared_scan_root(root, resolved, sizeof(resolved)) != 0) {
        fprintf(stderr, "ERR invalid or inaccessible shared-storage root: %s (%s)\n",
            root ? root : "(null)", strerror(errno));
        return 1;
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
    printf(",\"min_size\":%llu,\"scanned_entries\":%ld,\"candidate_files\":%d,\"hashed_bytes\":%llu,\"compared_bytes\":%llu,\"truncated\":%s,\"errors\":%ld,\"groups\":[",
        (unsigned long long)min_size, g_dup_entries, g_dup_count,
        (unsigned long long)g_dup_hash_bytes, (unsigned long long)g_dup_compare_bytes,
        g_dup_truncated ? "true" : "false", g_dup_errors);

    int first_group = 1;
    uint64_t duplicate_bytes = 0;
    int duplicate_files = 0;
    for (int i = 0; i < g_dup_count; i++) {
        DupFile *base = &g_dup_files[i];
        if (base->emitted || !base->hashed) continue;
        int matches[DUP_MAX_FILES];
        int match_count = 0;
        matches[match_count++] = i;
        for (int j = i + 1; j < g_dup_count; j++) {
            DupFile *other = &g_dup_files[j];
            if (other->size > base->size) break;
            if (!other->hashed || other->size != base->size || other->hash != base->hash || other->emitted) continue;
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
            if (k) putchar(',');
            printf("{\"path\":");
            json_str(g_dup_files[matches[k]].path);
            printf("}");
        }
        printf("]}");
        duplicate_bytes += base->size * (uint64_t)(match_count - 1);
        duplicate_files += match_count;
    }
    printf("],\"duplicate_bytes_reclaimable\":%llu,\"duplicate_file_count\":%d}\n",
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
            if (strstr(child, "/Android/data/") || strstr(child, "/Android/obb/")) continue;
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
        int data_len = snprintf(p2, sizeof(p2), "%.470s", a->data_dir);
        if (data_len < 0 || (size_t)data_len >= sizeof(p2)) {
            g_err_count++;
            continue;
        }
        uint64_t d = is_dir(p2) ? dir_size(p2, 0) : 0;
        uint64_t e = 0, o = 0;
        if (resolve_user_media_root(android_user, media_root, sizeof(media_root)) == 0) {
            int ext_len = snprintf(p2, sizeof(p2), "%.300s/Android/data/%.150s", media_root, a->pkg);
            int obb_len = snprintf(p3, sizeof(p3), "%.300s/Android/obb/%.150s", media_root, a->pkg);
            if (ext_len < 0 || (size_t)ext_len >= sizeof(p2) ||
                obb_len < 0 || (size_t)obb_len >= sizeof(p3)) {
                g_err_count++;
            } else {
                e = is_dir(p2) ? dir_size(p2, 0) : 0;
                o = is_dir(p3) ? dir_size(p3, 0) : 0;
            }
        } else {
            /* 外部存储不可访问时不能伪装成完整结果；私有 dataDir 仍可独立统计。 */
            if (resolve_user_media_root(android_user, media_root, sizeof(media_root)) == -1)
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

static void usage(void) {
    fprintf(stderr,
        "autopurge_scan " VERSION "\n"
        "  apps                 列出已安装应用\n"
        "  cache [--min BYTES] [--limit N] [--offset N] [--skip-running]\n"
        "  dir <PATH>           统计单目录\n"
        "  corpse               卸载残留候选\n"
        "  brand                设备品牌与系统版本\n"
        "  appsize [--limit N]  各应用总占用（含 Android/data 与 obb）\n"
        "  clean [--apply]      从 stdin 读取路径并清理（默认 dry-run）\n"
        "  storage [ROOT]       存储分析：大文件排行与类型统计\n"
        "  duplicates [ROOT] [--min BYTES] 只读查找重复文件\n"
        "  apk [ROOT] [--limit N] 只读发现 APK/XAPK/APKS/APKM\n"
        "  system [--rules F]   系统垃圾扫描（规则驱动）\n"
        "  version\n");
}

int main(int argc, char **argv) {
    if (argc < 2) { usage(); return 1; }
    const char *c = argv[1];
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
        load_whitelist(wl);
        if (skip_running) collect_running();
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
        const char *root = argc > 2 ? argv[2] : "/sdcard";
        if (root[0] != '/') { fprintf(stderr, "ERR need absolute root\n"); return 1; }
        return cmd_storage(root);
    }
    if (!strcmp(c, "duplicates")) {
        const char *root = argc > 2 && argv[2][0] != '-' ? argv[2] : "/sdcard";
        uint64_t min_size = DUP_MIN_BYTES;
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--min") && i + 1 < argc) min_size = (uint64_t)strtoull(argv[++i], NULL, 10);
        }
        return cmd_duplicates(root, min_size);
    }
    if (!strcmp(c, "apk")) {
        const char *root = argc > 2 ? argv[2] : "/sdcard";
        int limit = APK_MAX;
        for (int i = 3; i < argc; i++)
            if (!strcmp(argv[i], "--limit") && i + 1 < argc) limit = atoi(argv[++i]);
        return cmd_apk(root, limit);
    }
    if (!strcmp(c, "clean")) {
        int apply = 0;
        const char *wl = NULL;
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--apply")) apply = 1;
            else if (!strcmp(argv[i], "--whitelist") && i + 1 < argc) wl = argv[++i];
        }
        load_whitelist(wl);
        return cmd_clean(apply);
    }
    if (!strcmp(c, "system")) {
        const char *rf = DEFAULT_RULES;
        const char *wl = NULL;
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--rules") && i + 1 < argc) rf = argv[++i];
            else if (!strcmp(argv[i], "--whitelist") && i + 1 < argc) wl = argv[++i];
        }
        return cmd_system(rf, wl);
    }
    usage();
    return 1;
}
