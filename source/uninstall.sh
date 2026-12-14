#!/system/bin/sh
# AutoPurge Pro uninstall cleanup. Preserve unrelated user data.
for base in /data/adb/modules/Clear_Rubbish /data/adb/ksu/modules/Clear_Rubbish; do
  [ -d "$base/cron.d" ] || continue
  pid_file="$base/cron.pid"
  pid=""
  [ -f "$pid_file" ] && pid="$(cat "$pid_file" 2>/dev/null | tr -d ' \r\n')"
  case "$pid" in
    ''|*[!0-9]*) ;;
    *)
      if kill -0 "$pid" 2>/dev/null; then
        cmd="$(tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)"
        case "$cmd" in *crond*"$base/cron.d"*) kill "$pid" 2>/dev/null ;; esac
      fi
      ;;
  esac
done
# Stop the interval scheduler if this module started one.
for base in /data/adb/modules/Clear_Rubbish /data/adb/ksu/modules/Clear_Rubbish; do
  pid_file="$base/interval.pid"
  [ -f "$pid_file" ] || continue
  pid="$(cat "$pid_file" 2>/dev/null | tr -d ' \r\n')"
  case "$pid" in
    ''|*[!0-9]*) ;;
    *)
      if kill -0 "$pid" 2>/dev/null; then
        cmd="$(tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)"
        case "$cmd" in *interval_daemon.sh*) kill "$pid" 2>/dev/null ;; esac
      fi
      ;;
  esac
done

# Stop an in-flight WebUI/manual cleanup worker before the module files disappear.
# Keep user configuration, rules, history and statistics in shared storage untouched.
CONFIG_DIR="/data/media/0/Android/Clear/清理垃圾"
CLEAN_PID_FILE="$CONFIG_DIR/Cleanup.pid"
CLEAN_TASK_LOCK="$CONFIG_DIR/.cleanup-task.lock"
if [ -f "$CLEAN_PID_FILE" ]; then
  pid="$(cat "$CLEAN_PID_FILE" 2>/dev/null | tr -d ' \\r\\n')"
  case "$pid" in
    ''|*[!0-9]*) ;;
    *)
      if kill -0 "$pid" 2>/dev/null && [ -r "/proc/$pid/cmdline" ]; then
        cmd="$(tr '\\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)"
        case "$cmd" in
          *"/bin/autopurge_ctl.sh __cleanup_worker"*)
            kill "$pid" 2>/dev/null
            n=0
            while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 5 ]; do
              sleep 1
              n=$((n + 1))
            done
            if kill -0 "$pid" 2>/dev/null; then
              cmd="$(tr '\\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)"
              case "$cmd" in *"/bin/autopurge_ctl.sh __cleanup_worker"*) kill -9 "$pid" 2>/dev/null ;; esac
            fi
            ;;
        esac
      fi
      ;;
  esac
fi

# Remove only orphaned task bookkeeping; never remove user data or logs.
owner="$(cat "$CLEAN_TASK_LOCK/pid" 2>/dev/null | tr -d ' \\r\\n')"
case "$owner" in
  ''|*[!0-9]*) ;;
  *)
    alive=false
    if kill -0 "$owner" 2>/dev/null && [ -r "/proc/$owner/cmdline" ]; then
      cmd="$(tr '\\000' ' ' < "/proc/$owner/cmdline" 2>/dev/null)"
      case "$cmd" in *"/bin/autopurge_ctl.sh __cleanup_worker"*) alive=true ;; esac
    fi
    if [ "$alive" = "false" ]; then
      rm -f "$CLEAN_TASK_LOCK/pid" "$CLEAN_TASK_LOCK/starttime"
      rmdir "$CLEAN_TASK_LOCK" 2>/dev/null
      rm -f "$CLEAN_PID_FILE" "$CONFIG_DIR/Cleanup.state"
    fi
    ;;
esac

# Stop only this module's own resident workers; retain user rules, logs and statistics.
for base in /data/adb/modules/Clear_Rubbish /data/adb/ksu/modules/Clear_Rubbish; do
  pkill -f "$base/bin/MainControl" 2>/dev/null
  pkill -f "$base/bin/SmartClear" 2>/dev/null
  pkill -f "$base/bin/LogClear" 2>/dev/null
done
