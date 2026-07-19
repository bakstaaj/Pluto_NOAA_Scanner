#!/usr/bin/env bash
# Tests the one transition no prior script has exercised: a FULL /radio/stop
# (not just /radio/audio/stop) followed by a retune. The app's Stop button
# calls both /radio/audio/stop AND /radio/stop; every debug script so far
# only ever called /radio/audio/stop between retunes. Fully stopping the
# radio (likely dropping ensm_mode out of an active RX state) and then
# bringing it back up via /radio/profile/apply is a bigger hardware
# transition than just restarting the audio session - and the user
# specifically reported the symptom persists "even when using the stop
# button," which lines up with this being the untested path.
#
# Usage:
#   ./debug/radio_stop_retune_test.sh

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

gain_regs() {
  curl -s "$BASE/system/health" | python3 -c "
import json, sys
d = json.load(sys.stdin)
iio = d.get('iio', {})
print('ensm_mode=%s gain_mode_ch0=%s hwgain_ch0=%s rx_lo=%s' % (
    iio.get('ensm_mode'), iio.get('rx_gain_control_mode_ch0'), iio.get('rx_hardwaregain_db_ch0'), iio.get('rx_lo_hz')))
" 2>/dev/null
}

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

tune_and_start() {
  local freq="$1"
  curl -s -X POST "$BASE/radio/profile/apply" \
    -H "Content-Type: application/json" \
    -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$freq,\"gain_control_mode\":\"manual\",\"gain_db\":$GAIN_DB,\"sample_rate_hz\":$SAMPLE_RATE_HZ}" >/dev/null
  curl -s -X POST "$BASE/radio/audio/start" \
    -H "Content-Type: application/json" \
    -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$freq,\"simulate\":false,\"squelch_db\":-90,\"gain_db\":$GAIN_DB,\"gain_control_mode\":\"manual\"}" >/dev/null
  sleep 1
}

hr "0. Clean slate + tune to FREQ_A (normal audio/stop only, like every prior successful test)"
curl -s -X POST "$BASE/radio/audio/stop" >/dev/null
tune_and_start "$FREQ_A"
echo "-- hw state: $(gain_regs)"
curl -s "$BASE/radio/audio/live.pcm" --max-time 3 -o "$WORKDIR/before_stop.pcm"
analyze "$WORKDIR/before_stop.pcm" "before_radio_stop"

hr "1. Full /radio/audio/stop AND /radio/stop - exactly what the app's Stop button does"
curl -s -X POST "$BASE/radio/audio/stop" >/dev/null
echo "-- hw state right after audio/stop: $(gain_regs)"
curl -s -X POST "$BASE/radio/stop" >/dev/null
echo "-- hw state right after radio/stop: $(gain_regs)"
sleep 1

hr "2. Now retune to FREQ_B and start again, coming back from a FULL radio stop"
tune_and_start "$FREQ_B"
echo "-- hw state after re-apply+start: $(gain_regs)"
curl -s "$BASE/radio/audio/live.pcm" --max-time 3 -o "$WORKDIR/after_radio_stop.pcm"
analyze "$WORKDIR/after_radio_stop.pcm" "after_full_radio_stop_retune"

hr "3. dmesg tail (look for AD9361/gain/SPI errors right around the radio/stop -> retune transition)"
curl -s "$BASE/system/logs?source=dmesg&lines=25" | python3 -m json.tool 2>/dev/null || cat

hr "4. Cleanup"
curl -s -X POST "$BASE/radio/audio/stop" >/dev/null
curl -s -X POST "$BASE/radio/stop" >/dev/null

cat << 'EOF'

How to read this:
- before_radio_stop: should be clean real signal (matches every prior test).
- after_full_radio_stop_retune: THE critical line. If this comes back
  silent (0% nonzero) specifically after a full /radio/stop (not just
  /radio/audio/stop) even though the identical retune sequence has been
  clean every other time we tested it, that isolates the exact trigger:
  fully stopping the radio and restarting it is a different, riskier
  hardware transition than just cycling the audio session - and matches
  the user's report that even the Stop button doesn't help without a full
  power cycle.
- Compare ensm_mode/hwgain_ch0/rx_lo across all three hw state snapshots -
  look for anything that fails to return to a normal receive-capable state
  after radio/stop.
EOF
