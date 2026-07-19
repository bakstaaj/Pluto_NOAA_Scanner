#!/usr/bin/env bash
# Stop and remove the NOAA Weather Radio lighttpd instance from the Pluto.
# Only touches what deploy.sh installed (/www-noaa, /etc/lighttpd-noaa.conf,
# /etc/init.d/S81lighttpd-noaa) - never touches the firmware's own :80
# BusyBox httpd or /www.
#
# Usage:
#   ./deploy/undeploy.sh              # stop service + remove files
#   ./deploy/undeploy.sh --stop-only   # stop service, leave files in place

set -euo pipefail

PLUTO_HOST="${PLUTO_HOST:-192.168.2.1}"
PLUTO_USER="${PLUTO_USER:-root}"
REMOTE_DOCROOT="/www-noaa"
REMOTE_CONF="/etc/lighttpd-noaa.conf"
REMOTE_INIT="/etc/init.d/S81lighttpd-noaa"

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

echo "== NOAA Radio undeploy -> $PLUTO_USER@$PLUTO_HOST =="

echo "-- Stopping lighttpd-noaa (if running)"
ssh_cmd "[ -x $REMOTE_INIT ] && $REMOTE_INIT stop || echo 'init script not present, skipping'"

if [ "$STOP_ONLY" -eq 1 ]; then
  echo "-- --stop-only given, leaving files in place."
  exit 0
fi

echo "-- Removing installed files (leaves /www and port 80 untouched)"
ssh_cmd "rm -rf $REMOTE_DOCROOT $REMOTE_CONF $REMOTE_INIT"
ssh_cmd "rm -f /var/run/lighttpd-noaa.pid /var/log/lighttpd-noaa-error.log /var/log/lighttpd-noaa-breakage.log"

echo "-- Done. Firmware's :80 BusyBox httpd was never touched."
