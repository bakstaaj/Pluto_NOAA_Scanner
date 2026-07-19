#!/usr/bin/env bash
# Every single-transition theory has been tested and ruled out clean:
# retuning alone, concurrent readers, a stale reader held during a retune,
# aggressive /system/health polling during retunes, and a full /radio/stop
# + retune cycle. All produced real signal every time. The one thing none
# of those short scripts (5-10 cycles over ~30s) replicate is what the real
# app actually does: reconnect to live.wav roughly every 3 seconds,
# continuously, for MINUTES at a time, while also polling /radio/audio/status
# and /system/health the whole time. If this is a slow resource leak (fds,
# buffers, some internal counter) rather than a single bad transition, it
# would only show up after dozens of cycles - which this script runs
# continuously for several minutes to try to catch.
#
# Usage:
#   ./debug/endurance_reconnect_test.sh
#   DURATION_SECONDS=600 ./debug/endurance_reconnect_test.sh

set -uo pipefail

BASE="http://${PLUTO_HOST:-192.168.2.1}:${PLUTO_PORT:-8060}"
PROFILE="NOAA_NFM"
GAIN_DB="${GAIN_DB:-60}"
SAMPLE_RATE_HZ="${SAMPLE_RATE_HZ:-2400000}"
FREQS=(162550000 162400000 162425000 162450000 162475000 162500000 162525000)
DURATION_SECONDS="${DURATION_SECONDS:-300}"
RECONNECT_INTERVAL="${RECONNECT_INTERVAL:-3}"
RETUNE_EVERY_N_CYCLES="${RETUNE_EVERY_N_CYCLES:-6}"  # ~every 18s at default interval
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

hr() { printf '\n=== %s ===\n' "$1"; }

# Parses the file as an actual WAV (via Python's wave module, matching
# check_wav_content.py) instead of treating the raw bytes as PCM samples -
# the first ~44 header bytes were previously being read as if they were
# audio samples, which is wrong (the earlier version of this script analyzed
# live.wav's raw bytes directly, header included).
analyze_wav() {
  python3 - "$1" << 'PYEOF'
import struct, sys, wave
path = sys.argv[1]
try:
    with wave.open(path, "rb") as w:
        fr = w.getframerate()
        nframes = w.getnframes()
        raw = w.readframes(nframes)
except FileNotFoundError:
    print("n/a (file not found)")
    sys.exit(0)
except Exception as e:
    print(f"n/a (failed to parse as WAV: {e})")
    sys.exit(0)
count = len(raw) // 2
if count == 0:
    print("0 samples in data chunk")
else:
    samples = struct.unpack(f"<{count}h", raw[:count * 2])
    nz = 100 * sum(1 for s in samples if s != 0) / count
    peak = max(abs(s) for s in samples)
    print(f"{count} samples ({count/fr:.2f}s), {nz:.1f}% nonzero, peak={peak}")
PYEOF
}

retune() {
  local freq="$1"
  curl -s -X POST "$BASE/radio/audio/stop" >/dev/null
  curl -s -X POST "$BASE/radio/profile/apply" \
    -H "Content-Type: application/json" \
    -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$freq,\"gain_control_mode\":\"manual\",\"gain_db\":$GAIN_DB,\"sample_rate_hz\":$SAMPLE_RATE_HZ}" >/dev/null
  curl -s -X POST "$BASE/radio/audio/start" \
    -H "Content-Type: application/json" \
    -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$freq,\"simulate\":false,\"squelch_db\":-90,\"gain_db\":$GAIN_DB,\"gain_control_mode\":\"manual\"}" >/dev/null
  sleep 1
}

hr "0. Clean slate + tune + start"
retune "${FREQS[0]}"
CURRENT_FREQ_IDX=0

hr "1. Reconnecting to live.wav every ${RECONNECT_INTERVAL}s for ${DURATION_SECONDS}s, retuning every $RETUNE_EVERY_N_CYCLES cycles, watching for the first sign of degradation"
START=$(date +%s)
CYCLE=0
FIRST_BAD_CYCLE=""
while true; do
  NOW=$(date +%s)
  ELAPSED=$((NOW - START))
  [ "$ELAPSED" -ge "$DURATION_SECONDS" ] && break
  CYCLE=$((CYCLE + 1))

  if [ $((CYCLE % RETUNE_EVERY_N_CYCLES)) -eq 0 ]; then
    CURRENT_FREQ_IDX=$(((CURRENT_FREQ_IDX + 1) % ${#FREQS[@]}))
    new_freq="${FREQS[$CURRENT_FREQ_IDX]}"
    echo "-- retuning to $new_freq Hz at cycle $CYCLE"
    retune "$new_freq"
  fi

  curl -s "$BASE/radio/audio/live.wav" --max-time "$RECONNECT_INTERVAL" -o "$WORKDIR/cycle.wav" 2>/dev/null
  result=$(analyze_wav "$WORKDIR/cycle.wav")
  status=$(curl -s "$BASE/system/health" -o /dev/null -w "%{http_code}")

  echo "t=${ELAPSED}s cycle=${CYCLE} freq=${FREQS[$CURRENT_FREQ_IDX]}: $result (health_http=$status)"

  if [[ "$result" == "0 samples"* ]] || [[ "$result" == *"0.0% nonzero"* ]] || [[ "$result" == "n/a"* ]]; then
    if [ -z "$FIRST_BAD_CYCLE" ]; then
      FIRST_BAD_CYCLE="$CYCLE (t=${ELAPSED}s)"
      echo "  ^^ FIRST DEGRADED CYCLE - capturing hw state + dmesg right now"
      curl -s "$BASE/system/health" | python3 -c "
import json, sys
d = json.load(sys.stdin)
iio = d.get('iio', {})
audio = d.get('radio', {}).get('audio', {})
print('  iio: ensm_mode=%s gain_mode_ch0=%s hwgain_ch0=%s rx_lo=%s' % (
    iio.get('ensm_mode'), iio.get('rx_gain_control_mode_ch0'), iio.get('rx_hardwaregain_db_ch0'), iio.get('rx_lo_hz')))
print('  audio: state=%s phase=%s last_error=%s restart_count=%s' % (
    audio.get('state'), audio.get('phase'), audio.get('last_error'), audio.get('restart_count')))
" 2>/dev/null
      curl -s "$BASE/system/logs?source=dmesg&lines=10" | python3 -c "
import json, sys
d = json.load(sys.stdin)
for line in d.get('logs', {}).get('lines', []):
    print('  dmesg:', line)
" 2>/dev/null
    fi
  fi
done

hr "2. Summary"
if [ -n "$FIRST_BAD_CYCLE" ]; then
  echo "First degraded cycle: $FIRST_BAD_CYCLE out of $CYCLE total cycles over ${DURATION_SECONDS}s."
  echo "This is a reproducible endurance-based failure - something accumulates"
  echo "over repeated reconnect cycles rather than failing on any single transition."
else
  echo "No degradation detected across $CYCLE cycles over ${DURATION_SECONDS}s."
  echo "If the real app still breaks within this timeframe, the trigger must be"
  echo "something this script still isn't replicating (e.g. exact browser"
  echo "request headers/timing, a specific channel sequence, or an interaction"
  echo "with the dashboard's own /radio/audio/status polling loop specifically,"
  echo "which this script does not run - only /system/health)."
fi

curl -s -X POST "$BASE/radio/audio/stop" >/dev/null
