# Firmware bug report: AD9361 `ensm_mode` gets permanently stuck at "alert" after repeated retune/reconnect cycles

**Firmware version tested:** `device-fw v0.39-bakstaaj-audio-sigill-fix` / `hdl 065c` / `buildroot e21f-dirty` / `linux f3da3-dirty` / `u-boot-xlnx 3df0-dirty`

**Reporter's setup:** ADALM-Pluto running the custom firmware from `bakstaaj/pluto_fw_bakstaaj`, accessed via the documented `firmware-api-contract.md` HTTP API (through a dedicated lighttpd instance on port 8060, proxying to the resident `pluto-radio-api` on `127.0.0.1:8081`).

---

## Update: the ~8% residual shortfall below is now explicitly documented as expected behavior, not a defect

A subsequent contract revision added explicit language confirming the finding in the addendum below is expected, not a bug: "`audio_rate_hz`... is the PCM format rate written into the stream, not a hard real-time minimum delivery guarantee over HTTP, USB Ethernet, or the browser media pipeline... Browser clients should treat continuous audio as a real-time stream with normal embedded-device jitter. For smooth playback, start `/radio/audio/live.wav?continuous=true`, build an initial playback buffer, and use application-side de-jitter/reconnect handling. The firmware exposes `pcm_measured_rate_hz` so clients can warn or recover if sustained delivery falls materially below the declared PCM rate, but the contract does not promise that every wall-clock interval will deliver at least 48,000 samples per second."

This matches the app-side mitigation already built (client-side prebuffer) almost exactly, and adds one more recommended piece we hadn't implemented: using `pcm_measured_rate_hz` for client-side detection. Added - the app's audio status poll now tracks consecutive under-rate samples and surfaces a passive "feed pacing slow, buffering may occur" UI hint (not an error) after 2 consecutive polls (~6s) below 70% of the declared rate. No firmware-side action needed for this one; closing it out as resolved-by-design.

## Addendum: residual ~8% PCM under-delivery (much improved, not fully closed) — app-side mitigation in place

With `continuous=true` restored (see correction below), real-usage testing surfaced a smaller, non-repeating version of the original under-delivery symptom: audio plays cleanly, then buffers/gaps once around ~20s in, then recovers and continues normally without repeating on a fixed cycle.

Isolated via direct curl (bypassing the browser/app entirely): a 40-second continuous `live.wav?continuous=true` capture with byte-size polled every 2s showed smooth, uninterrupted growth for the entire window - no flatline, no dropped connection, `curl` only stopped because `--max-time 40` was reached (`Exit 28`, expected). So this is not a connection stall. The actual measured throughput over the steady-state portion of that capture (t=2s to t=36s): 3,010,560 bytes over 34s ≈ 88.5 KB/s, against a declared rate of 48000 Hz × 2 bytes/sample = 96 KB/s - **≈92% of nominal**. A mid-capture `/radio/audio/status` check showed a healthy running session throughout (`state: "running"`, `phase: "streaming"`, `squelch_state: "open"`, real `rms_level`), so the backend itself reports nothing wrong.

This is a much smaller version of the previously-reported-and-fixed PCM reader under-delivery defect (that one measured ~40% of nominal; this is ~92%). A sustained ~8% shortfall is enough to slowly drain a player's buffer and eventually force one rebuffer, without repeating rapidly, which matches what's being seen.

**App-side mitigation applied** (not a firmware fix, since nothing app-side can restore the missing ~8% of data): the web app now waits for a ~4-second client-side prebuffer before starting playback (bounded by a 6-second max-wait fallback), and treats a mid-playback stall as an expected, self-recovering "Buffering (stream pacing, will resume)" state in the UI rather than an error. This pushes the first stall further out and reduces how often subsequent ones happen, but does not eliminate them on long sessions, since the underlying shortfall is still present. If gaps remain frequent enough to be disruptive, the planned next step is a full rewrite of the playback path using `live.pcm` fetched directly and scheduled through the Web Audio API with an explicit multi-second client-side ring buffer, fully decoupling playback timing from network delivery jitter - a larger change, held in reserve unless the current mitigation proves insufficient.

