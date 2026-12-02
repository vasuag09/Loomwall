#!/usr/bin/env bash
# Lock-screen soak monitor. Samples the Aerials wallpaper extension every
# INTERVAL seconds: its PID (a new PID = it restarted or crashed), memory, and
# any new crash reports for wallpaper processes. Usage:
#   scripts/soak-monitor.sh [hours] [interval_seconds] [logfile]
hours=${1:-12}; interval=${2:-15}
log=${3:-$HOME/Library/Logs/loomwall-soak.log}
end=$(( $(date +%s) + hours * 3600 ))
reports="$HOME/Library/Logs/DiagnosticReports"
start_reports=$(ls "$reports" 2>/dev/null | grep -ci wallpaper)
echo "# soak start $(date '+%F %T'), ${hours}h, every ${interval}s, wallpaper crash reports at start: $start_reports" >> "$log"
echo "# time pid rss_kb restarts new_crash_reports" >> "$log"
last_pid=""; restarts=0
while [ "$(date +%s)" -lt "$end" ]; do
  pid=$(pgrep -x WallpaperAerialsExtension | head -1)
  rss=$( [ -n "$pid" ] && ps -o rss= -p "$pid" | tr -d ' ' || echo 0)
  if [ -n "$last_pid" ] && [ -n "$pid" ] && [ "$pid" != "$last_pid" ]; then restarts=$((restarts+1)); fi
  [ -n "$pid" ] && last_pid=$pid
  crashes=$(( $(ls "$reports" 2>/dev/null | grep -ci wallpaper) - start_reports ))
  echo "$(date '+%F %T') ${pid:-none} ${rss:-0} $restarts $crashes" >> "$log"
  sleep "$interval"
done
echo "# soak end $(date '+%F %T')" >> "$log"
