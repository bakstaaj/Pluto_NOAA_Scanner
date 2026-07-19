#!/usr/bin/env bash
# Tests whether background /system/health polling - which the real app does
# continuously every few seconds, including WHILE a /radio/profile/apply
# retune is in flight (confirmed in a real browser network log) - is what
# corrupts the signal path. Every prior debug script ran strictly
# sequentially with no concurrent /system/health polling and NEVER
# reproduced the "goes silent after a retune, only a power cycle fixes it"
# bug. This is the one realistic condition we haven't tested: a busy health
# poller hitting the AD9361 (via /system/health, which reads iio attributes
# over SPI) at the same moment /radio/profile/apply writes to the same SPI
# bus (gain, LO frequency, sample rate).
#
# Usage:
#   ./debug/health_poll_race_test.sh
#   RETUNES=5 ./debug/health_poll_race_test.sh

set -uo pipefail

BASE="http://${PLUTO_HOST:-192.168.2.1}:${PLUTO_PORT:-8060}"
PROFILE="NOAA_NFM"
GAIN_DB="${GAIN_DB:-60}"
SAMPLE_RATE_HZ="${SAMPLE_RATE_HZ:-2400000}"
FREQS=(162550000 162400000 162425000 162450000 162475000)
RETUNES="${RETUNES:-5}"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"; kill "${POLL_PID:-0}" 2>/dev/null' EXIT

hr() { printf '\n=== %s ===\n' "$1"; }

analyze() {
  python3 - "$1" "$2" << 'PYEOF'
import struct, sys
path, tag = sys.argv[1], sys.argv[2]
try:
    with open(path, "rb") as f:
        raw = f.read()
except FileNotFoundError:
    print(f"VERDICT ({tag}): file not found")
    sys.exit(0)
count = len(raw) // 2
if count == 0:
    print(f"VERDICT ({tag}): 0 bytes captured")
else:
    samples = struct.unpack(f"<{count}h", raw[:count * 2])
    nz = sum(1 for s in samples if s != 0)
    peak = max(abs(s) for s in samples)
    print(f"VERDICT ({tag}): samples={count} nonzero={nz} ({100 * nz / count:.1f}%) peak={peak}/32767")
PYEOF
}

hr "0. Clean slate"
curl -s -X POST "$BASE/radio/audio/stop" >/dev/null

hr "1. Starting a tight background /system/health poller (fires as fast as it can, no delay)"
(
  while true; do
    curl -s "$BASE/system/health" -o /dev/null
  done
) &
POLL_PID=$!
echo "poller pid=$POLL_PID"

hr "2. Baseline check BEFORE any retune (poller already hammering /system/health)"
curl -s -X POST "$BASE/radio/profile/apply" \
  -H "Content-Type: application/json" \
  -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":${FREQS[0]},\"gain_control_mode\":\"manual\",\"gain_db\":$GAIN_DB,\"sample_rate_hz\":$SAMPLE_RATE_HZ}" >/dev/null
curl -s -X POST "$BASE/radio/audio/start" \
  -H "Content-Type: application/json" \
  -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":${FREQS[0]},\"simulate\":false,\"squelch_db\":-90,\"gain_db\":$GAIN_DB,\"gain_control_mode\":\"manual\"}" >/dev/null
sleep 1
curl -s "$BASE/radio/audio/live.pcm" --max-time 3 -o "$WORKDIR/tune0.pcm"
analyze "$WORKDIR/tune0.pcm" "tune_0_baseline"

hr "3. Repeated retunes WHILE the health poller keeps hammering in the background ($RETUNES retunes)"
for i in $(seq 1 "$RETUNES"); do
  freq="${FREQS[$((i % ${#FREQS[@]}))]}"
  echo "-- retune $i -> $freq Hz"
  curl -s -X POST "$BASE/radio/audio/stop" >/dev/null
  curl -s -X POST "$BASE/radio/profile/apply" \
    -H "Content-Type: application/json" \
    -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$freq,\"gain_control_mode\":\"manual\",\"gain_db\":$GAIN_DB,\"sample_rate_hz\":$SAMPLE_RATE_HZ}" >/dev/null
  curl -s -X POST "$BASE/radio/audio/start" \
    -H "Content-Type: application/json" \
    -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$freq,\"simulate\":false,\"squelch_db\":-90,\"gain_db\":$GAIN_DB,\"gain_control_mode\":\"manual\"}" >/dev/null
  sleep 1
  curl -s "$BASE/radio/audio/live.pcm" --max-time 3 -o "$WORKDIR/tune$i.pcm"
  analyze "$WORKDIR/tune$i.pcm" "tune_${i}_freq_${freq}"
done

hr "4. Stopping the background poller"
kill "$POLL_PID" 2>/dev/null
wait "$POLL_PID" 2>/dev/null

hr "5. dmesg tail (look for 'Invalid gain' / 'Unable to write gain tbl idx reg' / any new SPI errors)"
curl -s "$BASE/system/logs?source=dmesg&lines=30" | python3 -m json.tool 2>/dev/null || cat

hr "6. Cleanup"
curl -s -X POST "$BASE/radio/audio/stop" >/dev/null

cat << 'EOF'

How to read this:
- tune_0_baseline: should be clean (real signal) since this matches every
  prior successful test, just with a health poller now running alongside.
- tune_1 through tune_N: if these STAY clean through all N retunes despite
  the aggressive health polling, that rules out the SPI-bus-contention
  theory - the real app's poll interval (every few seconds) is much
  gentler than this test's back-to-back hammering, so if even this doesn't
  break it, something else is going on.
- If ANY tune_N comes back silent (0% nonzero) while the poller was running
  and tune_0 was clean, that's a strong, reproducible repro: concurrent
  /system/health reads during a retune corrupt the RX chain. Check dmesg
  right after for a fresh SPI/gain-table error at the same moment.
EOF
