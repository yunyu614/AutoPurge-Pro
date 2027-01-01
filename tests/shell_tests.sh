#!/bin/sh
# Host-side regression tests for the control script and its JSON outputs.
# The native scanner is replaced by a stub; behavior of the C engine is covered
# by tests/engine_tests.sh. No Android path under /system is required.
set -eu

REPO="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
T="$(mktemp -d)"
LOCK_BG_PID=""
trap 'kill "${LOCK_BG_PID:-}" 2>/dev/null || true; rm -rf "$T"' EXIT

MOD="$T/module"
CFG="$T/config"
mkdir -p "$MOD/bin" "$MOD/engine/rules" "$CFG/名单配置" "$CFG/自定义定时设置" \
  "$T/storage/Download/nested" "$T/priv" "$T/quarantine"
cp "$REPO/source/bin/autopurge_ctl.sh" "$MOD/bin/autopurge_ctl.sh"
printf 'id=Clear_Rubbish\nname=AutoPurge Pro\nversion=v5.4.1\nversionCode=5410\ndescription=test\n' > "$MOD/module.prop"
: > "$MOD/engine/rules/system_paths.conf"
: > "$MOD/engine/rules/deep_paths.conf"

# Deterministic schedule helper: save_schedule must only write and then invoke it.
cat > "$MOD/bin/Timing_Settings.sh" <<'EOS'
#!/bin/sh
printf 'schedule applied by stub\n'
exit 0
EOS
chmod 755 "$MOD/bin/Timing_Settings.sh"

cat > "$MOD/engine/autopurge_scan" <<'ENG'
#!/bin/sh
printf '%s\n' "$*" >> "${STUB_CALL_LOG:-/dev/null}"
if [ "${STUB_RUNCLEAN_SLEEP:-0}" != 0 ] && printf '%s' "$*" | grep -q -- '--apply'; then
  sleep "$STUB_RUNCLEAN_SLEEP"
fi
case "$1" in
  runclean)
    if [ "${STUB_RUNCLEAN_FAIL:-0}" = 1 ]; then
      printf '%s\n' '{"ok":false,"error":"load_rules"}'
      exit 2
    fi
    if printf '%s' "$*" | grep -q -- '--apply'; then
      printf '%s\n' '{"ok":true,"dry_run":false,"categories":[{"category":"app_cache","label":"应用缓存","size":123,"count":1,"failed":0}],"total_items":1,"total_bytes":123,"freed_bytes":123,"removed":1,"removed_dirs":0,"rejected":0,"failed":0,"cache_truncated":false,"deep_truncated":false}'
    else
      printf '%s\n' '{"ok":true,"dry_run":true,"categories":[{"category":"app_cache","label":"应用缓存","size":123,"count":1,"failed":0}],"total_items":1,"total_bytes":123,"freed_bytes":123,"removed":0,"removed_dirs":0,"rejected":0,"failed":0,"cache_truncated":false,"deep_truncated":false}'
    fi
    ;;
  lists)
    if printf '%s' "$*" | grep -q -- '--apply'; then
      printf '%s\n' '{"ok":true,"dry_run":false,"items":[],"shown":0,"blocked":0,"rejected":0,"failed":0,"total_size":0,"freed_size":0,"freed_bytes":0,"removed":0,"removed_dirs":0,"categories":[]}'
    else
      printf '%s\n' '{"ok":true,"dry_run":true,"items":[],"shown":0,"blocked":0,"rejected":0,"failed":0,"total_size":0,"freed_size":0,"freed_bytes":0,"removed":0,"removed_dirs":0,"categories":[]}'
    fi
    ;;
  quarantine)
    if printf '%s' "$*" | grep -q -- '--dry-run'; then
      printf '%s\n' '{"ok":true,"dry_run":true,"purged":0,"skipped":0,"failed":0,"removed":0,"removed_dirs":0,"freed_bytes":0}'
    else
      printf '%s\n' '{"ok":true,"dry_run":false,"purged":0,"skipped":0,"failed":0,"removed":0,"removed_dirs":0,"freed_bytes":0}'
    fi
    ;;
  *) printf '%s\n' '{"ok":true}' ;;
esac
ENG
chmod 755 "$MOD/engine/autopurge_scan"

