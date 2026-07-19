#!/usr/bin/env bash
# fifo_reader_race_test.sh proved pluto-audio-backend becomes a zombie (Z)
# within ~1-2s of every live-RF start, while /radio/audio/status keeps
# reporting state:"running" forever because it never checks whether the
# child process it launched is actually still alive. This script starts
# audio, grabs the backend PID immediately, and reads its exit code/signal
# straight out of /proc/<pid>/stat before anything reaps it - the most
# direct way to see exactly how/why it's dying.
#
# Usage:
#   ./debug/zombie_exit_code.sh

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

hr "0. Clean slate + apply profile"
ssh_cmd "python3 -c \"
import json, urllib.request
def call(path, body):
    req = urllib.request.Request('http://127.0.0.1:8081' + path,
        data=json.dumps(body).encode(), headers={'Content-Type': 'application/json'}, method='POST')
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.load(r)
try:
    call('/radio/audio/stop', {})
except Exception:
    pass
call('/radio/profile/apply', {'profile': 'NOAA_NFM', 'frequency_hz': $NOAA_FREQ_HZ, 'gain_control_mode': 'manual', 'gain_db': $GAIN_DB, 'sample_rate_hz': $SAMPLE_RATE_HZ})
print('profile applied')
\""

hr "1. Starting audio and immediately (in the same SSH command, no round-trip delay) polling for the zombie's exit info"
ssh_cmd "python3 -c \"
import json, urllib.request
req = urllib.request.Request('http://127.0.0.1:8081/radio/audio/start',
    data=json.dumps({'profile': 'NOAA_NFM', 'frequency_hz': $NOAA_FREQ_HZ, 'simulate': False, 'squelch_db': -90, 'gain_db': $GAIN_DB, 'gain_control_mode': 'manual'}).encode(),
    headers={'Content-Type': 'application/json'}, method='POST')
with urllib.request.urlopen(req, timeout=10) as r:
    d = json.load(r)
print('started pid:', d.get('audio', {}).get('pid'))
\"
for i in 1 2 3 4 5 6; do
  echo \"-- poll \$i (t=\$((i))s) --\"
  for PID in \$(ps w | grep -i '[p]luto-audio-backend' | awk '{print \$1}'); do
    STAT=\$(cat /proc/\$PID/stat 2>/dev/null)
    if [ -n \"\$STAT\" ]; then
      COMM_TAIL=\$(echo \"\$STAT\" | sed 's/^[0-9]* (.*) //')
      STATE=\$(echo \"\$COMM_TAIL\" | awk '{print \$1}')
      EXIT_SIGNAL=\$(echo \"\$COMM_TAIL\" | awk '{print \$36}')
      EXIT_CODE=\$(echo \"\$COMM_TAIL\" | awk '{print \$50}')
      echo \"  pid=\$PID state=\$STATE exit_signal_field=\$EXIT_SIGNAL exit_code_field=\$EXIT_CODE\"
      echo \"  (exit_code_field: low byte 0-255 typically the real exit() code if the process\"
      echo \"  exited normally; if it was killed by a signal, exit_code encodes that per the\"
      echo \"  kernel's wait-status convention - low 7 bits = signal number, e.g. 11 = SIGSEGV,\"
      echo \"  6 = SIGABRT, 4 = SIGILL, 8 = SIGFPE; a plain small number like 1 or 2 with no\"
      echo \"  signal bits set usually means a normal but nonzero exit() call instead.)\"
    fi
  done
  sleep 1
done"

hr "2. Cleanup"
ssh_cmd "python3 -c \"
import json, urllib.request
req = urllib.request.Request('http://127.0.0.1:8081/radio/audio/stop', data=b'{}', headers={'Content-Type': 'application/json'}, method='POST')
urllib.request.urlopen(req, timeout=10)
print('stopped')
\""