**Suggested area to investigate (optional, since this is a big improvement over the original defect):** whether the remaining ~8% gap between `input_sample_rate_hz`/`processing_sample_rate_hz` (520999) and the final `audio_rate_hz` (48000) - a non-integer ~10.854:1 ratio - has some inherent resampling/decimation overhead that accounts for the shortfall, versus it still being a reader/FIFO-drain pacing issue like the original defect.

---

## Correction to the addendum below: not a firmware bug — the contract upload that prompted it was stale/cached

The addendum immediately below was written against an upload of `firmware-api-contract.md` that turned out to be stale cached content, not the actual current contract (confirmed by re-uploading the identical file under a new name and getting genuinely different content back - a recurring upload-caching issue in this environment, not a firmware issue). The genuinely current contract explicitly documents the exact 2.0s-bounded-by-default behavior found below as intentional:

> "When `seconds` is omitted, current firmware returns a bounded default clip. In the tested build this default is approximately 2 seconds. Browser audio elements that need long-lived playback must explicitly request continuous streaming with `/radio/audio/live.wav?continuous=true` or `/radio/audio/live.wav?seconds=0`."

So the 2.0-second byte-math reproduction below is still an accurate, useful confirmation that the implementation matches the (correct, current) docs - it's just not a defect. The app has been reverted to sending `continuous=true` on every `live.wav` request, which resolves the play/buffer/gap/repeat symptom that prompted this investigation. No firmware-side action needed for this one. Leaving the original writeup below for the record/reproduction detail.

## Addendum (newest build): `live.wav` regression — contract now documents "continuous by default", but the actual response is still hard-capped at exactly 2.0 seconds

Tested against the newest firmware build/contract revision. This build's `firmware-api-contract.md` changed the documented default behavior of the audio streaming endpoints:

> "When `seconds` is omitted, the HTTP audio stream stays open continuously until the client disconnects or the backend stops. Supplying `seconds=1..10` keeps the older bounded response behavior for snapshot-style consumers."

This is a reversal from the prior build's documented (and confirmed-correct-at-the-time) behavior, where continuous mode required an explicit `continuous=true`/`seconds=0` query param and plain requests were bounded by default. The app was updated to match — `continuous=true` was dropped from the `live.wav` request per this new doc. In real use, this produced the same "plays ~1-2s, buffers, gap, repeats" symptom the app has hit before.

### Reproduction (curl only, no app/browser involved)

Environment: `BASE=http://192.168.2.1`, session started via:

```
POST /radio/audio/start {"profile":"NOAA_NFM","frequency_hz":162550000,"squelch_db":-58,"gain_control_mode":"manual","gain_db":60}
```

Response confirmed a real running session (`backend: "external"`, `phase: "streaming"`, `pid` present).

**Capture 1** — plain request, no query params, `--max-time 6`:

```
curl -v -o /tmp/livecheck.wav --max-time 6 "http://192.168.2.1/radio/audio/live.wav"
```

Response headers: `HTTP/1.1 200 OK`, `Transfer-Encoding: chunked` (no `Content-Length`, consistent with the documented unbounded/chunked contract). Final file: **192044 bytes**.

**Capture 2** — same request, `--max-time 15`, with a mid-capture `/radio/audio/status` check at t=8s:

Mid-capture status showed the session still healthy and actively producing: `state: "running"`, `phase: "streaming"`, `squelch_state: "open"`, `rms_level: 0.055`, `iio_refills` climbing (3031 → 7499 between the two captures), `pcm_bytes` climbing (2287392 → 5659754). Final file size: **192044 bytes** — identical to Capture 1, despite the longer `--max-time` window.

**Capture 3** — same request, `--max-time 20`, with `stat -c%s` polled every 2 seconds:

```
t=1x2s: 176128 bytes
[1]+  Done   curl ... (process exited on its own, well before the 20s --max-time)
t=2x2s: 192044 bytes
t=3x2s through t=10x2s: 192044 bytes (unchanged)
```

The `curl` process exits cleanly on its own around t≈3-4s — the server actively closes the connection, it does not hang. All three independent captures land on the exact same byte count.

### Root cause: the response is still capped at exactly 2.0 seconds of audio, not actually continuous

`192044 − 44` (standard WAV header) `= 192000` data bytes `÷ 2` bytes/sample (`pcm_s16le`) `= 96000` samples `÷ 48000 Hz` (`audio_rate_hz`) `= 2.0` seconds exactly, every time.

