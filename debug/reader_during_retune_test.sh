#!/usr/bin/env bash
# Tests the one race not yet covered: a reader still attached to live.wav
# from the OLD session at the exact moment a retune (stop -> profile/apply
# -> start) happens underneath it. This is the realistic browser scenario -
# app.js now calls audioPlayer.pause()/clears src before retuning, but that
# doesn't guarantee the browser's underlying TCP connection to the old
# live.wav stream is actually closed before the next API calls fire. Both
# retuning alone (retune_regression_test.sh) and concurrent same-session
# readers alone (concurrent_reader_test.sh) have already been proven clean -
# this is the remaining combination: an old reader still attached WHILE we
# retune to a new frequency.
#
# Usage:
#   ./debug/reader_during_retune_test.sh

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

hr "0. Clean slate + tune to FREQ_A + start"
curl -s -X POST "$BASE/radio/audio/stop" >/dev/null
curl -s -X POST "$BASE/radio/profile/apply" \
  -H "Content-Type: application/json" \
  -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$FREQ_A,\"gain_control_mode\":\"manual\",\"gain_db\":$GAIN_DB,\"sample_rate_hz\":$SAMPLE_RATE_HZ}" >/dev/null
curl -s -X POST "$BASE/radio/audio/start" \
  -H "Content-Type: application/json" \
  -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$FREQ_A,\"simulate\":false,\"squelch_db\":-90,\"gain_db\":$GAIN_DB,\"gain_control_mode\":\"manual\"}" >/dev/null
sleep 1

hr "1. Baseline single read on FREQ_A (control)"
curl -s "$BASE/radio/audio/live.wav" --max-time 3 -o "$WORKDIR/baseline.wav"
analyze "$WORKDIR/baseline.wav" "baseline_freqA"

hr "2. Starting a LONG-LIVED reader on FREQ_A's live.wav (8s) in the background"
curl -s "$BASE/radio/audio/live.wav" --max-time 8 -o "$WORKDIR/stale_reader.wav" &
STALE_PID=$!

echo "-- waiting 1s so the stale reader is definitely attached and mid-stream"
sleep 1

hr "3. WHILE that reader is still attached, retune to FREQ_B (stop -> apply -> start)"
echo "-- (the stale reader above is intentionally still running right now)"
curl -s -X POST "$BASE/radio/audio/stop" >/dev/null
curl -s -X POST "$BASE/radio/profile/apply" \
  -H "Content-Type: application/json" \
  -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$FREQ_B,\"gain_control_mode\":\"manual\",\"gain_db\":$GAIN_DB,\"sample_rate_hz\":$SAMPLE_RATE_HZ}" >/dev/null
curl -s -X POST "$BASE/radio/audio/start" \
  -H "Content-Type: application/json" \
  -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$FREQ_B,\"simulate\":false,\"squelch_db\":-90,\"gain_db\":$GAIN_DB,\"gain_control_mode\":\"manual\"}" >/dev/null

wait "$STALE_PID" 2>/dev/null
echo "-- stale reader (attached to old FREQ_A session) finished/was cut off:"
analyze "$WORKDIR/stale_reader.wav" "stale_reader_from_freqA"

hr "4. Post-retune single read on FREQ_B (the critical check)"
sleep 1
curl -s "$BASE/radio/audio/live.wav" --max-time 3 -o "$WORKDIR/after_retune.wav"
analyze "$WORKDIR/after_retune.wav" "after_retune_freqB"

echo "-- status right now:"
curl -s "$BASE/radio/audio/status" | python3 -c "
import json, sys
d = json.load(sys.stdin).get('audio', {})
print('state=%s phase=%s last_error=%s iio_refills=%s pcm_bytes=%s' % (
    d.get('state'), d.get('phase'), d.get('last_error'), d.get('iio_refills'), d.get('pcm_bytes')))
" 2>/dev/null

hr "5. dmesg tail (check for AD9361/gain errors around the retune above)"
curl -s "$BASE/system/logs?source=dmesg&lines=15" | python3 -m json.tool 2>/dev/null || cat

hr "6. Cleanup"
curl -s -X POST "$BASE/radio/audio/stop" >/dev/null

cat << 'EOF'

How to read this:
- baseline_freqA: should be clean (matches every prior test).
- stale_reader_from_freqA: expected to be cut off/short since we retuned
  out from under it - not itself a problem.
- after_retune_freqB: THE critical line. If this comes back silent (0%
  nonzero) after retuning WHILE an old reader was still attached, but the
  same retune sequence was clean with no lingering reader
  (retune_regression_test.sh), that isolates the exact trigger: a reader
  still attached to the OLD session at retune time. That's a firmware-side
  fix (reject/drain old readers before retuning) OR an app-side fix (make
  sure the browser connection is ACTUALLY closed - not just paused - before
  calling stop/apply/start, e.g. via AbortController on the fetch).
EOF
