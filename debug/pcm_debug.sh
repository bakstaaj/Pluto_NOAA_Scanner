#!/usr/bin/env bash
# Deep diagnostic for "audio session reports running/streaming but nothing
# is audible" on live RF (simulate=false), after already confirming:
#   - antenna is connected
#   - Simulate mode plays a real tone (so the app/proxy/browser pipeline is
#     proven to work end to end)
#
# This talks to the device through the same :8060 proxy the app uses (so it
# exercises the exact same path), and only ever uses the NOAA_NFM profile -
# it does not touch or apply any other profile. It's read-only except for
# the tune/audio-start/stop calls needed to run the tests, and it stops
# audio when finished.
#
# Usage:
#   ./debug/pcm_debug.sh
#   NOAA_FREQ_HZ=162400000 GAIN_DB=70 ./debug/pcm_debug.sh
#   PLUTO_HOST=192.168.2.1 PLUTO_PORT=8060 ./debug/pcm_debug.sh
#
# Requires: curl, python3 (used for JSON pretty-printing and PCM analysis -
# no extra packages needed, just the stdlib).

set -uo pipefail  # deliberately not -e: keep going through failed steps and report them

BASE="http://${PLUTO_HOST:-192.168.2.1}:${PLUTO_PORT:-8060}"
NOAA_FREQ_HZ="${NOAA_FREQ_HZ:-162550000}"   # WX7 by default - override if you know your strongest channel
GAIN_DB="${GAIN_DB:-60}"                    # manual RX gain to force during this test
# The NOAA_NFM profile's built-in default (1,000,000 Hz) is below this
# hardware's real AD9361 clock floor - firmware team confirmed 2.4 MSPS is
# the actual minimum. Below that, in_voltage_sampling_frequency fails with
# EINVAL and dmesg logs "ADC clock below limit", silently, while
# /radio/profile/apply still reports ok:true overall.
#
# CONFIRMED ON-DEVICE: sending sample_rate_hz in the /radio/profile/apply
# POST body does NOT work - the writes[] array in the response still shows
# the profile's own baked-in value (1000000), not this override. Per
# firmware-api-contract.md, that endpoint's request schema is only
# {profile, frequency_hz, gain_db, gain_control_mode} - there is no
# per-request sample rate override in this API generation. It's still sent
# below for visibility/future-proofing, but the actual fix is
# ./deploy/fix-noaa-sample-rate.sh, which installs a corrected NOAA_NFM
# profile JSON directly on the device (persistent /mnt/jffs2 override).
# Run that first if step 3 below still shows an EINVAL/1000000 write.
SAMPLE_RATE_HZ="${SAMPLE_RATE_HZ:-2400000}"
PROFILE="NOAA_NFM"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

hr() { printf '\n=== %s ===\n' "$1"; }

pp() {
  # Pretty-print JSON from stdin if python3 is available, else pass through raw.
  if command -v python3 >/dev/null 2>&1; then
    python3 -m json.tool 2>/dev/null || cat
  else
    cat
  fi
}

hr "0. Target"
echo "BASE=$BASE  PROFILE=$PROFILE  NOAA_FREQ_HZ=$NOAA_FREQ_HZ  GAIN_DB=$GAIN_DB"

hr "1. System health"
curl -s "$BASE/system/health" | pp

hr "2. Radio status (hardware presence, actual RX LO, gain)"
curl -s "$BASE/radio/status" | pp

hr "3. Applying NOAA_NFM at ${NOAA_FREQ_HZ} Hz, manual gain ${GAIN_DB} dB, sample_rate_hz=${SAMPLE_RATE_HZ}"
curl -s -X POST "$BASE/radio/profile/apply" \
  -H "Content-Type: application/json" \
  -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$NOAA_FREQ_HZ,\"gain_control_mode\":\"manual\",\"gain_db\":$GAIN_DB,\"sample_rate_hz\":$SAMPLE_RATE_HZ}" | pp
echo "Check the \"writes\" array above - in_voltage_sampling_frequency should"
echo "show status:ok now, not the EINVAL error seen at the 1 MSPS default."