This is the old `seconds=2` default bounded-snapshot duration — the same default that existed before "continuous by default" was ever documented. The response correctly advertises itself as chunked/unbounded at the HTTP layer (`Transfer-Encoding: chunked`, no `Content-Length`), so a client has no way to detect in advance that the server intends to close the connection after 2.0s. Only the deterministic byte count on close reveals the cap.

Net effect: **the doc's "continuous by default" behavior does not match the running implementation.** The server still enforces a hard 2-second cap on `live.wav` regardless of the `seconds` param being omitted, then closes the connection — which is indistinguishable, from a naive client's perspective, from a real stream simply ending. This directly reproduces the reported "play ~1-2s, buffer, gap, repeat" symptom: the browser's `<audio>` element plays the 2s clip, the connection closes, the element's `ended` handler reconnects, and the cycle repeats indefinitely.

### Suggested areas to investigate

- Whether the server-side default for `seconds` (when omitted) is still hardcoded to `2` somewhere in the `live.wav`/`live.pcm` handler, left over from before the contract text was updated to describe unbounded-by-default behavior.
- Whether `Transfer-Encoding: chunked` is being set unconditionally for `live.wav`/`live.pcm` regardless of whether the underlying response is actually bounded or unbounded — if so, that's a separate, smaller doc/implementation mismatch worth fixing alongside the main one, since a chunked response with a hard byte cap is misleading to clients that reasonably expect chunked-without-`Content-Length` to mean "keeps going."
- Given the previous build's `continuous=true`/`seconds=0` opt-in mechanism was confirmed working, whether that mechanism (or equivalent) is still present/functional in this build as a workaround while the default-behavior regression is fixed. (Not yet retested against this specific build — happy to confirm on request.)

### Client-side context

The app has been updated to omit `continuous=true` per this build's contract, since it's no longer a documented parameter and the doc states plain requests are unbounded by default. Given this finding, we may need to reintroduce an explicit opt-in param (if one still exists in this build) as a temporary workaround, or fall back to the existing snapshot-reconnect-with-fallback logic already in the app, until this is fixed firmware-side.

---

## Addendum (latest build): app-side issues all resolved; PCM reader under-delivery confirmed still present (in progress per firmware team)

With this build, every previously-reported app-blocking issue is now confirmed fixed or worked around:

- ENSM-stuck (`ensm_mode=alert` / `rx_chain_not_streaming`) - fixed, confirmed via full endurance stress test (71 cycles, 12 retunes, 5 minutes, zero degradation).
- State JSON file corruption (`invalid_state_json`) under rapid retuning - fixed, same stress test, `health_http=200` on every check.
- `live.wav` bounded-by-default behavior - now correctly documented (`continuous=true` / `seconds=0` for unbounded, `seconds=1..3600` otherwise) and implemented app-side.
- New `POST /radio/audio/retune` endpoint adopted app-side for in-place frequency/gain changes without restarting the backend, per the contract's explicit guidance not to manually sequence stop/apply/start for ordinary retunes.
- Our own `:8060` app lighttpd proxy could not relay `continuous=true` responses at all (0 bytes received, indefinite hang) because it only loads the classic/legacy `mod_proxy` module, which fully buffers backend responses before forwarding - incompatible with a deliberately-never-completing response. Worked around app-side by pointing only the audio streaming URL at port 80 (confirmed via `curl -v`: `HTTP/1.1 200`, `Transfer-Encoding: chunked`, real continuously-arriving bytes), while every control-plane call stays on the app's own `:8060` proxy. This is an app-side workaround, not a firmware bug, but noting it here in case other app builders hit the same thing with a similarly minimal lighttpd build.

**RESOLVED as of the next firmware build after this one.** The PCM reader under-delivery defect (originally reported by the firmware team: 20ms fixed-interval polling too coarse for 48kHz PCM) was still measurably present in the build tested above (~9.5k samples/s against a declared 48kHz rate, occasional audible gaps correlating with `audio.phase=iio_refill_wait`). Retested against the next firmware build with the `select()`-driven reader landed: audio is now consistently gapless in real browser use, no more audible stalls. This closes out every issue tracked in this document - ENSM-stuck, state-file corruption, `continuous=true` behavior, the app's own proxy-buffering workaround, and now the reader-rate defect are all confirmed fixed/resolved.

