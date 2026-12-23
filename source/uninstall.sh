#!/system/bin/sh
# AutoPurge Pro uninstall cleanup. Preserve shared user configuration and history.
CONFIG_DIR="${AUTOPURGE_CONFIG_DIR:-/data/media/0/Android/Clear/清理垃圾}"

stop_pid_if_owned() {
  # $1=pid file $2=expected command-line fragment
  local pid cmd n
  [ -f "$1" ] || return 0
  pid="$(cat "$1" 2>/dev/null | tr -d ' \r\n')"
  case "$pid" in ''|*[!0-9]*) return 0 ;; esac
  kill -0 "$pid" 2>/dev/null || return 0
  [ -r "/proc/$pid/cmdline" ] || return 0
  cmd="$(tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)"
  case "$cmd" in *"$2"*) ;; *) return 0 ;; esac
  kill "$pid" 2>/dev/null
  n=0
  while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 5 ]; do
    sleep 1
    n=$((n + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    cmd="$(tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)"
    case "$cmd" in *"$2"*) kill -9 "$pid" 2>/dev/null ;; esac
  fi
}

for base in /data/adb/modules/Clear_Rubbish /data/adb/ksu/modules/Clear_Rubbish; do
  # Use the daemon's own stop routine first; it also cleans its verified PID file.
  if [ -f "$base/bin/interval_daemon.sh" ]; then
    /system/bin/sh "$base/bin/interval_daemon.sh" stop >/dev/null 2>&1
  fi
  stop_pid_if_owned "$base/cron.pid" "$base/cron.d"
  if [ -f "$base/bin/auto_trigger.sh" ]; then
    /system/bin/sh "$base/bin/auto_trigger.sh" stop >/dev/null 2>&1
  fi
  rm -f "$base/auto_trigger.starttime" "$base/auto_trigger.starttime.tmp"
  rm -f "$base/cron.starttime" "$base/cron.starttime.tmp"
  # Legacy resident workers are module-owned; only signal matching command lines.
  for name in MainControl SmartClear LogClear; do
    for proc in /proc/[0-9]*; do
      [ -r "$proc/cmdline" ] || continue
      pid="$(echo "$proc" | sed 's#^.*/##')"
      cmd="$(tr '\000' ' ' < "$proc/cmdline" 2>/dev/null)"
      case "$cmd" in *"$base/bin/$name"*) kill "$pid" 2>/dev/null ;; esac
    done
  done
done

# Stop an in-flight WebUI/manual cleanup worker before module files disappear.
stop_pid_if_owned "$CONFIG_DIR/Cleanup.pid" "/bin/autopurge_ctl.sh __cleanup_worker"

# Remove task bookkeeping only when its recorded owner is no longer that worker.
task_lock="$CONFIG_DIR/.cleanup-task.lock"
owner="$(cat "$task_lock/pid" 2>/dev/null | tr -d ' \r\n')"
case "$owner" in
  ''|*[!0-9]*) ;;
  *)
    alive=false
    if kill -0 "$owner" 2>/dev/null && [ -r "/proc/$owner/cmdline" ]; then
      cmd="$(tr '\000' ' ' < "/proc/$owner/cmdline" 2>/dev/null)"
      case "$cmd" in *"/bin/autopurge_ctl.sh __cleanup_worker"*) alive=true ;; esac
    fi
    if [ "$alive" = "false" ]; then
      rm -f "$task_lock/pid" "$task_lock/starttime"
      rmdir "$task_lock" 2>/dev/null
      rm -f "$CONFIG_DIR/Cleanup.pid" "$CONFIG_DIR/Cleanup.state"
    fi
    ;;
esac

# Deliberately retain 配置.conf, rule lists, timing settings, logs and statistics.