export AUTOPURGE_MODDIR="$MOD" AUTOPURGE_CONFIG_DIR="$CFG" \
  AUTOPURGE_PRIV_DIR="$T/priv" AUTOPURGE_QUARANTINE_DIR="$T/quarantine" \
  STUB_CALL_LOG="$T/calls"
CTL="$MOD/bin/autopurge_ctl.sh"
run_ctl() { /bin/sh "$CTL" "$@"; }

# 1. Configuration migration: obsolete engine_lists is removed, units and new keys normalized.
printf 'master_switch=true\nengine_lists=false\nlog_purge_size=2MB\n' > "$CFG/配置.conf"
run_ctl init >/dev/null
test -f "$CFG/名单配置/白名单.conf"
test -f "$CFG/名单配置/黑名单.conf"
test -f "$CFG/名单配置/MT.conf"
grep -q '^log_purge_size=2M$' "$CFG/配置.conf"
! grep -q '^engine_lists=' "$CFG/配置.conf"
grep -q '^quarantine_enabled=true$' "$CFG/配置.conf"
grep -q '^min_battery_percent=20$' "$CFG/配置.conf"
grep -q '^max_temp_c=42$' "$CFG/配置.conf"

# 2. Preview is read-only, config-driven, and counts the same stages as apply.
printf 'storage_root=%s\ndownload=%s\n' "$T/storage" "$T/storage/Download" > "$CFG/FilePaths.conf"
printf 'master_switch=true\nblacklist_cleaning=true\nmt_cleaning=false\napk_cleaning=true\nmodule_residue_cleaning=true\nlog_cleaning=false\nquarantine_days=3\n' > "$CFG/配置.conf"
printf 'apk-a' > "$T/storage/Download/a.apk"
printf 'xapk-b' > "$T/storage/Download/nested/b.xapk"
printf 'module-bak' > "$MOD/x.bak"
: > "$T/calls"
run_ctl run_clean > "$T/preview.json"
test -f "$T/storage/Download/a.apk"
test -f "$T/storage/Download/nested/b.xapk"
test -f "$MOD/x.bak"
! grep -q -- '--category mtlist' "$T/calls"
python3 - "$T/preview.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["ok"] is True and d["dry_run"] is True and d["status"] == "ok", d
assert d["total_items"] == 4 and d["total_bytes"] == 144, d
cats = {c["category"]: c for c in d["categories"]}
assert cats["app_cache"]["size"] == 123 and cats["apk"]["count"] == 2 and cats["module"]["count"] == 1, d
assert "安全隔离区" in " ".join(d["scope"]) or "隔离区" in " ".join(d["scope"]), d
print("preview summary passed")
PY

# 3. Apply deletes configured items, reports actual freed bytes, and writes the shared summary.
run_ctl clean manual > "$T/clean.json"
test ! -e "$T/storage/Download/a.apk"
test ! -e "$T/storage/Download/nested/b.xapk"
test ! -e "$MOD/x.bak"
python3 - "$T/clean.json" "$CFG/Cleanup_summary.json" <<'PY'
import json, sys
for p in sys.argv[1:]:
    d = json.load(open(p, encoding="utf-8"))
    assert d["ok"] is True and d["dry_run"] is False and d["status"] == "ok", d
    assert d["freed_bytes"] >= 144 and d["removed"] >= 4, d
    assert d["failed"] == 0 and d["rejected"] == 0 and d["stage_errors"] == 0, d
print("clean summary passed")
PY

# 4. A fatal engine failure exits 2 and aborts all later stages (APK and module cleanup).
printf 'abort-apk' > "$T/storage/Download/c.apk"
printf 'abort-bak' > "$MOD/y.bak"
set +e
STUB_RUNCLEAN_FAIL=1 run_ctl clean manual > "$T/fail.json" 2>/dev/null
fail_rc=$?
set -e
test "$fail_rc" -eq 2
test -f "$T/storage/Download/c.apk"
test -f "$MOD/y.bak"
python3 - "$T/fail.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["ok"] is False and d["status"] == "error" and d["dry_run"] is False, d
assert d["error"] == "load_rules" and d["stage_errors"] >= 1, d
print("fatal abort behavior passed")
PY

