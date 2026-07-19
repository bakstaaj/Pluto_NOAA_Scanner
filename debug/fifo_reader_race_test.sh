#!/usr/bin/env bash
# Tests a specific hypothesis from backend_probe.sh: pluto-audio-backend's
# wchan was "wait_for_partner" with no audio.pcm fd open at all - meaning it
# was blocked inside open() on the FIFO, waiting for a reader, in every test
# so far because we always started audio FIRST and only tried reading
# afterward (a gap during which the writer just sits there). A blocking FIFO
# open() doesn't time out - it waits indefinitely and unblocks the instant
# ANY reader opens the other end, in either order.
#
# This script reverses that order: it opens a background reader on the FIFO
# BEFORE audio/start is ever called, keeps it open across the whole test,
# and checks both whether the backend's wchan actually changes away from
# wait_for_partner and whether any bytes show up over a longer (10s) window.
#
# Usage:
#   ./debug/fifo_reader_race_test.sh

set -uo pipefail

PLUTO_HOST="${PLUTO_HOST:-192.168.2.1}"
PLUTO_USER="${PLUTO_USER:-root}"
NOAA_FREQ_HZ="${NOAA_FREQ_HZ:-162550000}"
GAIN_DB="${GAIN_DB:-60}"
SAMPLE_RATE_HZ="${SAMPLE_RATE_HZ:-2400000}"

ssh_cmd() {
  if [ -n "${PLUTO_PASS:-}" ] && command -v sshpass >/dev/null 2>&1; then
    sshpass -p "$PLUTO_PASS" ssh -o StrictHostKeyChecking=accept-new "$PLUTO_USER@$PLUTO_HOST" "$@"
  else
    ssh -o StrictHostKeyChecking=accept-new "$PLUTO_USER@$PLUTO_HOST" "$@"
  fi
}

hr() { printf '\n=== %s ===\n' "$1"; }

hr "0. Stopping any existing audio session (clean slate)"
ssh_cmd "python3 -c \"
import json, urllib.request
req = urllib.request.Request('http://127.0.0.1:8081/radio/audio/stop', data=b'{}', headers={'Content-Type': 'application/json'}, method='POST')
try:
    urllib.request.urlopen(req, timeout=10)
except Exception as e:
    print('stop (ignored):', e)
\""

hr "1. Applying NOAA_NFM profile (radio configured, no audio backend yet)"
ssh_cmd "python3 -c \"
import json, urllib.request
def call(path, body):
    req = urllib.request.Request('http://127.0.0.1:8081' + path,
        data=json.dumps(body).encode(),
        headers={'Content-Type': 'application/json'}, method='POST')
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.load(r)
r = call('/radio/profile/apply', {'profile': 'NOAA_NFM', 'frequency_hz': $NOAA_FREQ_HZ, 'gain_control_mode': 'manual', 'gain_db': $GAIN_DB, 'sample_rate_hz': $SAMPLE_RATE_HZ})
print('sample rate write status:', [w for w in r.get('writes', []) if w.get('attr') == 'in_voltage_sampling_frequency'])
\""

hr "2. Opening a background reader on the FIFO's path BEFORE starting audio"
echo "(This can't literally pre-open the FIFO before it exists if /radio/audio/stop"
echo "removes it - so this backgrounds a loop that starts trying to open/read"
echo "the instant audio/start creates it, racing to be there first.)"
ssh_cmd "rm -f /tmp/race_capture.pcm
nohup sh -c 'while [ ! -p /var/run/pluto-radio/audio.pcm ]; do sleep 0.05; done; cat /var/run/pluto-radio/audio.pcm > /tmp/race_capture.pcm' >/tmp/race_reader.log 2>&1 &
echo \"background reader launched, pid \$!\"
disown 2>/dev/null || true"

