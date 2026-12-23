#!/bin/sh
# Runs every 5 minutes (launchd). Sends one ntfy message when a problem starts and one when it clears.
set -u
HC_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"; . "$HC_ROOT/lib/common.sh"
state="$HC_STATE/alerts"
mkdir -p "$state"
# Release notices were alerts/immich-<tag> before module manifests; update.sh now writes release-photos-<tag>.
# Renamed here (every 5 minutes) so status does not list them as active alerts and the notice is not sent again.
for f in "$state"/immich-v*; do [ -e "$f" ] && mv "$f" "$state/release-photos-${f##*/immich-}"; done

# check NAME ACTIVE(0|1) TITLE MESSAGE
check() {
  if [ "$2" = 1 ]; then
    [ -e "$state/$1" ] || { notify "$3" "$4" warning && touch "$state/$1"; }
  elif [ -e "$state/$1" ]; then
    notify "Resolved: $3" "Back to normal." white_check_mark && rm -f "$state/$1"
  fi
}
# Prints 1 only if the problem was also seen on the previous run, so restarts and updates don't alert.
twice() {
  if [ "$2" = 1 ]; then
    [ -e "$state/.$1" ] && echo 1 || { touch "$state/.$1"; echo 0; }
  else
    rm -f "$state/.$1"; echo 0
  fi
}
http_down() { curl -fsS -m 10 "$1" >/dev/null 2>&1 && echo 0 || echo 1; }

disk="$(df -P /System/Volumes/Data | awk 'NR==2 {gsub("%", "", $5); print $5}')"
check disk "$([ "$disk" -gt "$DISK_ALERT_PCT" ] && echo 1 || echo 0)" "Disk ${disk}% full" "Data volume is above ${DISK_ALERT_PCT}%."

if has_battery; then
  batt="$(pmset -g batt)"
  pct="$(echo "$batt" | grep -Eo '[0-9]+%' | head -1)"
  echo "$batt" | grep -q "'Battery Power'" && onbatt=1 || onbatt=0
  check on-battery "$onbatt" "On battery ($pct)" "Charger disconnected or power cut. Clean shutdown at ${BATTERY_SHUTDOWN_PCT}%."
  cond="$(system_profiler SPPowerDataType | awk -F': ' '/Condition/ {print $2; exit}')"
  check battery-condition "$([ "$cond" != Normal ] && echo 1 || echo 0)" "Battery condition: $cond" "macOS reports the battery needs service."
fi

# Services of enabled modules with MOD_ALERT=yes (health URL from MOD_STATUS).
for m in $(modules_with MOD_ALERT); do
  read -r name url path <<EOT
$(module_field "$m" MOD_STATUS)
EOT
  check "$name-down" "$(twice "$name-down" "$(http_down "$url${path:-}")")" "$(module_field "$m" MOD_TITLE) is down" \
    "Health check failed twice, 5 min apart."
done
if uses_docker; then
  bad="$(docker ps -a --format '{{.Names}} ({{.Status}})' 2>/dev/null || echo 'docker not responding')"
  bad="$(echo "$bad" | grep -E 'Exited|Restarting|unhealthy|Dead|not responding' | tr '\n' ' ')"
  check containers "$(twice containers "$([ -n "$bad" ] && echo 1 || echo 0)")" "Container problem" "$bad"
fi

# Search sites paused by Prowlarr, Radarr or Sonarr after failures (often an internet outage): re-test them so
# downloads resume, and search for what was requested meanwhile. Alert only after an hour (a site is gone).
# If the script itself fails, its error goes to alerts.log and the paused alert stays as it was.
if has_module downloads; then
  idx="$(PROWLARR_API_KEY="${PROWLARR_API_KEY:-}" RADARR_API_KEY="${RADARR_API_KEY:-}" SONARR_API_KEY="${SONARR_API_KEY:-}" \
    STATE_DIR="$state" python3 "$HC_ROOT/modules/downloads/indexer-recovery.py")" && idx_failed=0 || idx_failed=1
  check indexers-check "$(twice indexers-check "$idx_failed")" "Search site check failed" "Paused search sites are not re-tested. See $HC_LOGS/alerts.log."
  case "$idx" in recovered:*)
    notify "Search sites back" "They were paused after failures (often an internet outage); re-tested, and a search for missing items started: $(echo "${idx#recovered: }" | cut -d';' -f1)" arrows_counterclockwise ;;
  esac
  case "$idx" in *paused:*) p=1 ;; *) p=0 ;; esac
  [ "$idx_failed" = 1 ] ||
    check indexers-paused "$p" "Search sites paused" "Paused for over an hour and still failing tests: ${idx#*paused: }"
fi

# VPN port forwarding on but no forwarded port: downloads are slow and seeding barely works. Gluetun writes the
# port to this file (VPN_PORT_FORWARDING_STATUS_FILE, set in docker-compose.vpn.yml). An unhealthy Gluetun
# container is reported by the container check above.
if has_module downloads && [ "$DOWNLOADS_NETWORK" = vpn ] && [ -n "${VPN_SERVICE_PROVIDER:-}" ]; then
  case "${VPN_PORT_FORWARDING:-off}" in
    on|yes|true)
      port="$(docker exec gluetun cat /tmp/gluetun/forwarded_port 2>/dev/null | grep -Eo '[0-9]+' | head -1)"
      check vpn-port "$(twice vpn-port "$([ "${port:-0}" -gt 0 ] && echo 0 || echo 1)")" "No VPN forwarded port" \
        "VPN_PORT_FORWARDING is on but Gluetun has no forwarded port. Check: docker logs gluetun" ;;
  esac
fi

if has_module backup; then
  last="$(cat "$HC_STATE/backup-ok" 2>/dev/null || echo 0)"
  check backup-stale "$([ $(( $(date +%s) - last )) -gt 129600 ] && echo 1 || echo 0)" "No backup for 36 hours" "Check $HC_LOGS/backup.log or run homecider backup now."
fi

# Mac panel on the dashboard (status.json), refreshed with every alerts run.
if has_module dashboard; then sh "$HC_ROOT/modules/dashboard/status.sh"; fi

# macOS update waiting (checked at most once a day; the check is slow).
stamp="$state/.update-checked"
if [ -z "$(find "$stamp" -mtime -1 2>/dev/null)" ]; then
  touch "$stamp"
  softwareupdate -l 2>&1 | grep -q '^\* Label' && upd=1 || upd=0
  check macos-update "$upd" "macOS update waiting" "Install it when someone can unlock the Mac in person (FileVault)."
fi