---

## Addendum (firmware `v0.39-2-g7e62-dirty`): ENSM-stuck and state-corruption bugs both confirmed fixed; two new/separate findings from the firmware team

Re-ran the full stress-test suite (`endurance_reconnect_test.sh`, 5 minutes, 71 cycles, 12 retunes across all 7 NOAA channels) against `device-fw v0.39-2-g7e62-dirty`. **Both previously-reported bugs are confirmed fixed**: `health_http=200` on every single check (no `invalid_state_json` recurrence), and no ENSM-stuck/silent-audio state at any point - real signal with naturally varying peak amplitude (1600-3800) throughout.

Two new, separate findings surfaced after that, both confirmed directly by the firmware team while reproducing this app's remaining symptom ("audio plays ~1s, goes silent/buffering ~1s, repeats"):

### 1. `live.wav` requires an explicit `continuous=true` (or `seconds=0`) query param - it is not the default

The architecture doc states "When `seconds` is omitted, the HTTP audio stream stays open continuously until the client disconnects." In practice, plain `GET /radio/audio/live.wav` (no query params) returns a bounded snapshot (~0.8s, fixed `Content-Length`, confirmed via `curl -v`) regardless of `seconds` being present or absent. Continuous mode is opt-in via `continuous=true` (or `seconds=0`), not the documented default. The docs should be updated to reflect that omitting `seconds` alone is not sufficient - a client must explicitly request continuous mode.

App-side, this is a one-line fix (request `live.wav?continuous=true`) and has already been applied.

### 2. Real firmware defect: PCM reader under-delivers relative to the declared sample rate (confirmed and being fixed by the firmware team)

Independent of the query-param issue above, the firmware team's own 10-second capture showed the stream delivering only **19.2 ksamples/s while declaring 48 kHz** - roughly 40% of the advertised rate. Root cause (per the firmware team): the API's FIFO reader loop (both the HTTP and CLI stream paths) sleeps for a fixed 20ms whenever a small FIFO write isn't immediately ready, which is far too coarse a polling interval to keep up with 48kHz PCM production happening in small bursts. This causes the reader to fall behind and catch up in bursts rather than draining smoothly, which is consistent with the "plays ~1s, stalls ~1s, repeats" symptom reported from the browser.

Fix in progress per the firmware team: replacing the fixed-interval polling sleep with `select()`-driven reads and a larger drain size in both stream paths, keeping the existing API contract (no client-visible changes expected beyond the underlying data finally matching the declared rate). This requires a firmware rebuild, not just a config/profile change.

**Status: waiting on that firmware rebuild before re-testing gapless playback end-to-end.** The `continuous=true` fix is necessary but not sufficient on its own - continuous mode just means the same under-delivering data arrives as one long connection instead of repeated bounded snapshots, so the stutter would still be audible (just without the additional per-snapshot reconnect overhead) until the reader-rate defect itself is fixed.

---

## Addendum (next firmware build): original ENSM fix confirmed working, but a new regression appeared under the same stress test

A subsequent firmware build added exactly the fixes suggested below: `POST /radio/audio/start` now explicitly drives the AD9361 through `sleep -> fdd` before starting the backend, and cross-checks `audio.state=running` against `ensm_mode=alert` to force `audio.state=error` with `last_error.code=audio_ensm_alert`. `live.wav`/`live.pcm` were also documented as streaming continuously by default when `seconds` is omitted.

**Good news:** the `sleep -> fdd` reset is visibly working. A `/radio/profile/apply` response's `writes` array now shows the explicit transition:

```json
{"attr": "ensm_mode", "status": "ok", "value": "sleep"},
{"attr": "ensm_mode", "status": "ok", "value": "fdd"},
{"attempt": 1, "attr": "ensm_mode", "status": "observed", "value": "fdd"}
```

and real audio was confirmed flowing (`rms_level: 0.0122`, `ensm_mode: "fdd"`, `squelch_state: "open"`) after a fresh retune, which matches the intended fix.

**Two new issues found while re-running the same `endurance_reconnect_test.sh` stress test (repeated `live.wav` reconnects every ~2-6s, retuning to a new frequency every ~15-18s, for several minutes):**

### 1. `live.pcm`/`live.wav` are not actually unbounded/continuous in practice