hr "3. Starting live (non-simulated) audio now, with the reader already racing to attach"
ssh_cmd "python3 -c \"
import json, urllib.request
req = urllib.request.Request('http://127.0.0.1:8081/radio/audio/start',
    data=json.dumps({'profile': 'NOAA_NFM', 'frequency_hz': $NOAA_FREQ_HZ, 'simulate': False, 'squelch_db': -90, 'gain_db': $GAIN_DB, 'gain_control_mode': 'manual'}).encode(),
    headers={'Content-Type': 'application/json'}, method='POST')
with urllib.request.urlopen(req, timeout=10) as r:
    d = json.load(r)
print('pid:', d.get('audio', {}).get('pid'), 'state:', d.get('audio', {}).get('state'))
\""

hr "4. Sampling process tree + API status every 2s for 10s (catches PID churn/restart-looping"
echo "that a single end-of-window snapshot would miss - the previous run showed the"
echo "PID from audio/start's response had already been replaced by a different PID"
echo "10s later, blocked in do_wait, not wait_for_partner - that's a supervisor"
echo "process reaping a dead child, not the FIFO handshake we were trying to test.)"
for i in 1 2 3 4 5; do
  echo "--- t=${i}x2s ---"
  ssh_cmd "python3 -c \"
import json, urllib.request
req = urllib.request.Request('http://127.0.0.1:8081/radio/audio/status')
try:
    with urllib.request.urlopen(req, timeout=5) as r:
        d = json.load(r).get('audio', {})
    print('API says: pid=%s state=%s restart_count=%s last_error=%s' % (
        d.get('pid'), d.get('state'), d.get('restart_count'), d.get('last_error')))
except Exception as e:
    print('status check failed:', e)
\"
echo 'process tree (broad net - any pluto-audio* or pluto-radio* process):'
ps w | grep -i -E '[p]luto-audio|[p]luto-radio' | awk '{printf \"  pid=%s cmd=%s\n\", \$1, \$0}'
for PID in \$(ps w | grep -i -E '[p]luto-audio' | grep -v grep | awk '{print \$1}'); do
  STATE=\$(grep '^State' /proc/\$PID/status 2>/dev/null)
  WCHAN=\$(cat /proc/\$PID/wchan 2>/dev/null)
  echo \"    pid=\$PID \$STATE wchan=\$WCHAN\"
done"
  sleep 2
done

hr "5. Checking how much the background reader actually captured"
ssh_cmd "ls -la /tmp/race_capture.pcm 2>&1 || echo 'race_capture.pcm does not exist'
cat /tmp/race_reader.log 2>/dev/null"

hr "6. Cleanup"
ssh_cmd "python3 -c \"
import json, urllib.request
req = urllib.request.Request('http://127.0.0.1:8081/radio/audio/stop', data=b'{}', headers={'Content-Type': 'application/json'}, method='POST')
urllib.request.urlopen(req, timeout=10)
print('stopped')
\"
pkill -f 'race_capture.pcm' 2>/dev/null
rm -f /tmp/race_capture.pcm /tmp/race_reader.log"

hr "How to read this"
cat << 'EOF'
- If step 4's wchan is no longer "wait_for_partner" (or is empty/a different
  function) AND step 5 shows a nonzero-size race_capture.pcm: the FIFO
  open()-pairing theory was right, and the fix on the app/API side is to
  make sure something opens the read end (this app's <audio> element hitting
  live.wav, or the API itself) at the same time audio/start launches the
  backend, not after a gap. That would mean real-world usage through the
  browser might already work, if the browser's GET to live.wav happens
  quickly enough after Start/Tune - worth testing directly in the app next.

- If wchan is STILL "wait_for_partner" even with the reader racing to attach
  first: the backend isn't managing to complete the open() at all even when
  a reader is present almost immediately, which points at a bug in how the
  backend opens the FIFO path itself (wrong path, wrong open flags, or it
  never actually issues the open() call in the running build) rather than a
  simple ordering/race issue.

- If wchan clears but race_capture.pcm is STILL 0 bytes: the open() pairing
  succeeded, but the backend still isn't producing decoded samples
  afterward - a separate bug further into its demod/output path, not the
  FIFO handshake.
EOF
