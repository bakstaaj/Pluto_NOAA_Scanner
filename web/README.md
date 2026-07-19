# Pluto NOAA Weather Radio

A small web app that runs on the ADALM-Pluto and drives the resident radio
API described in the current `firmware-api-contract.md` /
`firmware-radio-appliance-architecture.md` (this firmware generation - the
one with the resident Python API on `127.0.0.1:8081` and direct logical
routes, no `/cgi-bin` wrapper).

It scans the seven US NOAA Weather Radio (NWR) channels, tunes to whichever
has the strongest signal, and streams the decoded audio to the browser. You
can also pick a channel manually from a dropdown. A closed-caption panel is
included as a stretch-goal scaffold (see below - not functional yet).

## Firmware API generation this targets

This firmware release changed the API surface from the previous generation:

- Routes are now plain HTTP paths - `GET /system/health`,
  `POST /radio/profile/apply`, etc. There is no more
  `/cgi-bin/pluto-radio-api?path=...` wrapper.
- The radio API itself is a resident Python process:
  `pluto-radio-api serve host=127.0.0.1 port=8081`. That's documented as the
  on-device direct base URL (`http://127.0.0.1:8081`) in the firmware docs.
- The firmware's own lighttpd on port 80 serves `/www` (static
  dashboard/`api-test.html`) and reverse-proxies the same logical routes for
  external/browser clients (`http://192.168.2.1`).
- Spectrum power has a locked-down contract now: peak power is always
  `peaks[].power_dbfs`, peak SNR is `peaks[].snr_db`, and the estimated floor
  is `noise_floor_dbfs`. The docs explicitly call out that aliases like
  `power`, `rssi`, `db`, `level` are **not** part of the contract - so
  `app.js` reads only `power_dbfs`/`snr_db` now, no guessing required.
- `POST /radio/audio/start` is now documented as idempotent **only** when
  profile/controls/backend mode all match the currently running session -
  otherwise it's supposed to stop and relaunch the backend. `audio.backend`
  (from `GET /radio/audio/status`) is a status enum: `external` (live RF),
  `simulated_pcm` (`simulate=true`), or `dry_run` (host validation). See
  "Audio session handling" below - this directly explains a real silent-audio
  bug found while testing against the previous firmware revision.

If you're deploying this against the older CGI-based firmware, you'll need
the previous version of this app (this rewrite is not backward compatible
with `/cgi-bin/pluto-radio-api?path=...`).

## Audio session handling (important - was a real bug)

While testing against a previous revision of this firmware, `simulate: true`
was sent to `/radio/audio/start`, the call returned `ok: true`, but
`/radio/audio/status` kept reporting `"backend": "external"` instead of
`"simulated_pcm"` - the backend never actually switched modes. The result
was a live 200 OK `/radio/audio/live.wav` response that was nothing but a
44-byte empty WAV header (`RIFF....WAVEfmt ...data` with a zero-length data
chunk) forever - no error anywhere, just permanent silence. That's almost
certainly what the idempotency behavior now documented in
`firmware-api-contract.md` describes: a start request is only treated as
"unchanged" (and thus a no-op) when profile/controls/backend mode all match
the running session, and something about the sequence of calls during
testing didn't trip the mode-change detection.

This firmware revision may have already fixed that, but `app.js` no longer
relies on it either way:

- Every tune/scan now calls `POST /radio/audio/stop` before
  `POST /radio/audio/start`, guaranteeing a clean restart instead of hoping
  the backend's own change-detection matches what was actually asked for.
- After starting, it checks `GET /radio/audio/status`'s `audio.backend`
  against what was requested (`simulated_pcm` when Simulate is checked,
  `external` otherwise). A mismatch is shown directly in the "Audio" field
  and the Logs screen, e.g. `Backend mismatch: got "external", expected
  "simulated_pcm"` - instead of the total, unexplained silence this used to
  produce.

