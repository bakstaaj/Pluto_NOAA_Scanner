#!/bin/sh
# Install a staged Pluto NOAA Scanner bundle into persistent JFFS2 storage.
# This script runs on the Pluto. The source bundle must contain www/, etc/,
# bin/, and this installer.

set -eu

SOURCE_DIR="${1:-$(cd "$(dirname "$0")" && pwd)}"
APP_ROOT=/mnt/jffs2/pluto-noaa-scanner
APP_WWW=$APP_ROOT/www
APP_ETC=$APP_ROOT/etc
APP_BIN=$APP_ROOT/bin
START_SCRIPT=$APP_BIN/S81lighttpd-noaa
AUTORUN=/mnt/jffs2/autorun.sh
MEDIA_INSTALL=/media/pluto-noaa-scanner/install/current
RUNTIME_DIR=/tmp/pluto-noaa-scanner
START_AFTER_INSTALL="${START_AFTER_INSTALL:-1}"

BEGIN_MARKER="# BEGIN pluto-noaa-scanner (managed)"
END_MARKER="# END pluto-noaa-scanner (managed)"

fail() {
  echo "install-pluto-noaa: $*" >&2
  exit 1
}

for required in \
  "$SOURCE_DIR/www/index.html" \
  "$SOURCE_DIR/www/app.css" \
  "$SOURCE_DIR/www/app.js" \
  "$SOURCE_DIR/etc/lighttpd-noaa.conf" \
  "$SOURCE_DIR/bin/S81lighttpd-noaa"; do
  [ -f "$required" ] || fail "missing bundle file: $required"
done

grep -q ' /mnt/jffs2 ' /proc/mounts || fail "/mnt/jffs2 is not mounted"
[ -x /usr/sbin/lighttpd ] || fail "/usr/sbin/lighttpd is not installed"

if [ -x "$START_SCRIPT" ]; then
  "$START_SCRIPT" stop || true
fi
if [ -x /etc/init.d/S81lighttpd-noaa ]; then
  /etc/init.d/S81lighttpd-noaa stop || true
fi

mkdir -p "$APP_WWW" "$APP_ETC" "$APP_BIN"
cp -f "$SOURCE_DIR/www/index.html" "$APP_WWW/index.html"
cp -f "$SOURCE_DIR/www/app.css" "$APP_WWW/app.css"
cp -f "$SOURCE_DIR/www/app.js" "$APP_WWW/app.js"
cp -f "$SOURCE_DIR/etc/lighttpd-noaa.conf" "$APP_ETC/lighttpd-noaa.conf"
cp -f "$SOURCE_DIR/bin/S81lighttpd-noaa" "$START_SCRIPT"
chmod 0755 "$START_SCRIPT"
chmod 0755 "$APP_ROOT" "$APP_WWW" "$APP_ETC" "$APP_BIN"
chmod 0644 "$APP_WWW/index.html" "$APP_WWW/app.css" "$APP_WWW/app.js" \
  "$APP_ETC/lighttpd-noaa.conf"

# Preserve any existing user autorun content and replace only our marked block.
autorun_tmp=/tmp/pluto-noaa-autorun.$$
if [ -f "$AUTORUN" ]; then
  sed "/^$BEGIN_MARKER$/,/^$END_MARKER$/d" "$AUTORUN" > "$autorun_tmp"
else
  : > "$autorun_tmp"
fi
cat >> "$autorun_tmp" <<'EOF'
# BEGIN pluto-noaa-scanner (managed)
if [ -x /mnt/jffs2/pluto-noaa-scanner/bin/S81lighttpd-noaa ]; then
  /mnt/jffs2/pluto-noaa-scanner/bin/S81lighttpd-noaa start
fi
# END pluto-noaa-scanner (managed)
EOF
cp -f "$autorun_tmp" "$AUTORUN"
rm -f "$autorun_tmp"
chmod 0755 "$AUTORUN"

mkdir -p "$RUNTIME_DIR/uploads"
/usr/sbin/lighttpd -tt -f "$APP_ETC/lighttpd-noaa.conf"

# Keep a recovery/install bundle on SD when /media is available. Runtime never
# depends on this copy; it is safe for the SD card to be absent at boot.
if grep -q ' /media ' /proc/mounts; then
  mkdir -p "$MEDIA_INSTALL/www" "$MEDIA_INSTALL/etc" "$MEDIA_INSTALL/bin"
  cp -f "$APP_WWW/index.html" "$MEDIA_INSTALL/www/index.html"
  cp -f "$APP_WWW/app.css" "$MEDIA_INSTALL/www/app.css"
  cp -f "$APP_WWW/app.js" "$MEDIA_INSTALL/www/app.js"
  cp -f "$APP_ETC/lighttpd-noaa.conf" "$MEDIA_INSTALL/etc/lighttpd-noaa.conf"
  cp -f "$START_SCRIPT" "$MEDIA_INSTALL/bin/S81lighttpd-noaa"
  cp -f "$SOURCE_DIR/install-pluto-noaa.sh" "$MEDIA_INSTALL/install-pluto-noaa.sh"
  chmod 0555 "$MEDIA_INSTALL/install-pluto-noaa.sh" "$MEDIA_INSTALL/bin/S81lighttpd-noaa"
  chmod 0755 "$MEDIA_INSTALL" "$MEDIA_INSTALL/www" "$MEDIA_INSTALL/etc" "$MEDIA_INSTALL/bin"
  chmod 0444 "$MEDIA_INSTALL/www/index.html" "$MEDIA_INSTALL/www/app.css" \
    "$MEDIA_INSTALL/www/app.js" "$MEDIA_INSTALL/etc/lighttpd-noaa.conf"
  echo "Recovery bundle stored at $MEDIA_INSTALL"
else
  echo "SD card not mounted at /media; skipped optional recovery bundle"
fi

if [ "$START_AFTER_INSTALL" = "1" ]; then
  "$START_SCRIPT" start
else
  echo "Installed without starting (START_AFTER_INSTALL=$START_AFTER_INSTALL)"
fi

echo "Persistent NOAA Scanner installed at $APP_ROOT"