Despite the architecture doc stating streams "stay open continuously until the client disconnects or the backend stops" when `seconds` is omitted, observed behavior was still a fixed `Content-Length` per request (e.g. `Content-Length: 48032` on `live.pcm`, ~0.5s of audio) that completed and closed on its own well within a generous `--max-time`. This is fine functionally (bounded reads still worked), but doesn't match the documented "continuous by default" behavior — worth clarifying whether this is intentional (e.g. a default bounded duration still applies unless a client does something specific to request the unbounded mode) or a gap in the implementation.

Separately, the very first `live.pcm` request after starting a fresh session took over 5 seconds to return any bytes at all (a `--max-time 5` attempt returned 0 bytes / no response, not even headers; a subsequent `--max-time 20` attempt succeeded, taking about 2 seconds before headers arrived). Worth checking whether there's a startup delay before the stream is ready to serve, since a client using a short timeout here would see a false failure.

### 2. State JSON file corruption under rapid retuning → cascading 500 errors across the whole API

After enough retune cycles in the stress test, `/system/health` began returning:

```json
{"ok": false, "error": "invalid_state_json", "message": "Extra data: line 2 column 1 (char 693)", "details": {}}
```

"Extra data" at the start of a second line strongly suggests two JSON documents got concatenated into one state file — i.e. a write was not properly truncated/atomic and a second write landed on top of (or after) a previous one, rather than fully replacing it.

This also caused `/radio/audio/live.wav` to fail with `HTTP 500` and the same JSON error body (confirmed via `curl -v`: `Content-Type: application/json`, 113-byte body, instead of WAV data) — meaning whatever endpoint handler serves `live.wav` also depends on reading this same state file, and a corruption there cascades into total stream failure, not just a health-check cosmetic issue.

Once this started, `/system/health` calls alternated unpredictably between `200` and `500` for the remainder of the run, and after a certain point (~150 seconds into the test) `live.wav` never recovered for the rest of the test window (every subsequent cycle failed to parse as valid WAV — "file does not start with RIFF id").

This looks like an early sign of the same class of bug reported earlier in this document: this build's very first `/system/health` call after a fresh redeploy (before any stress testing at all) already showed a related, distinct one-time error:

```json
{"error": "internal_error", "message": "[Errno 2] No such file or directory: '/var/run/pluto-radio/audio.tmp' -> '/var/run/pluto-radio/audio.json'", "ok": false}
```

That's the write-temp-then-rename pattern (`audio.tmp` -> `audio.json`) failing because the temp file didn't exist at rename time — consistent with a race between two writers, or a writer being interrupted/restarted mid-write. The new `sleep -> fdd` fix likely increased how often this state file gets written per retune (each retune now does more state transitions), which would explain why this race became much easier to hit under the same stress test that previously (on the prior build) reliably reproduced the ENSM-alert bug instead.

**Recovery:** a physical power cycle resolved this (consistent with `/var/run` being a tmpfs recreated at boot, so the corrupted on-disk file itself is gone after a reboot — this is not something a `/radio/audio/stop`+`/radio/stop`+restart cycle was tested against this time, since the state file corruption affects `/system/health` itself, not just the audio session).

**Suggested fix:** make the state-file write path (whatever writes `/var/run/pluto-radio/*.json`, presumably via a temp-file-then-rename pattern) safe under concurrent/rapid successive writes — e.g. a lock around the write-then-rename sequence, or ensuring each writer uses a uniquely-named temp file before the atomic rename so two near-simultaneous writers can't clobber the same temp file mid-write.

## Summary

After enough repeated retunes (`/radio/profile/apply`) and/or repeated open/close cycles of `/radio/audio/live.wav`, the AD9361's `ensm_mode` (visible in `/system/health` under `iio.ensm_mode`) gets stuck at `"alert"` instead of returning to `"fdd"` (the active-receive mode) after a retune. Once this happens:

- `/radio/audio/status` and `/system/health` continue to report **normal-looking state** — `audio.state: "running"`, `audio.phase: "iio_refill_wait"`, and `audio.iio_refills` / `audio.pcm_bytes` continue climbing as if audio is flowing.
- In reality, **zero real signal is present** — captured PCM (both `/radio/audio/live.pcm` and `/radio/audio/live.wav`) is 100% zero-valued samples.
- A full, correctly-sequenced recovery attempt via the API — `/radio/audio/stop` → `/radio/stop` → `/radio/profile/apply` → `/radio/audio/start` — does **not** recover it. `ensm_mode` remains `"alert"` even after this full cycle reports `audio.state: "running"` with a fresh PID.
- **Only a physical power cycle of the Pluto has been observed to clear this.**