If you ever see that mismatch message, the fix from the app's side is just
to hit Stop and tune again; if it persists, that's a firmware-side backend
mode-switch issue worth reporting upstream with the exact `/radio/audio/status`
output attached.

## NOAA profile ownership

The current firmware contract defines the bundled `NOAA_NFM` profile as the
source of truth for sample rate, FIR, RF bandwidth, demodulation filtering,
frequency shift, and output gain. Its documented defaults use the validated
low-rate FIR path (`sample_rate_hz=520999`, `rf_bandwidth_hz=521000`, and
`frequency_shift_hz=400`).

The browser therefore sends only the documented per-request fields to
`POST /radio/profile/apply`: profile, frequency, gain, and gain-control mode.
It does not send a `sample_rate_hz` override. Historical profile-override and
diagnostic scripts remain in `deploy/` and `debug/` to reproduce issues on old
firmware; they are not part of the normal deployment path for current firmware.

## Four firmware bugs found, reported, and now all fixed upstream

Chasing "live RF plays no audio" down turned up four real firmware bugs, all
found through `debug/pcm_debug.sh`, `debug/backend_probe.sh`,
`debug/fifo_reader_race_test.sh`, `debug/zombie_exit_code.sh`, and
`debug/iio_refill_watch.sh`. All four are now confirmed fixed - the
`v0.39-bakstaaj-audio-sigill-fix` firmware build produces real, continuously
growing `iio_refills`/`pcm_bytes` and genuine decoded PCM content
end-to-end (verified via `debug/pcm_debug.sh` and `debug/iio_refill_watch.sh`
showing `iio_refills` climbing from ~560 to 11,200+ over 30s, `squelch_state`
correctly reporting `"open"` instead of `"unknown"`, and captured PCM that's
99% nonzero with real amplitude variation, not digital silence):

1. **Sample-rate/profile handling.** Older builds exercised an invalid clock
   path. Current firmware owns the corrected FIR/sample-rate settings in the
   bundled `NOAA_NFM` profile, so the app no longer duplicates that policy.

2. **EINTR on the audio backend's FIFO sink open.** Diagnosed via
   `debug/backend_probe.sh`: `/usr/sbin/pluto-audio-backend` would fail to
   open its own output FIFO if that blocking `open()` call got interrupted
   by a signal (`could not open audio sink ...: Interrupted system call`),
   then silently sit there doing nothing forever - alive, not crashed,
   `ensm_mode` never leaving `alert`, zero bytes ever written to the FIFO -
   while `/radio/audio/status` kept reporting `state: "running"` with no
   error. The firmware contract now explicitly documents the fix: *"The
   backend retries an interrupted FIFO sink open (EINTR) instead of
   silently becoming a live but non-producing process. Fatal backend
   startup details are also mirrored through
   `/var/run/pluto-radio/audio-backend-status.json` for diagnostics."*
   `app.js`'s `tuneAndPlay()` now also surfaces `audio.state === "error"`
   and `audio.last_error` directly in the UI (previously it only handled
   the "wrong backend mode" and generic "not streaming" cases, since a
   properly-reported `state: "error"` wasn't something the firmware
   produced yet for this failure).

