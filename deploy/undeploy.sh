#!/usr/bin/env bash
# Stop and remove only the persistent NOAA Scanner installation.

set -euo pipefail

PLUTO_HOST="${PLUTO_HOST:-192.168.2.1}"
PLUTO_USER="${PLUTO_USER:-root}"
APP_ROOT="/mnt/jffs2/pluto-noaa-scanner"
RUNTIME_DIR="/tmp/pluto-noaa-scanner"
MEDIA_ROOT="/media/pluto-noaa-scanner"
AUTORUN="/mnt/jffs2/autorun.sh"
START_SCRIPT="$APP_ROOT/bin/S81lighttpd-noaa"
LEGACY_DOCROOT="/www-noaa"
LEGACY_CONF="/etc/lighttpd-noaa.conf"
LEGACY_INIT="/etc/init.d/S81lighttpd-noaa"

STOP_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --stop-only) STOP_ONLY=1 ;;
    *) echo "Unknown argument: $arg" >&2; exit 1 ;;
  esac
done

ssh_cmd() {
  if [ -n "${PLUTO_PASS:-}" ] && command -v sshpass >/dev/null 2>&1; then
    sshpass -p "$PLUTO_PASS" ssh -o StrictHostKeyChecking=accept-new "$PLUTO_USER@$PLUTO_HOST" "$@"
  else
    ssh -o StrictHostKeyChecking=accept-new "$PLUTO_USER@$PLUTO_HOST" "$@"
  fi
}

echo "== NOAA Scanner undeploy -> $PLUTO_USER@$PLUTO_HOST =="
echo "-- Stopping NOAA Scanner (if running)"
ssh_cmd "[ -x $START_SCRIPT ] && $START_SCRIPT stop 2>/dev/null; [ -x $LEGACY_INIT ] && $LEGACY_INIT stop 2>/dev/null; true"

if [ "$STOP_ONLY" -eq 1 ]; then
  echo "-- --stop-only given, leaving persistent files and autorun in place."
  exit 0
fi

echo "-- Removing this app's autorun block"
ssh_cmd "if [ -f $AUTORUN ]; then sed '/^# BEGIN pluto-noaa-scanner (managed)$/,/^# END pluto-noaa-scanner (managed)$/d' $AUTORUN > /tmp/pluto-noaa-autorun-remove; cp /tmp/pluto-noaa-autorun-remove $AUTORUN; rm -f /tmp/pluto-noaa-autorun-remove; chmod 0755 $AUTORUN; fi"

echo "-- Removing exact app-owned paths"
ssh_cmd "rm -rf $APP_ROOT $RUNTIME_DIR; if grep -q ' /media ' /proc/mounts; then rm -rf $MEDIA_ROOT; fi; rm -rf $LEGACY_DOCROOT; rm -f $LEGACY_CONF $LEGACY_INIT /var/run/lighttpd-noaa.pid /var/log/lighttpd-noaa-error.log /var/log/lighttpd-noaa-breakage.log"

echo "-- Done. Firmware /www, port 80, and unrelated autorun content were untouched."
