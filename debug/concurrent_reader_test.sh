#!/usr/bin/env bash
# Tests whether the backend tolerates TWO overlapping readers on live.wav
# at once - something a real browser can easily do (Range probe requests,
# connection reuse/prefetch) but that debug/retune_regression_test.sh never
# exercises, since it always does one strictly sequential read per tune.
# If a single retune-regression pass is clean (proven already) but this
# script corrupts the signal path, concurrent readers - not retuning
# itself - are the trigger, and that would explain why the symptom only
# shows up through the actual browser, never through sequential curl calls.
#
# Usage:
#   ./debug/concurrent_reader_test.sh

set -uo pipefail

BASE="http://${PLUTO_HOST:-192.168.2.1}:${PLUTO_PORT:-8060}"
PROFILE="NOAA_NFM"
GAIN_DB="${GAIN_DB:-60}"
SAMPLE_RATE_HZ="${SAMPLE_RATE_HZ:-2400000}"
FREQ_HZ="${FREQ_HZ:-162550000}"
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

hr "0. Clean slate + tune + start"
curl -s -X POST "$BASE/radio/audio/stop" >/dev/null
curl -s -X POST "$BASE/radio/profile/apply" \
  -H "Content-Type: application/json" \
  -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$FREQ_HZ,\"gain_control_mode\":\"manual\",\"gain_db\":$GAIN_DB,\"sample_rate_hz\":$SAMPLE_RATE_HZ}" >/dev/null
curl -s -X POST "$BASE/radio/audio/start" \
  -H "Content-Type: application/json" \
  -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$FREQ_HZ,\"simulate\":false,\"squelch_db\":-90,\"gain_db\":$GAIN_DB,\"gain_control_mode\":\"manual\"}" >/dev/null
sleep 1

hr "1. Baseline single-reader capture (control - should be clean, matches retune_regression_test.sh)"
curl -s "$BASE/radio/audio/live.wav" --max-time 3 -o "$WORKDIR/baseline.wav"
analyze "$WORKDIR/baseline.wav" "baseline"

hr "2. Launching TWO overlapping readers on live.wav at once"
curl -s "$BASE/radio/audio/live.wav" --max-time 4 -o "$WORKDIR/reader_a.wav" &
PID_A=$!
sleep 0.3
curl -s "$BASE/radio/audio/live.wav" --max-time 4 -o "$WORKDIR/reader_b.wav" &
PID_B=$!
wait "$PID_A" "$PID_B" 2>/dev/null

echo "-- status immediately after both overlapping reads finished:"
curl -s "$BASE/radio/audio/status" | python3 -c "
import json, sys
d = json.load(sys.stdin).get('audio', {})
print('state=%s phase=%s last_error=%s iio_refills=%s pcm_bytes=%s' % (
    d.get('state'), d.get('phase'), d.get('last_error'), d.get('iio_refills'), d.get('pcm_bytes')))
" 2>/dev/null

analyze "$WORKDIR/reader_a.wav" "reader_a"
analyze "$WORKDIR/reader_b.wav" "reader_b"

hr "3. Post-concurrency single-reader capture (does a clean read still work right after?)"
curl -s "$BASE/radio/audio/live.wav" --max-time 3 -o "$WORKDIR/after.wav"
analyze "$WORKDIR/after.wav" "after_concurrency"

hr "4. Cleanup"
curl -s -X POST "$BASE/radio/audio/stop" >/dev/null

cat << 'EOF'

How to read this:
- baseline: should be real audio (matches every prior single-reader test).
- reader_a / reader_b: if either comes back all-zero/truncated while the
  other is fine, or if BOTH degrade compared to baseline, that's evidence
  the backend can't cleanly serve two simultaneous live.wav readers.
- after_concurrency: this is the critical one. If this ALSO comes back
  silent (0% nonzero) even though baseline worked and no retune happened at
  all, that proves concurrent readers alone - not retuning - are what
  wedges the backend into a state that persists until a power cycle. If
  after_concurrency is still clean, concurrency isn't the trigger and we
  need to look elsewhere (e.g. exact browser request headers/Range usage).
EOF