This means the API surface currently has no way to detect or recover from this state — a client that only reads `audio.state`/`audio.phase` (as the reference app does) has no signal that anything is wrong, since those fields look identical to the healthy case.

## Impact

Any client (our web app, or presumably any other client of this API) that stays running for more than a few minutes and retunes/reconnects periodically will eventually hit total, silent RX failure that looks like a healthy running session from the API's perspective, and that only a physical power cycle can fix.

## Reproduction

All of the following was done directly via `curl` against the documented HTTP API, with no browser or app involved, to rule out anything client-side.

### Environment / helper values used throughout

```
BASE=http://192.168.2.1:8060
PROFILE=NOAA_NFM
GAIN_DB=60
SAMPLE_RATE_HZ=2400000
GAIN_CONTROL_MODE=manual
SQUELCH_DB=-90   (wide open, to rule out squelch gating)
```

### Step 1 — confirm a clean baseline works

```
POST /radio/audio/stop
POST /radio/profile/apply  {"profile":"NOAA_NFM","frequency_hz":162550000,"gain_control_mode":"manual","gain_db":60,"sample_rate_hz":2400000}
POST /radio/audio/start    {"profile":"NOAA_NFM","frequency_hz":162550000,"simulate":false,"squelch_db":-90,"gain_db":60,"gain_control_mode":"manual"}
GET  /radio/audio/live.wav  (or live.pcm)
```

Immediately after a power cycle, this reliably produces real audio: peak amplitudes observed up to ~30464/32767, with 98-99.7% of samples nonzero across many repeated tests. `iio.ensm_mode` reads `"fdd"` at this point.

We independently confirmed each of the following scenarios in isolation was **clean** (no failure):

- A single retune to a second frequency right after the first (`retune_regression_test.sh`) — clean both times.
- Two overlapping/concurrent readers on `live.wav` at once (`concurrent_reader_test.sh`) — both readers got clean real audio, and a subsequent single read afterward was still clean.
- A reader still attached to the *old* session's `live.wav` at the exact moment a retune happened underneath it (`reader_during_retune_test.sh`) — the new frequency still came back clean afterward.
- Aggressive background `/system/health` polling (as fast as possible, no delay) running continuously through 5 retunes in a row (`health_poll_race_test.sh`) — all 5 retunes stayed clean, ruling out simple SPI-bus read/write contention.
- A **full** `/radio/audio/stop` + `/radio/stop` (not just `/radio/audio/stop`) followed by a retune (`radio_stop_retune_test.sh`) — still clean.

### Step 2 — the actual trigger: repeated retune + live.wav reconnect churn over time

The one scenario not covered above is sustained, repeated cycling: reconnecting to `live.wav` roughly every 1-3 seconds continuously (matching what a real `<audio>` element does against this API, since `live.wav` serves a bounded snapshot rather than a true continuous stream — see note below) while also retuning to a new frequency periodically.

Script: `endurance_reconnect_test.sh` — reconnects to `live.wav` every ~2-3s, retuning to the next of 7 NOAA channels every 6 cycles (~15-18s), for up to 5 minutes, capturing full diagnostics at the first sign of degradation.

**Actual failure observed** at cycle 12 (~28 seconds in, on the *second* retune of the run, following 11 prior `live.wav` open/close cycles plus 1 prior retune):

```
-- retuning to 162425000 Hz at cycle 12
t=28s cycle=12 freq=162425000: 0 samples in data chunk (health_http=200)
  iio: ensm_mode=alert gain_mode_ch0=manual hwgain_ch0=60.000000 dB rx_lo=162424998
  audio: state=stopped phase=iio_refill_wait last_error=None restart_count=0
```

Every cycle after this stayed silent for the remainder of the run (0% nonzero samples; several cycles even failed to parse as valid WAV/RIFF at all, suggesting a truncated/corrupt response during the failure window):