# 5. A symlinked whitelist is rejected (init never replaces it), never silently empty.
rm -f "$CFG/名单配置/白名单.conf"
ln -s /dev/null "$CFG/名单配置/白名单.conf"
set +e
run_ctl run_clean > "$T/no-whitelist.json" 2>/dev/null
no_white_rc=$?
set -e
test "$no_white_rc" -ne 0
python3 - "$T/no-whitelist.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["ok"] is False and d["status"] == "error", d
assert d["error"] == "whitelist_invalid", d
print("fail-closed whitelist passed")
PY
rm -f "$CFG/名单配置/白名单.conf"
printf '# restored\n' > "$CFG/名单配置/白名单.conf"

# 6. MT entry respects the switch and reports disabled without touching the engine.
run_ctl mt_list_engine > "$T/mt.json"
python3 - "$T/mt.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["ok"] is False and d["status"] == "disabled" and d["error"] == "mt_cleaning_off", d
print("MT switch passed")
PY

# 7. Schedule weekdays persist, partial updates preserve fields, invalid specs are rejected.
run_ctl save_schedule daily 8 30 20 0 1-5 6,7 > "$T/schedule.json"
python3 - "$T/schedule.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["status"] == "ok", d
print("schedule save passed")
PY
CONF="$CFG/自定义定时设置/定时设置.conf"
grep -q '^Set_Time1=8$' "$CONF"
grep -q '^Set_minute1=30$' "$CONF"
grep -q '^Set_Time2=20$' "$CONF"
grep -q '^Set_minute2=00$' "$CONF"
grep -q '^Set_weekday1=1-5$' "$CONF"
grep -q '^Set_weekday2=6,7$' "$CONF"
run_ctl save_schedule daily 9 5 > /dev/null
grep -q '^Set_Time1=9$' "$CONF"
grep -q '^Set_minute1=05$' "$CONF"
grep -q '^Set_Time2=20$' "$CONF"
grep -q '^Set_weekday1=1-5$' "$CONF"
set +e
run_ctl save_schedule daily 8 30 '' '' 8 '*' > "$T/invalid.json" 2>/dev/null
invalid_rc=$?
set -e
test "$invalid_rc" -eq 2
python3 - "$T/invalid.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d.get("error") == "invalid_weekday", d
print("invalid weekday rejected")
PY
grep -q '^Set_weekday1=1-5$' "$CONF"

# 8. Status output no longer advertises the removed engine_lists option.
run_ctl status > "$T/status.json" 2>/dev/null || true
! grep -q 'engine_lists' "$T/status.json"

# 9. A second deletion executor is rejected while the cleanup lock is held; SIGTERM releases it.
STUB_RUNCLEAN_SLEEP=5 /bin/sh "$CTL" clean_scan apply >"$T/lock-first.json" 2>&1 &
LOCK_BG_PID=$!
n=0
while [ ! -s "$CFG/.cleanup.lock/pid" ] && [ "$n" -lt 50 ]; do
    sleep 0.1
    n=$((n + 1))
done
test -s "$CFG/.cleanup.lock/pid"
test "$(cat "$CFG/.cleanup.lock/pid")" = "$LOCK_BG_PID"
test -s "$CFG/.cleanup.lock/starttime"
second="$(run_ctl clean manual </dev/null)"
case "$second" in *already_running*) ;; *) echo "lock did not reject second cleanup: $second" >&2; exit 1 ;; esac
set +e
locked_reset="$(run_ctl reset_stats </dev/null)"
locked_reset_rc=$?
set -e
test "$locked_reset_rc" -ne 0
case "$locked_reset" in *cleanup_running*) ;; *) echo "reset did not report cleanup_running: $locked_reset" >&2; exit 1 ;; esac
kill -TERM "$LOCK_BG_PID" 2>/dev/null || true
set +e
wait "$LOCK_BG_PID" 2>/dev/null
set -e
LOCK_BG_PID=""
test ! -e "$CFG/.cleanup.lock"

