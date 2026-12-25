#!/bin/sh
# Engine behavior tests for the deep-clean pipeline. Runs anywhere as root
# (CI runner or a container): it builds a throw-away app tree under /data and
# checks that only rule-matched caches are removed and everything else stays.
#
# Usage: tests/engine_tests.sh /path/to/autopurge_scan
set -eu

# This script creates and deletes throw-away directories directly under /data.
# Never run it on a real Android device.
if [ -e /data/system/packages.list ]; then
    echo "engine_tests.sh: refusing to run on a real Android system" >&2
    exit 1
fi

BIN="${1:?usage: engine_tests.sh <autopurge_scan>}"
BIN="$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")"
WORK="$(mktemp -d)"
PKG_DIR=/data/user/0/com.autopurge.test
DE_DIR=/data/user_de/0/com.autopurge.test
EXT_DIR=/data/media/0/Android/data/com.autopurge.test
LIST="$WORK/packages.list"
RULES="$(cd "$(dirname "$0")/.." && pwd)/source/engine/rules/deep_paths.conf"
SYSRULES="$WORK/system_paths.conf"
WL="$WORK/whitelist.conf"
: > "$WL"

cleanup() {
    rm -rf "$PKG_DIR" "$DE_DIR" "$EXT_DIR" "$LIST" "$WORK"
    rm -rf /data/anr /data/log /data/system/dropbox
    rm -f /data/system/keep.txt
    rmdir /data/system 2>/dev/null || true
    rm -rf /data/media/0/Android /data/user_de/0/com.autopurge.test /data/user/0/com.tencent.mm
    rm -rf /data/media/0/DCIM /data/media/0/.trashed-* /data/log/star_log
    rmdir /data/media/0/Android/data /data/media/0/Android /data/media/0 /data/media \
        /data/user_de/0 /data/user_de /data/user/0 /data/user /data 2>/dev/null || true
}
trap cleanup EXIT

mkdir -p /data/system /data/user/0 /data/user_de/0 /data/media/0/Android/data "$WORK/outside"
printf 'com.autopurge.test 10123 0 /data/user/0/com.autopurge.test default 3003\n' > "$LIST"
printf 'outside\n' > "$WORK/outside/secret.txt"

old() { touch -d '3 days ago' "$1"; }
mk() { mkdir -p "$(dirname "$1")"; printf '%s' "$2" > "$1"; }

mk "$PKG_DIR/cache/old.bin" 1234567890; old "$PKG_DIR/cache/old.bin"
mk "$PKG_DIR/cache/new.bin" abc
mk "$PKG_DIR/code_cache/x.dex" dex
mk "$PKG_DIR/files/logs/old.log" oldlog; old "$PKG_DIR/files/logs/old.log"
mk "$PKG_DIR/files/logs/today.log" todaylog
mk "$PKG_DIR/files/upgrade/app.apk" apk
mk "$PKG_DIR/files/keep.txt" keep
mk "$PKG_DIR/files/databases/important.db" db
mk "$PKG_DIR/files/backup/database_dump.sql" dump
mk "$PKG_DIR/app_webview/Default/Cache/Cache_Data/f_0" webcache
mk "$PKG_DIR/app_webview/Default/Code Cache/js/f_1" jscache
mk "$PKG_DIR/app_webview/Default/Cookies" cookies
mk "$PKG_DIR/app_webview/Default/Local Storage/leveldb/x" localstorage
mk "$PKG_DIR/files/webview_bytedance/x" bytedance
mk "$PKG_DIR/app_pangle/cache/1" ad
mk "$DE_DIR/cache/de.bin" decache
mk "$DE_DIR/files/keep.txt" dekeep
mk "$EXT_DIR/files/.thumbnails/t.jpg" thumb
mk "$EXT_DIR/files/keep.txt" extkeep
mk "$EXT_DIR/cache/ext.bin" extcache
ln -s "$WORK/outside" "$PKG_DIR/files/logs/escape"
ln -s "$WORK/outside" "$PKG_DIR/files/escape2"