```
t=35s cycle=18 freq=162450000: 3114 samples (0.06s), 0.0% nonzero, peak=0
t=39s cycle=19 freq=162450000: 38750 samples (0.81s), 0.0% nonzero, peak=0
...
t=63s cycle=28 freq=162475000: 29245 samples (0.61s), 0.0% nonzero, peak=0
```

Note `rx_lo=162424998` — 2 Hz off the requested 162425000 Hz, likely just normal PLL rounding, included here for completeness in case it's relevant.

### Step 3 — recovery attempt via the API alone (failed)

With the session still in the stuck state above, a **correctly-formed** stop/restart cycle was issued (note: our first attempt at this used bodyless `curl -X POST` calls with no `-d`, which this API rejects with `411 Length Required` — worth flagging separately, see below — so this is the corrected version with an explicit empty body):

```
POST /radio/audio/stop   (empty body)   -> confirmed: audio.state became "stopped", pid became null
POST /radio/stop          (empty body)
sleep 3
POST /radio/profile/apply {"profile":"NOAA_NFM","frequency_hz":162550000,"gain_control_mode":"manual","gain_db":60,"sample_rate_hz":2400000}
                          -> all register writes reported status:"ok"
POST /radio/audio/start  {"profile":"NOAA_NFM","frequency_hz":162550000,"simulate":false,"squelch_db":-90,"gain_db":60,"gain_control_mode":"manual"}
                          -> confirmed: audio.state became "running" with a fresh pid (1284)
GET  /system/health
```

Result: **`ensm_mode` was still `"alert"`** even though `audio.state` was genuinely `"running"` with a brand-new PID and all profile-apply writes reported success. The stop was verifiably real (state transitioned to `"stopped"`/`pid:null` in between), so this rules out "the stop never actually happened" as an explanation — the ENSM state machine itself did not reset even though the audio backend process was cleanly torn down and restarted.

Only a physical power cycle of the device was found to clear this and restore `ensm_mode: "fdd"` with real audio.

## Secondary finding (separate, but discovered during this investigation)

Bodyless `POST` requests (no request body at all) to `/radio/audio/stop` and `/radio/stop` are rejected with `411 Length Required` by the server unless the client explicitly sends `Content-Length: 0` (e.g. `curl -X POST -d ''`). Plain `curl -X POST` with no `-d` flag does not automatically send a `Content-Length` header and gets a `411`. This is minor compared to the main issue, but worth confirming whether that's intended behavior for endpoints that otherwise appear to take no body — it caused us to initially believe a recovery attempt had run when it silently 411'd instead.

## Suggested areas to investigate

- Whatever internal handler is responsible for transitioning `ensm_mode` back to `fdd` after `/radio/profile/apply` — does it have a failure path that leaves the ENSM state machine in `alert` without surfacing an error?
- Whether repeated retunes and/or repeated FIFO-reader attach/detach cycles (from repeated `live.wav`/`live.pcm` opens) leak a resource (fd, lock, thread, or an internal reader-count) that eventually causes a subsequent retune's ENSM transition to silently fail.
- Whether `/radio/audio/status`/`/system/health` could cross-check `iio.ensm_mode` against the expected active-receive mode and surface `audio.state: "error"` with a real `last_error` in this case, rather than reporting `"running"` while the RF chain is actually dead — this would let clients detect and at least report the condition instead of silently showing normal-looking telemetry.
- Separately, whether a full `/radio/audio/stop` + `/radio/stop` should include an explicit ENSM reset (e.g. cycling through `sleep` alert mode or similar) as part of its teardown, since the current implementation apparently doesn't reset it even on a full stop/restart.

## Client-side context (not a firmware issue, just useful background)

The reference web app currently reconnects to `/radio/audio/live.wav` roughly every 1-3 seconds during continuous playback, because that endpoint serves a bounded snapshot (a fixed `Content-Length`/`Content-Range` per request) rather than a genuinely continuous stream — confirmed via `curl -v` showing a fixed-size `200`/`206` response rather than `Transfer-Encoding: chunked`. This reconnect behavior is almost certainly what's driving the "repeated retune + reconnect churn" condition that triggers this bug in real usage within a few minutes. We're working around this on our end by detecting the stuck `ensm_mode` state in the app and by reducing how aggressively we reconnect, but the underlying `ensm_mode` recovery issue itself is a firmware-side fix.