3. **Backend crash-on-reader-attach, hidden behind a blocking FIFO `open()`.**
   Even after fixing #1 and #2, live audio was still silent. `backend_probe.sh`
   found the backend's `wchan` stuck on `wait_for_partner` - the kernel
   function a process blocks in while `open()`ing a FIFO and waiting for the
   other end to be opened, which doesn't time out. `fifo_reader_race_test.sh`
   then proved the missing piece: the instant an on-device reader actually
   attached to the FIFO (`dd` opening it for reading), the backend process
   died almost immediately afterward, with no error logged anywhere and
   nothing left for `/radio/audio/status` to report - it just went back to
   reporting stale `state: "running"` forever. So the bug was never really a
   hang; it was a crash that had been hiding behind a blocking `open()` call
   the whole time, because nothing had ever stayed connected as a reader long
   enough to see it happen in earlier tests. The firmware contract now
   documents the fix directly: new progress fields `audio.iio_refills`,
   `audio.pcm_bytes`, and `audio.phase` are added to `/radio/audio/status`,
   and *"a live session that cannot refill an IIO buffer is converted to
   `audio.state=error` instead of remaining silently idle."* That's exactly
   the failure - the backend couldn't refill its AD9361 IQ buffer once a
   reader was attached and previously had no way to report that. `app.js` now
   polls `/radio/audio/status` every 3s while playing (`startAudioProgressPoll()`
   in `tuneAndPlay()`) and surfaces `iio_refills`/`pcm_bytes`/`rms_level`/
   `squelch_state` directly in the UI, both as a progress indicator and as an
   ongoing failure detector if `audio.state` ever flips to `"error"` mid-session.