hr "4. Live spectrum scan across all 7 NOAA channels (simulate=false)"
printf '%-12s %-24s %-18s\n' "freq_hz" "power_dbfs" "snr_db"
for freq in 162400000 162425000 162450000 162475000 162500000 162525000 162550000; do
  # Re-apply the profile at each frequency with the sample_rate_hz override -
  # spectrum/top reconfigures the RX chain for the requested center
  # frequency and would otherwise fall back to the broken 1 MSPS default.
  curl -s -X POST "$BASE/radio/profile/apply" \
    -H "Content-Type: application/json" \
    -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$freq,\"gain_control_mode\":\"manual\",\"gain_db\":$GAIN_DB,\"sample_rate_hz\":$SAMPLE_RATE_HZ}" >/dev/null
  result=$(curl -s -X POST "$BASE/radio/spectrum/top" \
    -H "Content-Type: application/json" \
    -d "{\"profile\":\"$PROFILE\",\"center_frequency_hz\":$freq,\"span_hz\":25000,\"top_n\":1,\"simulate\":false}")
  power=$(python3 -c "import json,sys; d=json.loads(sys.argv[1]); p=d.get('peaks',[{}]); print(p[0].get('power_dbfs','n/a') if p else 'n/a')" "$result" 2>/dev/null || echo "parse error")
  snr=$(python3 -c "import json,sys; d=json.loads(sys.argv[1]); p=d.get('peaks',[{}]); print(p[0].get('snr_db','n/a') if p else 'n/a')" "$result" 2>/dev/null || echo "parse error")
  printf '%-12s %-24s %-18s\n' "$freq" "$power" "$snr"
done
echo
echo "If every channel above shows the same (or near-identical) power_dbfs,"
echo "the RX front end likely isn't seeing real antenna signal at all - check"
echo "the physical connection/band even though it's connected, and confirm"
echo "gain isn't clipped or attenuated somewhere in the chain."

hr "5. Stopping any existing audio session"
curl -s -X POST "$BASE/radio/audio/stop" | pp

hr "5b. Re-applying NOAA_NFM at ${NOAA_FREQ_HZ} Hz (step 4's loop retuned through all 7 channels)"
curl -s -X POST "$BASE/radio/profile/apply" \
  -H "Content-Type: application/json" \
  -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$NOAA_FREQ_HZ,\"gain_control_mode\":\"manual\",\"gain_db\":$GAIN_DB,\"sample_rate_hz\":$SAMPLE_RATE_HZ}" | pp

hr "6. Starting live (non-simulated) audio, squelch wide open, forced gain"
curl -s -X POST "$BASE/radio/audio/start" \
  -H "Content-Type: application/json" \
  -d "{\"profile\":\"$PROFILE\",\"frequency_hz\":$NOAA_FREQ_HZ,\"simulate\":false,\"squelch_db\":-90,\"gain_db\":$GAIN_DB,\"gain_control_mode\":\"manual\"}" | pp

