#!/usr/bin/env bash
# pcm_debug.sh's step 8 showed real progress: once a reader attaches to
# live.pcm, the backend no longer crashes - it reports phase="iio_refill_wait"
# and stays alive. But over that brief 5s window, iio_refills stayed at
# exactly 0 and no last_error appeared, even though the firmware contract
# says a session that "cannot refill an IIO buffer is converted to
# audio.state=error instead of remaining silently idle."
#
# This script holds a reader open on live.pcm continuously for a much
# longer window (default 30s) while polling /radio/audio/status every 2s,
# to see the full trajectory: does iio_refills ever become nonzero (a slow
# but working refill), does it eventually flip to state=error with a real
# last_error (the promised behavior, just slower than 5s), or does it sit
# at iio_refills=0 indefinitely with no error at all (a gap in the promised
# behavior, or a different bug than the one already reported)?
#
# Usage:
#   ./debug/iio_refill_watch.sh
#   WATCH_SECONDS=60 ./debug/iio_refill_watch.sh

set -uo pipefail

BASE="http://${PLUTO_HOST:-192.168.2.1}:${PLUTO_PORT:-8060}"
NOAA_FREQ_HZ="${NOAA_FREQ_HZ:-162550000}"
GAIN_DB="${GAIN_DB:-60}"
SAMPLE_RATE_HZ="${SAMPLE_RATE_HZ:-2400000}"
WATCH_SECONDS="${WATCH_SECONDS:-30}"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

hr() { printf '\n=== %s ===\n' "$1"; }
pp() { python3 -m json.tool 2>/dev/null || cat; }

hr "0. Clean slate + apply profile + start live audio"
curl -s -X POST "$BASE/radio/audio/stop" >/dev/null
curl -s -X POST "$BASE/radio/profile/apply" \
  -H "Content-Type: application/json" \
  -d "{\"profile\":\"NOAA_NFM\",\"frequency_hz\":$NOAA_FREQ_HZ,\"gain_control_mode\":\"manual\",\"gain_db\":$GAIN_DB,\"sample_rate_hz\":$SAMPLE_RATE_HZ}" >/dev/null
curl -s -X POST "$BASE/radio/audio/start" \
  -H "Content-Type: application/json" \
  -d "{\"profile\":\"NOAA_NFM\",\"frequency_hz\":$NOAA_FREQ_HZ,\"simulate\":false,\"squelch_db\":-90,\"gain_db\":$GAIN_DB,\"gain_control_mode\":\"manual\"}" | pp

hr "1. Opening a long-lived reader on live.pcm in the background (${WATCH_SECONDS}s) while polling status"
curl -s "$BASE/radio/audio/live.pcm" --max-time "$WATCH_SECONDS" -o "$WORKDIR/live.pcm" &
CURLPID=$!

STEPS=$((WATCH_SECONDS / 2))
for i in $(seq 1 "$STEPS"); do
  sleep 2
  status=$(curl -s "$BASE/radio/audio/status")
  ts=$(printf '%3ds' "$((i * 2))")
  summary=$(python3 -c "
import json, sys
d = json.loads(sys.argv[1]).get('audio', {})
print('backend=%s state=%s phase=%s iio_refills=%s pcm_bytes=%s rms_level=%s last_error=%s' % (
    d.get('backend'), d.get('state'), d.get('phase'), d.get('iio_refills'), d.get('pcm_bytes'),
    d.get('rms_level'), d.get('last_error')))
" "$status" 2>/dev/null || echo "$status")
  echo "t=$ts: $summary"
done

wait "$CURLPID" 2>/dev/null

hr "2. Final captured file size (real audio would be roughly 96000 bytes/s at 48kHz s16le mono)"
ls -la "$WORKDIR/live.pcm"

hr "3. Cleanup"
curl -s -X POST "$BASE/radio/audio/stop" | pp
curl -s -X POST "$BASE/radio/stop" | pp

hr "How to read this"
cat << 'EOF'
- iio_refills climbing above 0 at any point: buffer refills DO eventually
  succeed, just slower than expected - worth checking if that's a startup
  warm-up delay or a genuinely low/intermittent refill rate.
- state flipping to "error" with a real last_error at some point: the
  promised auto-detection works, just not within 5s - the fix is real, our
  test window was just too short.
- iio_refills=0 and state="running" for the ENTIRE watch window with no
  error ever appearing: the promised "cannot refill -> state=error"
  behavior isn't firing for this specific failure mode, or the backend is
  stuck in a way that never triggers its own failure detection at all -
  this is precise, reproducible information worth sending back to the
  firmware team directly (profile/gain/sample_rate_hz used above, plus this
  exact phase="iio_refill_wait" stuck-at-zero signature).
EOF
