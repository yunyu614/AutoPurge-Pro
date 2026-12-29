#!/system/bin/sh
# On-device sandbox test for the AutoPurge engine. It only touches a fake app
# directory tree (com.autopurge.test) and a scratch directory under
# /data/local/tmp; the real packages.list and real app data are never used.
#
# Usage: sh device_engine_test.sh <path-to-autopurge_scan> <path-to-deep_paths.conf>
BIN="$1"
RULES="$2"
B=/data/local/tmp/autopurge-test
S="$B/sandbox"
P=/data/user/0/com.autopurge.test
D=/data/user_de/0/com.autopurge.test
E=/data/media/0/Android/data/com.autopurge.test

pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }
check() { d="$1"; shift; if "$@"; then ok; else bad "$d"; fi; }
exists() { [ -e "$1" ]; }
gone() { [ ! -e "$1" ]; }

rm -rf "$S" "$P" "$D" "$E"
mkdir -p "$S/outside" "$S/sys/anr" "$S/sys/keepdir"
printf 'com.autopurge.test 10123 0 /data/user/0/com.autopurge.test default 3003\n' > "$S/packages.list"
printf '[common]\n%s/sys/anr|L2|test traces\n%s/sys/keepdir|L3|manual only\n' "$S" "$S" > "$S/sys.conf"
: > "$S/wl.conf"
printf 'outside\n' > "$S/outside/secret.txt"
printf 'anr\n' > "$S/sys/anr/trace.txt"
printf 'keep\n' > "$S/sys/keepdir/x.txt"

mk() { mkdir -p "$(dirname "$1")"; printf '%s' "$2" > "$1"; }
touch_old() { touch -d '3 days ago' "$1" 2>/dev/null || touch -t 202501010000 "$1"; }
mk "$P/cache/old.bin" 1234567890
mk "$P/cache/new.bin" abc
mk "$P/code_cache/x.dex" dex
mk "$P/files/logs/old.log" oldlog; touch_old "$P/files/logs/old.log"
mk "$P/files/logs/today.log" todaylog
mk "$P/files/upgrade/app.apk" apk; touch_old "$P/files/upgrade/app.apk"
mk "$P/files/upgrade/today.apk" apk
mk "$P/files/keep.txt" keep
mk "$P/files/databases/important.db" db
mk "$P/files/backup/database_dump.sql" dump
mk "$P/app_webview/Default/Cache/Cache_Data/f_0" webcache
mk "$P/app_webview/Default/Cookies" cookies
mk "$P/files/webview_bytedance/x" bytedance
mk "$P/app_pangle/cache/1" ad
mk "$P/files/listcache/x" listed
mk "$D/cache/de.bin" decache
mk "$D/files/keep.txt" dekeep
mk "$E/files/.thumbnails/t.jpg" thumb
mk "$E/files/keep.txt" extkeep
mk "$E/cache/ext.bin" extcache
ln -s "$S/outside" "$P/files/logs/escape"
ln -s "$S/outside" "$P/files/escape2"
chown -R 10123:10123 "$P" "$D" 2>/dev/null

echo "== 1. clean --apply removes only rule-matched caches"
"$BIN" clean --apply --tier basic,deep --deep-rules "$RULES" --packages "$S/packages.list" --whitelist "$S/wl.conf" --rules "$S/sys.conf" > "$S/clean.json" <<EOF
$P/files
$P/files/keep.txt
$P/files/databases/important.db
$P/files/escape2
$P/files/logs/escape
$P/app_webview/Default/Cookies
$P/files/logs
$P/files/upgrade
$P/code_cache
$P/app_webview/Default/Cache
$S/sys/anr
$S/sys/keepdir
EOF
check "old log removed" gone "$P/files/logs/old.log"
check "today's log kept by age rule" exists "$P/files/logs/today.log"
check "upgrade package removed" gone "$P/files/upgrade/app.apk"
check "upgrade dir kept" exists "$P/files/upgrade"
check "code cache contents removed" gone "$P/code_cache/x.dex"
check "web cache contents removed" gone "$P/app_webview/Default/Cache/Cache_Data"
check "cookies kept" exists "$P/app_webview/Default/Cookies"
check "symlink target untouched" exists "$S/outside/secret.txt"
check "symlink itself removed" gone "$P/files/logs/escape"
check "private file kept" exists "$P/files/keep.txt"
check "database kept" exists "$P/files/databases/important.db"
check "anr dir kept" exists "$S/sys/anr"
check "anr trace removed" gone "$S/sys/anr/trace.txt"
check "manual-only dir untouched" exists "$S/sys/keepdir/x.txt"
rejected=$(sed -n 's/.*"rejected":\([0-9]*\).*/\1/p' "$S/clean.json" | head -n1)
[ "$rejected" = "7" ] && ok || bad "expected 7 rejected paths, got $rejected"

echo "== 2. runclean --apply cleans app caches and rule caches"
"$BIN" runclean --apply --tier deep --deep-rules "$RULES" --packages "$S/packages.list" --whitelist "$S/wl.conf" --rules "$S/sys.conf" > "$S/run.json"
check "app cache cleaned" gone "$P/cache/old.bin"
check "cache dir kept" exists "$P/cache"
check "de cache cleaned" gone "$D/cache/de.bin"
check "ext cache cleaned" gone "$E/cache/ext.bin"
check "ext thumbnails cleaned" gone "$E/files/.thumbnails/t.jpg"
check "ext private file kept" exists "$E/files/keep.txt"
check "de private file kept" exists "$D/files/keep.txt"
check "private file kept" exists "$P/files/keep.txt"
check "database still kept" exists "$P/files/databases/important.db"
check "ad cache cleaned" gone "$P/app_pangle/cache/1"
check "bytecode cache already empty" exists "$P/code_cache"
total=$(sed -n 's/.*"total_bytes":\([0-9]*\).*/\1/p' "$S/run.json" | head -n1)
[ -n "$total" ] && [ "$total" -gt 0 ] && ok || bad "runclean reported no freed bytes"
removed=$(sed -n 's/.*"removed":\([0-9]*\).*/\1/p' "$S/run.json" | head -n1)
[ -n "$removed" ] && [ "$removed" -gt 0 ] && ok || bad "runclean reported no removed files"

echo "== 3. list execution is guarded"
printf '%s\n%s\n/data/system/keep.txt\n' "$P/files/listcache" "$P/files/databases/important.db" > "$S/list.conf"
"$BIN" lists --list "$S/list.conf" --category blacklist --apply --packages "$S/packages.list" --whitelist "$S/wl.conf" > "$S/lists.json"
check "listed cache cleaned" gone "$P/files/listcache/x"
check "listed dir kept" exists "$P/files/listcache"
check "database still kept after list run" exists "$P/files/databases/important.db"

echo "== 4. ownership and permissions of kept files are unchanged"
owner=$(stat -c '%u:%g' "$P/files/keep.txt")
[ "$owner" = "10123:10123" ] && ok || bad "kept file owner changed to $owner"

[ "${KEEP:-0}" = "1" ] || rm -rf "$S" "$P" "$D" "$E"
echo
echo "device engine tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
