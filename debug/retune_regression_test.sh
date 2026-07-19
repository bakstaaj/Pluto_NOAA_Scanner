#!/usr/bin/env bash
# Reproduces "audio works once, then goes silent on the very next
# retune, and only a power cycle fixes it" - purely via curl, bypassing
# the app and browser entirely. If this script shows real audio on the
# FIRST tune and pure silence on the SECOND tune (same session, no power
# cycle in between), that proves the corruption is triggered by a second
# /radio/profile/apply + /radio/audio/start cycle at the firmware/AD9361
# level, not by anything the app is doing - even a clean
# /radio/audio/stop between them isn't enough to prevent it.
#
# Usage:
#   ./debug/retune_regression_test.sh
#   FREQ_A=162550000 FREQ_B=162400000 ./debug/retune_regression_test.sh

set -uo pipefail

BASE="http://${PLUTO_HOST:-192.168.2.1}:${PLUTO_PORT:-8060}"
PROFILE="NOAA_NFM"
GAIN_DB="${GAIN_DB:-60}"
SAMPLE_RATE_HZ="${SAMPLE_RATE_HZ:-2400000}"
FREQ_A="${FREQ_A:-162550000}"
FREQ_B="${FREQ_B:-162400000}"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

hr() { printf '\n=== %s ===\n' "$1"; }
pp() { python3 -m json.tool 2>/dev/null || cat; }

gain_regs() {
  curl -s "$BASE/system/health" | python3 -c "
import json, sys
d = json.load(sys.stdin)
iio = d.get('iio', {})
print('ensm_mode=%s gain_mode_ch0=%s gain_mode_ch1=%s hwgain_ch0=%s hwgain_ch1=%s rx_lo=%s' % (
    iio.get('ensm_mode'), iio.get('rx_gain_control_mode_ch0'), iio.get('rx_gain_control_mode_ch1'),
    iio.get('rx_hardwaregain_db_ch0'), iio.get('rx_hardwaregain_db_ch1'), iio.get('rx_lo_hz')))
" 2>/dev/null
}

tune_play_capture() {
  local freq="$1" tag="$2"
  hr "Tune to $freq Hz ($tag)"
  curl -s -X POST "$BASE/radio/audio/stop" >/dev/null
  sleep 1
  echo "-- pre-apply hw state: $(gain_regs)"
  curl -s -X POST "$BASE/radio/profile/apply" \
    -H "Content-Type: application/json" \
    -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$freq,\"gain_control_mode\":\"manual\",\"gain_db\":$GAIN_DB,\"sample_rate_hz\":$SAMPLE_RATE_HZ}" >/dev/null
  echo "-- post-apply hw state: $(gain_regs)"
  curl -s -X POST "$BASE/radio/audio/start" \
    -H "Content-Type: application/json" \
    -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$freq,\"simulate\":false,\"squelch_db\":-90,\"gain_db\":$GAIN_DB,\"gain_control_mode\":\"manual\"}" >/dev/null
  sleep 1
  curl -s "$BASE/radio/audio/live.pcm" --max-time 5 -o "$WORKDIR/$tag.pcm"
  echo "-- post-start hw state: $(gain_regs)"
  echo "-- captured: $(ls -la "$WORKDIR/$tag.pcm" 2>/dev/null | awk '{print $5}') bytes"
  # Pass the path as argv[1] rather than interpolating it into the -c
  # string - on MSYS2/Windows, curl.exe understands the MSYS-style /tmp
  # path (MSYS rewrites recognizable path arguments before exec), but a
  # native python.exe does NOT get that same rewrite when the path is
  # embedded inside a larger script string instead of passed as a bare
  # argv element. Matches the pattern pcm_debug.sh already uses successfully.
  python3 - "$WORKDIR/$tag.pcm" "$tag" << 'PYEOF'
import struct, sys
path = sys.argv[1]
tag = sys.argv[2]
with open(path, "rb") as f:
    raw = f.read()
count = len(raw) // 2
if count == 0:
    print(f"VERDICT ({tag}): 0 bytes captured - nothing to analyze")
else:
    samples = struct.unpack(f"<{count}h", raw[:count * 2])
    nz = sum(1 for s in samples if s != 0)
    peak = max(abs(s) for s in samples)
    print(f"VERDICT ({tag}): samples={count} nonzero={nz} ({100 * nz / count:.1f}%) peak={peak}/32767")
PYEOF
}

hr "0. Baseline dmesg tail (before any tuning below)"
curl -s "$BASE/system/logs?source=dmesg&lines=15" 2>/dev/null | pp || echo "(logs endpoint shape may differ - check manually if this errors)"

tune_play_capture "$FREQ_A" "first_tune"
tune_play_capture "$FREQ_B" "second_tune"

hr "Final dmesg tail (look for new 'Invalid gain' / 'Unable to write gain tbl idx reg' lines appearing between the two tunes above)"
curl -s "$BASE/system/logs?source=dmesg&lines=25" 2>/dev/null | pp || echo "(logs endpoint shape may differ - check manually if this errors)"

curl -s -X POST "$BASE/radio/audio/stop" >/dev/null

cat << 'EOF'

How to read this:
- If first_tune shows real audio (nonzero% high, peak >> 0) and second_tune
  shows 0% nonzero / peak=0 with NO power cycle in between, that's a clean,
  app-independent repro: a second retune-and-restart cycle is what breaks
  the RX chain, not anything the browser/app does differently.
- Compare the "pre-apply" / "post-apply" / "post-start" hw state lines
  between the two tunes - look specifically for hwgain_ch0/ch1 diverging
  from the requested 60.0 dB, or ensm_mode changing to something unexpected
  (should stay a receive-capable mode, not idle/alert if truly still tuned).
- Check the dmesg diff for a fresh "Invalid gain 80" or "Unable to write
  gain tbl idx reg" line appearing between the two tune_play_capture calls -
  if the SAME gain_db=60 is used both times yet the error reappears, that
  points at the driver/firmware's retune path itself writing something
  invalid internally, not at any value coming from the app.
EOF
