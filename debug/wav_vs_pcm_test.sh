#!/usr/bin/env bash
# Direct side-by-side comparison of /radio/audio/live.wav vs
# /radio/audio/live.pcm against the SAME running backend session, captured
# back-to-back within the same couple of seconds. Every prior test that
# analyzed live.pcm showed strong real signal (peak ~30464/32767, 99%+
# nonzero). But a live.wav download played through a real OS media player
# came back 100% zero AND with a truncated data chunk (header claims 96000
# frames / 2.0s, body only has ~42191 samples). This script proves whether
# that's a real, reproducible divergence between the two endpoints, or a
# one-off timing fluke.
#
# Usage:
#   ./debug/wav_vs_pcm_test.sh

set -uo pipefail

BASE="http://${PLUTO_HOST:-192.168.2.1}:${PLUTO_PORT:-8060}"
PROFILE="NOAA_NFM"
GAIN_DB="${GAIN_DB:-60}"
SAMPLE_RATE_HZ="${SAMPLE_RATE_HZ:-2400000}"
FREQ_HZ="${FREQ_HZ:-162550000}"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

hr() { printf '\n=== %s ===\n' "$1"; }

analyze_pcm() {
  python3 - "$1" "$2" << 'PYEOF'
import struct, sys
path, tag = sys.argv[1], sys.argv[2]
with open(path, "rb") as f:
    raw = f.read()
count = len(raw) // 2
if count == 0:
    print(f"VERDICT ({tag}): 0 bytes captured")
else:
    samples = struct.unpack(f"<{count}h", raw[:count * 2])
    nz = sum(1 for s in samples if s != 0)
    peak = max(abs(s) for s in samples)
    print(f"VERDICT ({tag}): raw_bytes={len(raw)} samples={count} nonzero={nz} ({100 * nz / count:.1f}%) peak={peak}/32767")
PYEOF
}

analyze_wav() {
  python3 - "$1" "$2" << 'PYEOF'
import struct, sys, wave
path, tag = sys.argv[1], sys.argv[2]
try:
    with wave.open(path, "rb") as w:
        nch, sw, fr, nframes = w.getnchannels(), w.getsampwidth(), w.getframerate(), w.getnframes()
        raw = w.readframes(nframes)
except Exception as e:
    print(f"VERDICT ({tag}): failed to parse as WAV: {e}")
    sys.exit(0)
count = len(raw) // 2
print(f"-- ({tag}) header says nframes={nframes} ({nframes/fr:.2f}s @ {fr}Hz) but body has {count} samples ({count/fr:.2f}s)")
if count == 0:
    print(f"VERDICT ({tag}): 0 samples in data chunk")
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
sleep 2

hr "1. Capture live.pcm (raw FIFO, proven-good path)"
curl -s "$BASE/radio/audio/live.pcm" --max-time 3 -o "$WORKDIR/a.pcm"
analyze_pcm "$WORKDIR/a.pcm" "live.pcm"

hr "2. Immediately capture live.wav (the endpoint the browser <audio> element actually uses)"
curl -s "$BASE/radio/audio/live.wav" -o "$WORKDIR/a.wav"
analyze_wav "$WORKDIR/a.wav" "live.wav"

hr "3. One more live.pcm right after, to confirm the backend is still healthy at this exact moment"
curl -s "$BASE/radio/audio/live.pcm" --max-time 3 -o "$WORKDIR/b.pcm"
analyze_pcm "$WORKDIR/b.pcm" "live.pcm_again"

hr "4. Cleanup"
curl -s -X POST "$BASE/radio/audio/stop" >/dev/null

cat << 'EOF'

How to read this:
- If both live.pcm captures show strong real signal (nonzero% ~99, peak
  in the thousands+) while live.wav in between shows 0% nonzero and/or a
  truncated data chunk shorter than its own header claims, that's a clean,
  reproducible bug isolated to the /radio/audio/live.wav endpoint's WAV
  encoding path specifically - not the RF chain, not retuning, not the
  app. That's firmware-team-reportable with this exact repro.
EOF