# 10. List sanitization keeps generic/safe rules and removes broad, protected and whitelisted rules.
cat > "$CFG/名单配置/白名单.conf" <<'EOF'
/data/media/0/Tencent/
/data/media/0/Pictures/
/data/data/com.tencent.mobileqq/
EOF
cat > "$CFG/名单配置/MT.conf" <<'EOF'
/data/media/0/.*
/data/media/0/Pictures/.*
/data/media/0/Tencent/ams/
/data/media/0/com.safe/
/data/media/0/MT2/.recycle/
EOF
cat > "$CFG/名单配置/黑名单.conf" <<'EOF'
/data/data/*/cache/*
/data/media/0/Android/data/*/cache/*
/data/data/com.tencent.mobileqq/lib/
/data/system/x
/data/media/0
/data/tombstones/*
EOF
run_ctl sanitize_rules > "$T/sanitize.json"
python3 - "$T/sanitize.json" "$CFG/名单配置/MT.conf" "$CFG/名单配置/黑名单.conf" <<'PY'
import json, sys
assert json.load(open(sys.argv[1], encoding="utf-8"))["status"] == "ok"
mt = open(sys.argv[2], encoding="utf-8").read().splitlines()
black = open(sys.argv[3], encoding="utf-8").read().splitlines()
assert "/data/media/0/com.safe/" in mt and "/data/media/0/MT2/.recycle/" in mt, mt
for bad in ("/data/media/0/.*", "/data/media/0/Pictures/.*", "/data/media/0/Tencent/ams/"):
    assert bad not in mt, (bad, mt)
assert "/data/data/*/cache/*" in black and "/data/tombstones/*" in black, black
assert "/data/media/0/Android/data/*/cache/*" in black, black
for bad in ("/data/data/com.tencent.mobileqq/lib/", "/data/system/x", "/data/media/0"):
    assert bad not in black, (bad, black)
print("list sanitization passed")
PY

# 11. Uninstall removes stale locks/state and keeps user configuration and history.
UCFG="$T/uninstall-config"
UPRIV="$T/uninstall-priv"
mkdir -p "$UCFG/名单配置" "$UCFG/.cleanup-task.lock" "$UPRIV/.cleanup.lock"
printf 'master_switch=false\napk_cleaning=true\n' > "$UCFG/配置.conf"
printf 'user-rule-keep\n' > "$UCFG/名单配置/白名单.conf"
printf 'history-keep\n' > "$UCFG/Clear.log"
printf '999999999\n' > "$UCFG/.cleanup-task.lock/pid"
printf 'running\n' > "$UCFG/Cleanup.state"
AUTOPURGE_CONFIG_DIR="$UCFG" AUTOPURGE_PRIV_DIR="$UPRIV" sh "$REPO/source/uninstall.sh"
test -f "$UCFG/配置.conf"
test -f "$UCFG/名单配置/白名单.conf"
test -f "$UCFG/Clear.log"
test ! -e "$UCFG/.cleanup-task.lock"
test ! -e "$UCFG/Cleanup.state"
test ! -e "$UPRIV/.cleanup.lock"
grep -q '^apk_cleaning=true$' "$UCFG/配置.conf"

# 12. APK cleanup stays inside the configured download tree and does not follow symlinks.
mkdir -p "$T/outside" "$T/storage/Download/nested"
printf 'top-apk' > "$T/storage/Download/top.apk"
printf 'upper-apk' > "$T/storage/Download/UPPER.APK"
printf 'nested-apk' > "$T/storage/Download/nested/inside.apk"
printf 'xapk' > "$T/storage/Download/nested/bundle.xapk"
printf 'apks' > "$T/storage/Download/nested/split.apks"
printf 'apkm' > "$T/storage/Download/nested/modular.apkm"
printf 'keep' > "$T/storage/Download/keep.txt"
printf 'outside' > "$T/outside/outside.apk"
ln -s "$T/outside" "$T/storage/Download/linked"
printf 'master_switch=true\nblacklist_cleaning=false\nmt_cleaning=false\napk_cleaning=true\nmodule_residue_cleaning=false\nlog_cleaning=false\n' > "$CFG/配置.conf"
run_ctl clean manual > "$T/apk-clean.json"
test ! -e "$T/storage/Download/top.apk"
test ! -e "$T/storage/Download/UPPER.APK"
test ! -e "$T/storage/Download/nested/inside.apk"
test ! -e "$T/storage/Download/nested/bundle.xapk"
test ! -e "$T/storage/Download/nested/split.apks"
test ! -e "$T/storage/Download/nested/modular.apkm"
test -f "$T/storage/Download/keep.txt"
test -f "$T/outside/outside.apk"

echo "shell control tests passed"
