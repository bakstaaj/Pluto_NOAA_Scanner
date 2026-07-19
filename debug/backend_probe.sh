#!/usr/bin/env bash
# Deeper probe for "audio session running, sample rate confirmed valid
# (2.4 MSPS, in_voltage_sampling_frequency: status ok), but live.pcm still
# produces zero bytes and rms_level/squelch_state never populate."
#
# pcm_debug.sh only talks HTTP to the :8060 proxy, so it can't see past the
# API layer. This script SSHes directly onto the device (curl isn't
# installed there, so this uses ssh + shell built-ins/coreutils only) to
# check three things the HTTP API can't show:
#
#   1. Is the AD9361 actually seeing ANY RF power at all, independent of
#      the app's spectrum/audio pipeline? (raw IIO rssi sysfs attributes)
#   2. Is /usr/sbin/pluto-audio-backend alive and actually writing to its
#      own FIFO, or just sitting there? (process state + a bounded read
#      directly off /var/run/pluto-radio/audio.pcm)
#   3. Does anything relevant show up in the backend's own stderr/output,
#      if it's logged anywhere on-device?
#
# This tells us whether the remaining "no audio" symptom is an antenna/RF
# front-end problem (no rssi movement at all) or a firmware backend problem
# (RF looks fine but the FIFO never gets written to) - two very different
# next steps.
#
# Usage:
#   ./debug/backend_probe.sh
#   NOAA_FREQ_HZ=162550000 GAIN_DB=60 ./debug/backend_probe.sh
#
# Requires: ssh (this talks to the device directly, not through :8060).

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

hr "0. Making sure NOAA_NFM is applied and live audio is started (via loopback API on-device)"
ssh_cmd "python3 -c \"
import json, urllib.request
def call(path, body=None):
    req = urllib.request.Request('http://127.0.0.1:8081' + path,
        data=json.dumps(body).encode() if body is not None else None,
        headers={'Content-Type': 'application/json'},
        method='POST' if body is not None else 'GET')
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.load(r)
call('/radio/audio/stop', {})
r = call('/radio/profile/apply', {'profile': 'NOAA_NFM', 'frequency_hz': $NOAA_FREQ_HZ, 'gain_control_mode': 'manual', 'gain_db': $GAIN_DB, 'sample_rate_hz': $SAMPLE_RATE_HZ})
print('profile/apply writes:', json.dumps(r.get('writes', []), indent=2))
r = call('/radio/audio/start', {'profile': 'NOAA_NFM', 'frequency_hz': $NOAA_FREQ_HZ, 'simulate': False, 'squelch_db': -90, 'gain_db': $GAIN_DB, 'gain_control_mode': 'manual'})
print('audio/start:', json.dumps(r, indent=2))
\""

echo "Waiting 3s for the backend to settle..."
sleep 3