hr "7. Polling /radio/audio/status for 15s (watch iio_refills / pcm_bytes / rms_level / squelch_state)"
for i in $(seq 1 15); do
  status=$(curl -s "$BASE/radio/audio/status")
  ts=$(printf '%2ds' "$i")
  summary=$(python3 -c "
import json, sys
d = json.loads(sys.argv[1]).get('audio', {})
print('backend=%s state=%s phase=%s iio_refills=%s pcm_bytes=%s rms_level=%s squelch_state=%s restart_count=%s last_error=%s' % (
    d.get('backend'), d.get('state'), d.get('phase'), d.get('iio_refills'), d.get('pcm_bytes'),
    d.get('rms_level'), d.get('squelch_state'), d.get('restart_count'), d.get('last_error')))
" "$status" 2>/dev/null || echo "$status")
  echo "t=$ts: $summary"
  sleep 1
done
echo
echo "Per the current firmware contract: production backend startup failures"
echo "(the EINTR-on-FIFO-open bug, fixed earlier) AND a live session that can"
echo "no longer refill its IIO buffer (the crash-after-reader-attaches bug"
echo "this debugging session isolated via backend_probe.sh/fifo_reader_race_test.sh)"
echo "are now BOTH guaranteed to force state=error with a populated last_error"
echo "above, instead of staying state=running forever while silently producing"
echo "nothing. iio_refills/pcm_bytes should also climb above 0 if real audio is"
echo "flowing. If you still see state=running with iio_refills=0, pcm_bytes=0,"
echo "rms_level=None the whole 15s AND step 9 below shows 0 captured bytes,"
echo "that's a different/new problem, not either already-fixed case."

hr "8. Capturing 5s of raw PCM (live.pcm, not WAV) for sample-level analysis"
echo "This curl call is the FIRST thing in this whole script that actually"
echo "opens live.pcm as a reader - step 7's polling loop only calls"
echo "/radio/audio/status, which never touches the FIFO itself. Per the"
echo "crash-after-reader-attaches bug found earlier this debugging session,"
echo "THIS is the moment that should either finally produce real audio, or"
echo "trigger the backend to die - so check status again immediately after."
curl -s "$BASE/radio/audio/live.pcm" --max-time 5 -o "$WORKDIR/live.pcm"
ls -la "$WORKDIR/live.pcm"
echo
echo "Re-checking /radio/audio/status immediately after that read attempt:"
curl -s "$BASE/radio/audio/status" | python3 -c "
import json, sys
d = json.load(sys.stdin).get('audio', {})
print('backend=%s state=%s phase=%s iio_refills=%s pcm_bytes=%s rms_level=%s last_error=%s' % (
    d.get('backend'), d.get('state'), d.get('phase'), d.get('iio_refills'), d.get('pcm_bytes'),
    d.get('rms_level'), d.get('last_error')))
" 2>/dev/null || echo "(status parse failed)"

hr "9. Analyzing captured PCM (assumed 16-bit signed little-endian, mono)"
python3 - "$WORKDIR/live.pcm" << 'PYEOF'
import sys
import struct

path = sys.argv[1]
with open(path, "rb") as f:
    data = f.read()

n = len(data) // 2
if n == 0:
    print("No PCM samples captured - the stream produced zero bytes of audio data.")
    print("VERDICT: dead stream at the PCM source, independent of WAV framing or the browser.")
    sys.exit(0)

samples = struct.unpack("<%dh" % n, data[: n * 2])
peak = max(abs(s) for s in samples)
mean_abs = sum(abs(s) for s in samples) / n
nonzero = sum(1 for s in samples if s != 0)

print("samples captured: %d (%.2fs at 48kHz)" % (n, n / 48000.0))
print("peak amplitude: %d / 32767" % peak)
print("mean abs amplitude: %.2f" % mean_abs)
print("nonzero samples: %d (%.1f%%)" % (nonzero, 100.0 * nonzero / n))

if peak == 0:
    print("VERDICT: pure digital silence - the backend is emitting all-zero samples.")
    print("This is a backend/demod issue, not a browser/playback/volume issue.")
elif peak < 50:
    print("VERDICT: near-silent noise floor - technically nonzero but far too quiet to")
    print("perceive. Could be squelch gating almost everything, very low RX gain, or a")
    print("genuinely weak/absent signal at this frequency/location.")
else:
    print("VERDICT: real audio content present in the raw PCM. If you still can't hear")
    print("it through the app, the issue is downstream (WAV framing, browser volume/mute,")
    print("output_gain=1.0 setting) rather than the RF/demod chain - worth re-checking the")
    print("<audio> element's own volume/mute control at this point.")
PYEOF

hr "10. System logs (messages + dmesg - broader net than 'audio' source, which came back empty before)"
curl -s "$BASE/system/logs?source=messages&lines=80" | pp
curl -s "$BASE/system/logs?source=dmesg&lines=80" | pp

hr "11. Cleanup - stopping audio"
curl -s -X POST "$BASE/radio/audio/stop" | pp
curl -s -X POST "$BASE/radio/stop" | pp

hr "How to read this"
cat << 'EOF'
- Step 4: does live spectrum power vary meaningfully channel-to-channel, or
  is it flat/identical across all 7? Flat usually means the RX chain isn't
  seeing real antenna signal at all (bad connector, wrong band for this
  antenna, gain clipped/misapplied) even though the antenna is connected.

- Step 7: does rms_level ever become a real number, or does squelch_state
  ever leave "unknown"? If these never populate across all 15 seconds, the
  backend likely isn't running its demod/measurement loop for live RF at
  all - a firmware-side gap, not a signal problem.

- Step 9's VERDICT line is the most direct test in this script: it inspects
  actual decoded PCM bytes straight from the backend, bypassing WAV framing,
  the lighttpd proxy, and the browser entirely. "Pure digital silence" here
  means the problem is squarely in the backend's demod path, regardless of
  what the browser reports.

- Step 10: look for AD9361/iio/ad9361-phy errors, gain/attenuation warnings,
  or crash/traceback lines timed around step 6's audio/start call.
EOF