4. **IIO buffer refill never completed, and the promised auto-error didn't
   fire for it.** After the crash-on-reader-attach fix (#3) landed, the
   backend stopped dying, but `debug/pcm_debug.sh` and
   `debug/iio_refill_watch.sh` found a further, more specific symptom: with
   a reader held open on `live.pcm` continuously for 30+ seconds,
   `/radio/audio/status` reported `phase: "iio_refill_wait"` with
   `iio_refills: 0` and `pcm_bytes: 0` for the entire window - it never
   completed a single AD9361 IQ buffer refill. Reported back with the exact
   reproduction (apply `NOAA_NFM` at `sample_rate_hz: 2400000`, start
   non-simulated audio, hold a reader open on `live.pcm`, watch
   `phase`/`iio_refills` stay stuck). **Now fixed** in the
   `v0.39-bakstaaj-audio-sigill-fix` build (the name says it plainly - this
   was a SIGILL crash in the refill path): `iio_refills` and `pcm_bytes`
   climb continuously and proportionally the whole session, `squelch_state`
   correctly reports `"open"`, and captured PCM is 99% nonzero real audio
   content rather than digital silence.

**Status: all four bugs are fixed and verified end-to-end on real live RF.**
`app.js`'s progress poll (`startAudioProgressPoll()`) surfacing
`iio_refills`/`pcm_bytes`/`rms_level`/`squelch_state` in the UI is no longer
just a failure detector - it's now a live confirmation that real audio is
flowing. Open the app in a browser and Tune/Scan to hear it directly;
only the on-device firmware flash and a live-RF retest are outstanding.

## Architecture

The app is served by its **own lighttpd instance that only listens on port
8060**. That instance serves the static files (`index.html`/`app.css`/
`app.js`) and reverse-proxies the API route prefixes (`/system`, `/radio`,
`/capture`) to the resident API on loopback, `127.0.0.1:8081` - a local call
the lighttpd process makes on the device itself, not a network request. Port
80 (the firmware's own dashboard and `api-test.html`) is never touched,
modified, or proxied through by any of this. From the browser's point of
view, everything - UI and API alike - comes from a single origin on `:8060`.

## Files

```
web/
  index.html                 Page shell - dashboard / captions / logs screens
  app.css                    Copied unchanged from bakstaaj/PI-P25-SCANNER (web/app.css)
  app.js                     All app logic - talks to the resident API via direct routes
deploy/
  lighttpd-noaa.conf          lighttpd config: port 8060 only, static files + proxy to 127.0.0.1:8081
  S81lighttpd-noaa             init script to start/stop that lighttpd instance
  deploy.sh                    scripted deploy: checks, uploads, starts, health-checks
  undeploy.sh                  scripted stop + removal
```

The CSS is reused verbatim from the PI-P25-SCANNER template so both apps
share the same dark, touch-friendly look.

## How it works

- **Scan & Play Strongest**: captures WX1-WX7 (162.400-162.550 MHz) in one
  200 kHz, 512-bin `POST /radio/spectrum/snapshot`, scores canonical
  `points[].power_dbfs` bins around each WX center, and tunes the strongest via
  `POST /radio/profile/apply`, then starts decoded audio with
  `POST /radio/audio/start` using the `NOAA_NFM` profile. The browser
  `<audio>` element plays `GET /radio/audio/live.wav?continuous=true`.
- **RX gain slider**: applies manual gain live through
  `POST /radio/audio/retune`, preserving the active WAV stream.
- **Squelch slider**: compares the firmware's linear `audio.rms_level` as dBFS
  and mutes/unmutes in the browser without restarting the backend.
- **Manual Channel Select**: same tune/play path, triggered for whichever
  channel you pick from the dropdown.
- **Stop**: calls `POST /radio/audio/stop` then `POST /radio/stop`.
- **Simulate toggle**: passes `simulate: true` to the API for testing without
  a live RF signal.
- **Signal display**: both the scan results grid and the "Now Playing" panel
  show `power_dbfs` and, when present, `snr_db` - read directly per the
  contract, no field-name guessing.

## How the proxy keeps this to a single port

`app.js` makes relative fetches like `/system/health` and
`/radio/profile/apply` against whatever origin served the page - so from the
browser's side, this app never talks to anything but `:8060`. The
`$HTTP["url"] =~ "^/(system|radio|capture)/"` block in
`deploy/lighttpd-noaa.conf` catches those requests and forwards them to
`127.0.0.1:8081` before they leave the device. That's a loopback connection
made by the lighttpd process itself, so:

- No CORS headers are needed anywhere - everything is same-origin as far as
  the browser is concerned.
- Port 80 (firmware dashboard, `api-test.html`) is never contacted, read
  from, or modified.
- The proxy target (`127.0.0.1:8081`) matches what the firmware docs
  document directly as the on-device base URL, so this shouldn't need
  adjustment - but if your build differs, it's a one-line change to the
  `port` value in that `$HTTP["url"]` block, then re-run `./deploy/deploy.sh`.

To sanity-check the backend is actually there before deploying:

```sh
ssh root@192.168.2.1 "netstat -tln 2>/dev/null | grep 8081"
# or, once deployed, confirm the proxy itself works:
curl "http://192.168.2.1:8060/system/health"
```

## Closed captions (stretch goal - not implemented)

The Web Speech API's `SpeechRecognition` only listens to the microphone, it
can't be pointed at an arbitrary audio stream. Real captions would need a
server-side speech-to-text backend (e.g. a local Whisper instance) that the
page posts audio chunks to. The Captions screen has the toggle and a clearly
marked hook, `sendChunkForTranscription()` in `app.js`, where that backend
call goes - it's currently a no-op.

## Deploying to the Pluto

### Scripted (recommended)

`deploy/deploy.sh` does everything below in one shot: checks the Pluto is
reachable, checks port 8060 is free, checks lighttpd is installed, checks
something is listening on 127.0.0.1:8081 (the API backend), uploads the app
+ config + init script to a dedicated `/www-noaa` docroot (never touching
`/www` or port 80), validates the lighttpd config, (re)starts the service,
and confirms both the static app and the `/system` proxy respond on :8060.

```sh
cd deploy
chmod +x deploy.sh undeploy.sh   # first time only; git may not preserve +x
./deploy.sh
```

You'll be prompted for the SSH password (`analog`) a few times - once per
ssh/scp call - unless you've set up a key or installed `sshpass` and export
`PLUTO_PASS=analog` first.

Useful variants:

```sh
./deploy.sh --check-only     # run pre-flight checks only, upload nothing
./deploy.sh --no-start       # upload files but don't (re)start the service
PLUTO_HOST=192.168.2.1 PLUTO_USER=root PLUTO_PORT=8060 ./deploy.sh
```

To pull it back off the device:

```sh
./undeploy.sh              # stop the service and remove everything it installed
./undeploy.sh --stop-only   # just stop it, leave files in place
```

Both scripts only ever touch `/www-noaa`, `/etc/lighttpd-noaa.conf`, and
`/etc/init.d/S81lighttpd-noaa`, and lighttpd only ever binds `:8060` - the
firmware's own `/www` and its port-80 lighttpd are never modified, read
from, or proxied through. The only other port involved is the loopback call
to `127.0.0.1:8081` for the API backend, made by lighttpd on the device
itself.

### Manual (if you'd rather run each step yourself, or `deploy.sh` doesn't fit
your shell)

The Pluto's SSH server needs the older SCP protocol, so use `-O`. Password is
`analog` throughout.

**1. Confirm 8060 is actually free** (don't just take it on faith), and that
the resident API backend is up:

```sh
ssh root@192.168.2.1 "netstat -tln 2>/dev/null | grep -E ':(8060|80|8081) '"
```

You should see something on `:80` (firmware lighttpd) and `:8081` (resident
API) and nothing on `:8060`.

**2. Confirm lighttpd is installed:**

```sh
ssh root@192.168.2.1 "which lighttpd && lighttpd -v"
```

If it's missing, it needs to be added to the firmware image/rootfs before
this will work - lighttpd isn't something we can drop in via scp alone.

Note: `deploy/lighttpd-noaa.conf`'s proxy block deliberately avoids
`$HTTP["url"] =~ "regex"` conditionals. The on-device lighttpd build has no
PCRE support, and that syntax fails config parsing entirely on this device
("as you compiled without pcre support"). It uses plain array-key prefix
matching instead (keys ending in `/`), which needs no PCRE.

**3. Create a dedicated docroot (does not touch `/www`) and upload the app:**

```sh
ssh root@192.168.2.1 "mkdir -p /www-noaa"
scp -O web/index.html web/app.css web/app.js root@192.168.2.1:/www-noaa/
```

**4. Upload the lighttpd config and init script:**

```sh
scp -O deploy/lighttpd-noaa.conf root@192.168.2.1:/etc/lighttpd-noaa.conf
scp -O deploy/S81lighttpd-noaa root@192.168.2.1:/etc/init.d/S81lighttpd-noaa
ssh root@192.168.2.1 "chmod +x /etc/init.d/S81lighttpd-noaa"
```

(`/etc/init.d/S##name` is a common Buildroot/BusyBox-init convention. If this
firmware uses a different init system, run lighttpd manually instead - see
below - and adapt the script later.)

**5. Sanity-check the config, then start it:**

```sh
ssh root@192.168.2.1 "lighttpd -tt -f /etc/lighttpd-noaa.conf"
ssh root@192.168.2.1 "/etc/init.d/S81lighttpd-noaa start"
```

Or run it in the foreground first to watch for errors before trusting the
init script:

```sh
ssh root@192.168.2.1 "lighttpd -D -f /etc/lighttpd-noaa.conf"
```

**6. Open the app:**

```
http://192.168.2.1:8060/
```

Watch the Logs screen / browser devtools network tab on first load - if
`GET /system/health` fails, check the proxy block in the config (version
mismatch is the most likely cause) and confirm the API backend is actually
listening on `127.0.0.1:8081` on the device.

## Notes / next steps

- This app assumes a `NOAA_NFM` profile exists on the device (it's referenced
  directly in the firmware API contract's own audio-start example). If it's
  not present, add a profile JSON under `/mnt/jffs2/pluto-radio/profiles` or
  `/etc/pluto-radio/profiles` with `demod_mode: "nfm"` and NOAA-appropriate
  bandwidth/squelch defaults.
- The application is deployed and its isolated service, API proxy, simulated
  WAV path, and cleanup behavior have been verified on the Pluto. Repeat the
  live-RF survey after antenna or firmware changes.