cat > "$SYSRULES" <<'EOF'
[common]
/data/anr|L2|ANR traces
/data/log|L2|System log
/data/log/*_log|L2|Star log
/data/system/dropbox|L2|Dropbox
/data/local/tmp|L3|Manual only
[protected]
/data/system|L4|System config
EOF
mkdir -p /data/anr /data/log /data/system/dropbox
printf 'anr' > /data/anr/trace.txt
printf 'log' > /data/log/a.log
printf 'drop' > /data/system/dropbox/d.txt
printf 'other' > /data/system/keep.txt
# 通配规则的目标，以及共享存储上的回收站和相册
mkdir -p /data/log/star_log /data/media/0/.trashed-1 /data/media/0/DCIM/.trashed-2
printf 'star' > /data/log/star_log/entry
printf 'trash' > /data/media/0/.trashed-1/old.txt
printf 'trash' > /data/media/0/DCIM/.trashed-2/old.txt
printf 'photo' > /data/media/0/DCIM/photo.jpg

pass=0
fail=0
check() {
    # check <description> <shell test...>
    desc="$1"; shift
    if "$@"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $desc"; fi
}
exists() { [ -e "$1" ]; }
gone() { [ ! -e "$1" ]; }

echo "== 1. deep scan lists rule-matched caches and respects guards"
"$BIN" deep --tier basic,deep,special --deep-rules "$RULES" --packages "$LIST" --whitelist "$WL" \
    --rules "$SYSRULES" > "$WORK/deep.json"
python3 - "$WORK/deep.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["ok"] is True, d
paths = {i["path"]: i for i in d["items"]}
base = "/data/user/0/com.autopurge.test"
want = {
    base + "/code_cache": "code_cache",
    base + "/files/logs": "logs",
    base + "/files/upgrade": "upgrade",
    base + "/files/webview_bytedance": "webview",
    base + "/app_webview/Default/Cache": "webview",
    base + "/app_webview/Default/Code Cache": "webview",
    base + "/app_pangle": "ad_cache",
    "/data/media/0/Android/data/com.autopurge.test/files/.thumbnails": "thumbs",
}
for p, cat in want.items():
    assert p in paths, (p, sorted(paths))
    assert paths[p]["category"] == cat, (p, paths[p])
for p in (base + "/files", base + "/files/databases", base + "/files/backup/database_dump.sql",
          base + "/app_webview/Default/Cookies", base + "/files/escape2", base + "/files/logs/escape",
          base + "/files/logs/today.log", base + "/files/webview_bytedance/x"):
    assert p not in paths, ("must not be a candidate", p)
logs = paths[base + "/files/logs"]
assert logs["size"] == len("oldlog"), logs
assert logs["recent"] == len("todaylog"), logs
logs = paths[base + "/files/logs"]
assert logs["size"] == len("oldlog"), logs
print("deep scan: %d candidates, %.0f bytes" % (len(paths), d["total_size"]))
EOF

echo "== 2. clean rejects everything that is not a rule-matched cache"
"$BIN" clean --tier basic,deep --deep-rules "$RULES" --packages "$LIST" --whitelist "$WL" --rules "$SYSRULES" > "$WORK/clean.json" <<EOF
$PKG_DIR/files
$PKG_DIR/files/keep.txt
$PKG_DIR/files/databases/important.db
$PKG_DIR/files/escape2
$PKG_DIR/files/logs/escape
$PKG_DIR/app_webview/Default/Cookies
$PKG_DIR/files/logs/../keep.txt
/data/system/keep.txt
/data/media/0/Android/data/com.autopurge.test/files/keep.txt
$PKG_DIR/files/upgrade
$PKG_DIR/code_cache
/data/anr
/data/system/dropbox
/data/log
/data/local/tmp
EOF
python3 - "$WORK/clean.json" "$PKG_DIR" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
st = {r["path"]: r for r in d["results"]}
base = sys.argv[2]
for p in (base + "/files", base + "/files/keep.txt", base + "/files/databases/important.db",
          base + "/files/escape2", base + "/files/logs/escape", base + "/app_webview/Default/Cookies",
          base + "/files/logs/../keep.txt", "/data/system/keep.txt",
          "/data/media/0/Android/data/com.autopurge.test/files/keep.txt", "/data/local/tmp"):
    assert st[p]["status"] == "rejected", (p, st[p])
for p in (base + "/files/upgrade", base + "/code_cache", "/data/anr", "/data/system/dropbox", "/data/log"):
    assert st[p]["status"] == "would_delete", (p, st[p])
print("clean dry-run: %d rejected, %d would be cleaned" % (d["rejected"], len(st) - d["rejected"]))
EOF
check "dry-run leaves the upgrade package" exists "$PKG_DIR/files/upgrade/app.apk"

echo "== 3. clean --apply removes only matched caches and keeps recent files"
"$BIN" clean --apply --tier basic,deep --deep-rules "$RULES" --packages "$LIST" --whitelist "$WL" --rules "$SYSRULES" > "$WORK/clean2.json" <<EOF
$PKG_DIR/files/logs
$PKG_DIR/files/upgrade
$PKG_DIR/code_cache
$PKG_DIR/app_webview/Default/Cache
$PKG_DIR/files/escape2
$PKG_DIR/files/logs/escape
/data/anr
/data/system/dropbox
/data/log
/data/system/keep.txt
EOF
check "old log removed" gone "$PKG_DIR/files/logs/old.log"
check "today's log kept by age rule" exists "$PKG_DIR/files/logs/today.log"
check "upgrade package removed" gone "$PKG_DIR/files/upgrade/app.apk"
check "upgrade directory itself kept" exists "$PKG_DIR/files/upgrade"
check "code cache contents removed" gone "$PKG_DIR/code_cache/x.dex"
check "web cache contents removed" gone "$PKG_DIR/app_webview/Default/Cache/Cache_Data"
check "cookies kept" exists "$PKG_DIR/app_webview/Default/Cookies"
check "code cache dir not matched by this run left alone" exists "$PKG_DIR/app_webview/Default/Code Cache/js/f_1"
check "symlink target untouched" exists "$WORK/outside/secret.txt"
check "directory symlink itself removed" gone "$PKG_DIR/files/logs/escape"
check "system config kept" exists "/data/system/keep.txt"
check "anr traces cleared, dir kept" sh -c "[ -d /data/anr ] && [ ! -e /data/anr/trace.txt ]"
check "dropbox cleared" gone "/data/system/dropbox/d.txt"

echo "== 4. whitelist blocks cache cleaning"
printf '%s\n' "$PKG_DIR/cache" > "$WL"
printf 'x' > "$PKG_DIR/cache/new.bin"
printf '%s\n' "$PKG_DIR/cache" | "$BIN" clean --apply --whitelist "$WL" --rules "$SYSRULES" > "$WORK/clean3.json"
check "whitelisted cache kept" exists "$PKG_DIR/cache/new.bin"
: > "$WL"

echo "== 5. runclean summarises categories and cleans app caches"
printf 'anr' > /data/anr/trace.txt
"$BIN" runclean --tier deep --deep-rules "$RULES" --packages "$LIST" --whitelist "$WL" --rules "$SYSRULES" > "$WORK/run.json"
python3 - "$WORK/run.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["ok"] is True and d["dry_run"] is True, d
cats = {c["category"]: c for c in d["categories"]}
assert "app_cache" in cats and cats["app_cache"]["size"] > 0, cats
assert "system_junk" in cats and "thumbs" in cats, cats
assert all(c["failed"] == 0 for c in d["categories"]), cats
print("runclean dry-run: " + ", ".join("%s %.0f B" % (c, v["size"]) for c, v in cats.items()))
EOF
check "dry-run changed nothing" exists "$PKG_DIR/cache/old.bin"
"$BIN" runclean --apply --tier deep --deep-rules "$RULES" --packages "$LIST" --whitelist "$WL" --rules "$SYSRULES" > "$WORK/run2.json"
check "app cache cleaned" gone "$PKG_DIR/cache/old.bin"
check "cache dir kept" exists "$PKG_DIR/cache"
check "de cache cleaned" gone "$DE_DIR/cache/de.bin"
check "ext cache cleaned" gone "$EXT_DIR/cache/ext.bin"
check "ext private file kept" exists "$EXT_DIR/files/keep.txt"
check "thumbnails cleaned" gone "$EXT_DIR/files/.thumbnails/t.jpg"
check "de private file kept" exists "$DE_DIR/files/keep.txt"
check "private file kept" exists "$PKG_DIR/files/keep.txt"
check "database kept" exists "$PKG_DIR/files/databases/important.db"

echo "== 6. user lists are previewed first and guarded"
mk "$PKG_DIR/files/listcache/x" listed
cat > "$WORK/blacklist.conf" <<EOF
$PKG_DIR/files/listcache
$PKG_DIR/files/databases/important.db
/data/system/keep.txt
/data/media/0/Android/data/com.autopurge.test/files/keep.txt
$WORK/outside/secret.txt
EOF
"$BIN" lists --list "$WORK/blacklist.conf" --category blacklist --packages "$LIST" --whitelist "$WL" > "$WORK/lists.json"
python3 - "$WORK/lists.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["dry_run"] is True, d
paths = {i["path"] for i in d["items"] if i["status"] != "blocked"}
blocked = {i["path"]: i["reason"] for i in d["items"] if i["status"] == "blocked"}
assert "/data/user/0/com.autopurge.test/files/listcache" in paths, paths
assert "/data/system/keep.txt" in blocked and blocked["/data/system/keep.txt"] == "protected_path", blocked
assert any(p.endswith("/files/databases/important.db") for p in blocked), blocked
assert d["blocked"] >= 3, d
print("lists dry-run: %d candidates, %d blocked by guards" % (len(paths), d["blocked"]))
EOF
check "list dry-run changed nothing" exists "$PKG_DIR/files/listcache/x"
"$BIN" lists --list "$WORK/blacklist.conf" --category blacklist --apply --packages "$LIST" --whitelist "$WL" > "$WORK/lists2.json"
check "listed cache cleaned" gone "$PKG_DIR/files/listcache/x"
check "listed directory kept" exists "$PKG_DIR/files/listcache"
check "database still kept" exists "$PKG_DIR/files/databases/important.db"

echo "== 7. system wildcard rules match, and the recycle bin is emptied"
check "wildcard rule target cleaned by runclean" gone "/data/log/star_log/entry"
check "recycle bin at storage root emptied" gone "/data/media/0/.trashed-1/old.txt"
check "recycle bin beside photos emptied" gone "/data/media/0/DCIM/.trashed-2/old.txt"
check "photos in DCIM kept" exists "/data/media/0/DCIM/photo.jpg"
check "recycle bin directory removed" gone "/data/media/0/.trashed-1"

echo "== 8. an unreadable whitelist stops deletion"
printf 'x' > "$PKG_DIR/cache/blocked.bin"
if "$BIN" clean --apply --whitelist "$WORK/missing_whitelist.conf" --rules "$SYSRULES" <<EOF > "$WORK/wl.json"
$PKG_DIR/cache
EOF
then
    echo "FAIL: clean should refuse to run without a readable whitelist"
    fail=$((fail + 1))
else
    pass=$((pass + 1))
fi
check "cache kept when whitelist is unreadable" exists "$PKG_DIR/cache/blocked.bin"

echo "== 9. chat media is cleaned by age in runclean"
printf 'com.tencent.mm 10124 0 /data/user/0/com.tencent.mm default 3003\n' >> "$LIST"
mk "$PKG_DIR/../com.tencent.mm/MicroMsg/abc/image2/old.jpg" oldpic; touch -d '60 days ago' "$PKG_DIR/../com.tencent.mm/MicroMsg/abc/image2/old.jpg"
mk "$PKG_DIR/../com.tencent.mm/MicroMsg/abc/image2/new.jpg" newpic
"$BIN" runclean --apply --tier basic,deep,special --special-age 30 --deep-rules "$RULES" --packages "$LIST" \
    --whitelist "$WL" --rules "$SYSRULES" > "$WORK/run3.json"
check "chat image older than 30 days removed" gone "/data/user/0/com.tencent.mm/MicroMsg/abc/image2/old.jpg"
check "recent chat image kept" exists "/data/user/0/com.tencent.mm/MicroMsg/abc/image2/new.jpg"
printf '%s\n' "/data/user/0/com.tencent.mm/MicroMsg" > "$WL"
mk "/data/user/0/com.tencent.mm/MicroMsg/abc/image2/old2.jpg" oldpic2
old "/data/user/0/com.tencent.mm/MicroMsg/abc/image2/old2.jpg"; touch -d '60 days ago' "/data/user/0/com.tencent.mm/MicroMsg/abc/image2/old2.jpg"
"$BIN" runclean --apply --tier basic,deep,special --special-age 30 --deep-rules "$RULES" --packages "$LIST" \
    --whitelist "$WL" --rules "$SYSRULES" > "$WORK/run4.json"
check "whitelisted chat image kept even for special rules" exists "/data/user/0/com.tencent.mm/MicroMsg/abc/image2/old2.jpg"
: > "$WL"

echo
echo "engine tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
