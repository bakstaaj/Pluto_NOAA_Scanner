#!/usr/bin/env bash
# Deploy the NOAA Weather Radio app to the Pluto, served by a dedicated
# lighttpd instance that ONLY listens on port 8060. It serves the static app
# and reverse-proxies the API route prefixes (/system, /radio, /capture) to
# the resident radio API on loopback (127.0.0.1:8081) - a local call the
# lighttpd process makes on the device itself. This script and the lighttpd
# config it installs never touch port 80, /www, or anything else the
# firmware dashboard/API test pages depend on.
#
# Run this from the repo root, or from anywhere with PLUTO_NOAA_ROOT set to
# the path containing web/ and deploy/.
#
# Usage:
#   ./deploy/deploy.sh                 # deploy + start
#   ./deploy/deploy.sh --check-only     # just run the pre-flight checks
#   ./deploy/deploy.sh --no-start       # upload everything but don't (re)start
#   PLUTO_HOST=192.168.2.1 PLUTO_USER=root ./deploy/deploy.sh
#
# Requires: ssh, scp -O (BusyBox dropbear on the Pluto needs the old SCP
# protocol). You'll be prompted for the password ("analog" by default) on
# each ssh/scp call unless you've set up a key or have sshpass installed
# and export PLUTO_PASS.
#
# To stop retyping the password on every run, use:
#   ./deploy/setup-pluto-auth.sh
# It offers SSH key install (recommended - no password ever again) or a
# locally-cached password (outside this repo, permission-locked to 600),
# which this script auto-loads below if present.

set -euo pipefail

PLUTO_HOST="${PLUTO_HOST:-192.168.2.1}"
PLUTO_USER="${PLUTO_USER:-root}"
PLUTO_PORT="${PLUTO_PORT:-8060}"

# Auto-load a cached password if ./deploy/setup-pluto-auth.sh (option 2) was
# run previously. Lives outside the repo (in $HOME), permission-locked to
# 600, never committed - see that script for details. If you used option 1
# there (an installed SSH key) instead, this file won't exist and won't be
# needed - ssh/scp will just work passwordlessly on their own.
PLUTO_AUTH_CRED_FILE="$HOME/.config/pluto-noaa/deploy.env"
if [ -z "${PLUTO_PASS:-}" ] && [ -f "$PLUTO_AUTH_CRED_FILE" ]; then
  # shellcheck disable=SC1090
  source "$PLUTO_AUTH_CRED_FILE"
fi

PLUTO_NOAA_ROOT="${PLUTO_NOAA_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
WEB_DIR="$PLUTO_NOAA_ROOT/web"
DEPLOY_DIR="$PLUTO_NOAA_ROOT/deploy"
REMOTE_DOCROOT="/www-noaa"
REMOTE_CONF="/etc/lighttpd-noaa.conf"
REMOTE_INIT="/etc/init.d/S81lighttpd-noaa"

CHECK_ONLY=0
NO_START=0
for arg in "$@"; do
  case "$arg" in
    --check-only) CHECK_ONLY=1 ;;
    --no-start) NO_START=1 ;;
    *) echo "Unknown argument: $arg" >&2; exit 1 ;;
  esac
done

# Wrap ssh/scp so PLUTO_PASS (if set and sshpass is installed) is used
# automatically; otherwise fall back to interactive password prompts.
ssh_cmd() {
  if [ -n "${PLUTO_PASS:-}" ] && command -v sshpass >/dev/null 2>&1; then
    sshpass -p "$PLUTO_PASS" ssh -o StrictHostKeyChecking=accept-new "$PLUTO_USER@$PLUTO_HOST" "$@"
  else
    ssh -o StrictHostKeyChecking=accept-new "$PLUTO_USER@$PLUTO_HOST" "$@"
  fi
}
scp_cmd() {
  if [ -n "${PLUTO_PASS:-}" ] && command -v sshpass >/dev/null 2>&1; then
    sshpass -p "$PLUTO_PASS" scp -O -o StrictHostKeyChecking=accept-new "$@"
  else
    scp -O -o StrictHostKeyChecking=accept-new "$@"
  fi
}

echo "== NOAA Radio deploy -> $PLUTO_USER@$PLUTO_HOST (app port $PLUTO_PORT) =="

for f in "$WEB_DIR/index.html" "$WEB_DIR/app.css" "$WEB_DIR/app.js" \
         "$DEPLOY_DIR/lighttpd-noaa.conf" "$DEPLOY_DIR/S81lighttpd-noaa"; do
  [ -f "$f" ] || { echo "Missing required file: $f" >&2; exit 1; }
done

echo "-- Pre-flight: checking $PLUTO_HOST is reachable"
ssh_cmd "true" || { echo "Could not SSH to $PLUTO_USER@$PLUTO_HOST" >&2; exit 1; }

if [ "$CHECK_ONLY" -eq 0 ]; then
  echo "-- Pre-flight: stopping our own prior instance on :$PLUTO_PORT, if any"
  # A real deployment must free the app's port before replacing its files.
  # Check-only mode deliberately skips this block and does not change remote
  # service state.
  ssh_cmd "[ -x $REMOTE_INIT ] && $REMOTE_INIT stop 2>/dev/null; true"
else
  echo "-- Pre-flight: check-only mode leaves the existing service untouched"
fi