hr "1. Raw AD9361 IIO rssi attributes (independent of spectrum/audio pipeline)"
ssh_cmd "for f in /sys/bus/iio/devices/iio:device0/in_voltage0_rssi /sys/bus/iio/devices/iio:device0/in_voltage1_rssi; do
  if [ -r \"\$f\" ]; then echo \"\$f = \$(cat \"\$f\")\"; else echo \"\$f: not present\"; fi
done
echo
echo 'ensm_mode over 5 samples, 1s apart (should reflect active RX if truly receiving):'
for i in 1 2 3 4 5; do
  cat /sys/bus/iio/devices/iio:device0/ensm_mode 2>/dev/null || echo 'ensm_mode: not readable'
  sleep 1
done"

hr "2. pluto-audio-backend process state"
ssh_cmd "ps w | grep '[p]luto-audio-backend'
PID=\$(ps w | grep '[p]luto-audio-backend' | awk '{print \$1}' | head -1)
if [ -n \"\$PID\" ]; then
  echo \"PID: \$PID\"
  cat /proc/\$PID/status 2>/dev/null | grep -E 'State|VmRSS|Threads' || echo 'could not read /proc/\$PID/status'
  echo
  echo 'wchan (kernel function this process is blocked in, if sleeping - the'
  echo 'single most direct clue to where it is actually stuck):'
  cat /proc/\$PID/wchan 2>/dev/null && echo || echo 'wchan not readable on this kernel'
  echo
  echo 'open file descriptors (does it have audio.pcm open? which end?):'
  ls -la /proc/\$PID/fd 2>/dev/null || echo 'fd listing not readable'
  echo
  if command -v strace >/dev/null 2>&1; then
    echo 'strace available - sampling 3s of syscalls (may itself perturb timing):'
    strace -p \$PID -tt -f 2>&1 &
    STPID=\$!
    sleep 3
    kill \$STPID 2>/dev/null
    wait \$STPID 2>/dev/null
  else
    echo 'strace not installed on this device - skipping syscall trace'
  fi
else
  echo 'pluto-audio-backend is not running at all - it exited or never started.'
fi"

hr "3. FIFO / output file existence and a bounded direct read (bypasses the HTTP API entirely)"
ssh_cmd "ls -la /var/run/pluto-radio/ 2>&1
echo
echo 'file type of audio.pcm:'
ls -la /var/run/pluto-radio/audio.pcm 2>&1 || echo 'audio.pcm does not exist'
echo
echo 'Attempting a 3-second bounded read directly off the FIFO (if this times out'
echo 'with 0 bytes, the backend is not writing to its own FIFO - a backend-side'
echo 'problem, not an HTTP/proxy/browser problem).'
echo '(BusyBox on this device has no timeout(1), so this backgrounds dd and'
echo 'kills it after 3s instead.)'
rm -f /tmp/probe.pcm
dd if=/var/run/pluto-radio/audio.pcm of=/tmp/probe.pcm bs=512 count=20 2>/tmp/probe.dd.log &
DDPID=\$!
sleep 1
echo
echo 'Backend wchan/fd DURING the read (1s in) - did opening a reader here'
echo 'actually pair with the writer per FIFO semantics, or is it still stuck?'
BEPID=\$(ps w | grep '[p]luto-audio-backend' | awk '{print \$1}' | head -1)
if [ -n \"\$BEPID\" ]; then
  echo -n \"  backend pid=\$BEPID wchan=\"; cat /proc/\$BEPID/wchan 2>/dev/null; echo
  ls -la /proc/\$BEPID/fd 2>/dev/null | sed 's/^/  /'
else
  echo '  backend process no longer found (exited/crashed during this read attempt)'
fi
sleep 2
kill \$DDPID 2>/dev/null
wait \$DDPID 2>/dev/null
cat /tmp/probe.dd.log
ls -la /tmp/probe.pcm 2>&1
rm -f /tmp/probe.pcm /tmp/probe.dd.log"

hr "4. Any on-device logs specific to the audio backend"
ssh_cmd "ls -la /var/log/ 2>&1 | grep -i -E 'audio|radio|pluto' || echo 'no obviously-named log files in /var/log'
find /tmp /var/run/pluto-radio -maxdepth 1 -iname '*log*' 2>/dev/null"

hr "4b. New in this firmware revision: audio-backend-status.json (mirrors backend startup/runtime diagnostics)"
ssh_cmd "if [ -f /var/run/pluto-radio/audio-backend-status.json ]; then
  cat /var/run/pluto-radio/audio-backend-status.json
else
  echo 'audio-backend-status.json does not exist - backend may not have written it this run.'
fi"

hr "5. Cleanup"
ssh_cmd "python3 -c \"
import json, urllib.request
req = urllib.request.Request('http://127.0.0.1:8081/radio/audio/stop', data=b'{}', headers={'Content-Type': 'application/json'}, method='POST')
urllib.request.urlopen(req, timeout=10)
print('stopped')
\""

hr "How to read this"
cat << 'EOF'
- Step 1: if in_voltage0_rssi/in_voltage1_rssi never appear or read as a
  fixed/implausible value (e.g. exactly 0 or the same number every time
  regardless of antenna), and ensm_mode never shows an RX-active mode, the
  AD9361 itself may not actually be receiving - point at the antenna/RF
  path, not the audio backend software.

- Step 2: if pluto-audio-backend is NOT running here, it crashed or exited
  silently sometime after audio/start reported ok:true (this happened once
  already earlier in this debugging session - the process died on its own
  about a minute after starting with the broken sample rate). If it's
  running but in state "D" (uninterruptible sleep) or similar, it may be
  blocked on a device/driver call.

- Step 3 is the most direct test here: it reads the backend's own output
  FIFO directly, bypassing /radio/audio/live.pcm, the lighttpd proxy, and
  the browser entirely. If this captures 0 bytes while the backend process
  is confirmed alive and not crashed, the bug is squarely inside
  pluto-audio-backend's demod loop - it's accepting the RX chain
  configuration (now confirmed valid at 2.4 MSPS) but never actually
  writing decoded samples out. That is a firmware bug report, not
  something fixable from this app or its deploy scripts.
EOF
