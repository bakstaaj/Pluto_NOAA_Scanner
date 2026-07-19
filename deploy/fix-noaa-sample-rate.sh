#!/usr/bin/env bash
# Installs a persistent NOAA_NFM profile override with a working RX sample
# rate, working around a firmware-side bug/gap:
#
#   - The stock NOAA_NFM profile (baked into the read-only /etc/pluto-radio
#     firmware image) defines sample_rate_hz: 1000000.
#   - That is below this hardware's real AD9361 clock-tree floor. The
#     firmware team confirmed the real minimum is 2.4 MSPS (the contract
#     doc's documented 520 kSPS floor does not hold on this board).
#   - Every /radio/profile/apply with that profile fails silently deep in
#     the kernel: in_voltage_sampling_frequency write returns
#     "[Errno 22] Invalid argument", dmesg logs
#     "ad9361_calculate_rf_clock_chain: ADC clock below limit", but the API
#     response still reports {"ok": true}. Live audio then runs with an
#     unconfigured/invalid RX chain and produces a permanently empty PCM
#     stream - total silence with no error surfaced anywhere in
#     /system/health or /radio/audio/status.
#   - POST /radio/profile/apply does NOT accept a per-request sample_rate_hz
#     override - per firmware-api-contract.md its request schema is only
#     {profile, frequency_hz, gain_db, gain_control_mode}. Confirmed on this
#     device: sending sample_rate_hz in the POST body is silently ignored -
#     the writes[] array in the response still echoes back the profile's
#     own default (1000000), not the value the app sent.
#
# The only real fix in this firmware generation is a device-side profile
# override. Per firmware-api-contract.md, profiles are loaded from:
#   /mnt/jffs2/pluto-radio/profiles   (persistent, wins over the next one)
#   /etc/pluto-radio/profiles         (read-only firmware image)
#
# This script uploads deploy/profiles/NOAA_NFM.json (identical to the
# device's real NOAA_NFM profile, captured from its own
# /radio/profile/apply and /system/health responses, except
# sample_rate_hz raised from 1000000 to 2400000) into the persistent
# /mnt/jffs2 location, which then wins on every future profile lookup - no
# firmware reflash needed, and survives reboots since jffs2 is persistent
# flash.
#
# Usage:
#   ./deploy/fix-noaa-sample-rate.sh
#   PLUTO_HOST=192.168.2.1 ./deploy/fix-noaa-sample-rate.sh
#
# Requires: ssh, scp -O.

set -euo pipefail

PLUTO_HOST="${PLUTO_HOST:-192.168.2.1}"
PLUTO_USER="${PLUTO_USER:-root}"
PLUTO_PORT="${PLUTO_PORT:-8060}"
PLUTO_NOAA_ROOT="${PLUTO_NOAA_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PROFILE_FILE="$PLUTO_NOAA_ROOT/deploy/profiles/NOAA_NFM.json"
REMOTE_DIR="/mnt/jffs2/pluto-radio/profiles"
REMOTE_FILE="$REMOTE_DIR/NOAA_NFM.json"

[ -f "$PROFILE_FILE" ] || { echo "Missing $PROFILE_FILE" >&2; exit 1; }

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

echo "== Installing NOAA_NFM sample-rate-fixed profile override on $PLUTO_USER@$PLUTO_HOST =="

echo "-- Creating $REMOTE_DIR (persistent jffs2 profile override dir)"
ssh_cmd "mkdir -p $REMOTE_DIR"

echo "-- Uploading corrected profile"
scp_cmd "$PROFILE_FILE" "$PLUTO_USER@$PLUTO_HOST:$REMOTE_FILE"

echo "-- Verifying content on device"
ssh_cmd "cat $REMOTE_FILE"

echo
echo "-- Applying NOAA_NFM to confirm the fix took effect (watch for"
echo "   in_voltage_sampling_frequency: status ok, value 2400000, no EINVAL)"
echo "   (run from this machine through the :$PLUTO_PORT proxy - curl isn't"
echo "   installed on the device itself)"
curl -s -X POST "http://$PLUTO_HOST:$PLUTO_PORT/radio/profile/apply" \
  -H "Content-Type: application/json" \
  -d '{"profile":"NOAA_NFM","frequency_hz":162550000}' | python3 -m json.tool 2>/dev/null || true

echo
echo "Done. If the writes[] array above shows in_voltage_sampling_frequency"
echo "with status:ok and value:2400000 (not an error), the fix is live -"
echo "re-run debug/pcm_debug.sh or try live audio in the app."
echo
echo "If it still shows the old 1000000/EINVAL, the profile lookup order may"
echo "differ from the docs on this firmware build, or the API process may"
echo "cache profiles at startup - try restarting the radio API service:"
echo "  ssh $PLUTO_USER@$PLUTO_HOST '/etc/init.d/S70pluto-radio-api restart'"