echo "-- Pre-flight: checking port $PLUTO_PORT is free (this is the only port we bind)"
PORT_CHECK=$(ssh_cmd "netstat -tln 2>/dev/null || true")
if echo "$PORT_CHECK" | grep -q ":$PLUTO_PORT "; then
  if [ "$CHECK_ONLY" -eq 1 ] &&
     ssh_cmd "pid=\$(cat /var/run/lighttpd-noaa.pid 2>/dev/null || true); [ -n \"\$pid\" ] && [ -r /proc/\$pid/cmdline ] && tr '\000' ' ' < /proc/\$pid/cmdline | grep -q '$REMOTE_CONF'"; then
    echo "   :$PLUTO_PORT is owned by the existing NOAA app (left running)"
  else
    echo "WARNING: something is still listening on :$PLUTO_PORT on the Pluto" >&2
    echo "and it could not be confirmed as this app's existing service." >&2
    echo "$PORT_CHECK" | grep ":$PLUTO_PORT " >&2
    echo "Pick a different PLUTO_PORT or investigate before continuing." >&2
    exit 1
  fi
fi
if ! echo "$PORT_CHECK" | grep -q ":8081 "; then
  echo "WARNING: didn't see anything listening on 127.0.0.1:8081 (the radio API" >&2
  echo "backend this app proxies to). The app will deploy fine but API calls" >&2
  echo "will fail until that backend is running. This deploy does not start" >&2
  echo "it - that's a separate firmware-side service." >&2
fi

echo "-- Pre-flight: checking resident radio API health"
API_HEALTH=$(ssh_cmd "wget -q -O - 'http://127.0.0.1:8081/system/health' 2>/dev/null" || true)
if ! echo "$API_HEALTH" | grep -q '"ok"[[:space:]]*:[[:space:]]*true'; then
  echo "Resident radio API did not return healthy JSON from /system/health:" >&2
  echo "${API_HEALTH:-<empty response>}" | head -c 500 >&2
  echo >&2
  exit 1
fi
echo "   resident API OK"

echo "-- Pre-flight: checking lighttpd is installed"
LIGHTTPD_VERSION=$(ssh_cmd "lighttpd -v 2>&1 | head -1" || true)
if [ -z "$LIGHTTPD_VERSION" ]; then
  echo "lighttpd not found on the device (checked 'lighttpd -v'). It needs to be" >&2
  echo "part of the firmware/rootfs before this deploy can work - it can't be" >&2
  echo "installed by this script alone." >&2
  exit 1
fi
echo "   found: $LIGHTTPD_VERSION"
# NOTE: lighttpd-noaa.conf deliberately avoids $HTTP["url"] =~ "regex"
# conditionals - the on-device lighttpd build has no PCRE support, and that
# syntax fails to parse at all without it ("as you compiled without pcre
# support"). The proxy block uses plain array-key prefix matching instead,
# which needs no PCRE and works regardless of lighttpd version/build flags.

if [ "$CHECK_ONLY" -eq 1 ]; then
  echo "-- Check-only mode, stopping here. Looks good to deploy."
  exit 0
fi

echo "-- Creating $REMOTE_DOCROOT (leaves /www untouched)"
ssh_cmd "mkdir -p $REMOTE_DOCROOT"

echo "-- Uploading app files"
scp_cmd "$WEB_DIR/index.html" "$WEB_DIR/app.css" "$WEB_DIR/app.js" \
  "$PLUTO_USER@$PLUTO_HOST:$REMOTE_DOCROOT/"

echo "-- Uploading lighttpd config and init script"
scp_cmd "$DEPLOY_DIR/lighttpd-noaa.conf" "$PLUTO_USER@$PLUTO_HOST:$REMOTE_CONF"
scp_cmd "$DEPLOY_DIR/S81lighttpd-noaa" "$PLUTO_USER@$PLUTO_HOST:$REMOTE_INIT"
ssh_cmd "chmod +x $REMOTE_INIT"

echo "-- Validating lighttpd config"
if ! ssh_cmd "lighttpd -tt -f $REMOTE_CONF"; then
  echo "Config test failed. Fix $REMOTE_CONF on the device (or edit" >&2
  echo "deploy/lighttpd-noaa.conf locally and re-run) before starting." >&2
  exit 1
fi
echo "   config OK"

if [ "$NO_START" -eq 1 ]; then
  echo "-- --no-start given, leaving the service as-is. Start manually with:"
  echo "     ssh $PLUTO_USER@$PLUTO_HOST $REMOTE_INIT restart"
  exit 0
fi

echo "-- Starting/restarting lighttpd-noaa"
ssh_cmd "$REMOTE_INIT restart"
sleep 1

echo "-- Health check: confirming lighttpd-noaa serves the static app on :$PLUTO_PORT"
if ssh_cmd "wget -q -O - 'http://127.0.0.1:$PLUTO_PORT/index.html' 2>/dev/null | grep -qi '<title>'"; then
  echo "   static app OK on :$PLUTO_PORT"
else
  echo
  echo "Service started but :$PLUTO_PORT didn't return the expected page -" >&2
  echo "check $REMOTE_INIT status and the lighttpd error log:" >&2
  echo "  ssh $PLUTO_USER@$PLUTO_HOST 'cat /var/log/lighttpd-noaa-error.log'" >&2
  exit 1
fi

echo "-- Health check: confirming the /system proxy reaches the API backend"
if ssh_cmd "wget -q -O - 'http://127.0.0.1:$PLUTO_PORT/system/health' 2>/dev/null | head -c 200"; then
  echo
  echo "   proxy to 127.0.0.1:8081 OK"
  echo
  echo "-- Deployed. Open: http://$PLUTO_HOST:$PLUTO_PORT/"
else
  echo
  echo "Static app is up, but the proxy through to 127.0.0.1:8081 didn't return" >&2
  echo "the expected response. Check the radio API backend is running on the" >&2
  echo "device (this deploy doesn't start it), and check the proxy block in" >&2
  echo "$REMOTE_CONF - a lighttpd version mismatch is the most likely cause" >&2
  echo "(see the version note above)." >&2
  exit 1
fi
