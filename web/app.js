// Pluto NOAA Weather Radio - browser app
// Talks to the resident radio API using direct logical routes, per the
// current firmware-api-contract.md, e.g.:
//   GET  /system/health
//   POST /radio/profile/apply
// There is no /cgi-bin wrapping and no ?path= query param in this firmware
// generation - each route is a real HTTP path.
//
// This file is intentionally dependency-free. Deployment model: this page is
// served by its own lighttpd instance on port 8060 (see
// deploy/lighttpd-noaa.conf). That lighttpd serves these static files and
// reverse-proxies the API route prefixes (/system, /radio, /capture) to the
// resident API on loopback (127.0.0.1:8081) - the same on-device base URL
// the firmware docs call out directly ("On-device applications should use
// the resident API directly with base_url=http://127.0.0.1:8081"). That
// proxy call is made locally by the lighttpd process on the device itself,
// not a browser request. Port 80 (the firmware's own dashboard/api-test.html,
// which proxies the same routes for external/browser use) is never touched.
//
// From here, every request is same-origin (relative to whatever host:8060
// this page was loaded from), so no CORS setup is needed.
//
// Audio session handling: /radio/audio/start is documented as idempotent
// only when profile/controls/backend mode all match the currently running
// session - a mode change is supposed to stop and relaunch the backend.
// Rather than rely on that detection lining up with intent, this app always
// calls /radio/audio/stop before every /radio/audio/start, and afterward
// checks /radio/audio/status's audio.backend value ("external" for live RF,
// "simulated_pcm" for simulate=true, "dry_run" for host validation) against
// what was actually requested. A mismatch there is exactly what produces
// total silence with no reported error, so it's surfaced directly in the UI.

(() => {
  "use strict";

  // Same-origin: the lighttpd instance serving this page also proxies the
  // API route prefixes, so a relative path is all that's needed.
  const API_ORIGIN = "";

  // Audio STREAMING specifically (live.wav/live.pcm) is the one exception -
  // it goes straight to port 80 (the firmware's own lighttpd), not our own
  // :8060 proxy. Confirmed via curl -v: our :8060 instance only loads the
  // classic/legacy lighttpd "mod_proxy" module (see deploy/lighttpd-noaa.conf),
  // which fully buffers the backend response before forwarding anything to
  // the client - fine for short JSON responses, but it means a genuinely
  // continuous (?continuous=true) audio stream just hangs forever with 0
  // bytes ever reaching the browser, since that response is designed to
  // never complete on its own. Port 80's lighttpd handles the same request
  // correctly (HTTP/1.1 200, Transfer-Encoding: chunked, real bytes
  // arriving continuously). All other control-plane calls (profile/apply,
  // audio/start, audio/status, etc.) are short-lived JSON and work fine
  // through :8060, so only the streaming URL itself needs to bypass it.
  // <audio src> playback doesn't require CORS for cross-origin embedding,
  // so this is safe despite being a different port than the page itself.
  const AUDIO_STREAM_ORIGIN = `http://${window.location.hostname}`;

  // Standard US NOAA Weather Radio (NWR) channels.
  const NOAA_CHANNELS = [
    { label: "WX1 - 162.400 MHz", hz: 162400000 },
    { label: "WX2 - 162.425 MHz", hz: 162425000 },
    { label: "WX3 - 162.450 MHz", hz: 162450000 },
    { label: "WX4 - 162.475 MHz", hz: 162475000 },
    { label: "WX5 - 162.500 MHz", hz: 162500000 },
    { label: "WX6 - 162.525 MHz", hz: 162525000 },
    { label: "WX7 - 162.550 MHz", hz: 162550000 },
  ];

  const NOAA_PROFILE = "NOAA_NFM";
  const SURVEY_SPAN_HZ = 200000;
  const SURVEY_BINS = 512;
  const CHANNEL_HALF_WIDTH_HZ = 8000;
  const SURVEY_CENTER_OFFSET_HZ = 12500;
  const FIRMWARE_SQUELCH_DISABLED_DB = -120;
  const SQUELCH_POLL_MS = 500;
  const SETTINGS_KEY = "pluto-noaa-radio-v1";

  // The firmware owns sample-rate, FIR, bandwidth, demodulation, and frequency
  // shift policy through the bundled NOAA_NFM profile. The current contract
  // documents its validated defaults, so this client sends only fields accepted
  // by /radio/profile/apply instead of carrying a second copy of clock/DSP policy.

  const el = (id) => document.getElementById(id);

  const els = {
    connectionStatus: el("connectionStatus"),
    dashboardSummary: el("dashboardSummary"),
    lastUpdated: el("lastUpdated"),
    menuBtn: el("menuBtn"),
    closeDrawerBtn: el("closeDrawerBtn"),
    drawer: el("drawer"),
    drawerBackdrop: el("drawerBackdrop"),
    navItems: Array.from(document.querySelectorAll(".nav-item")),
    screens: Array.from(document.querySelectorAll(".screen")),

    scanBtn: el("scanBtn"),
    stopBtn: el("stopBtn"),
    tuneBtn: el("tuneBtn"),
    channelSelect: el("channelSelect"),
    squelchInput: el("squelchInput"),
    squelchValue: el("squelchValue"),
    gainInput: el("gainInput"),
    gainValue: el("gainValue"),
    simulateToggle: el("simulateToggle"),
    simBadge: el("simBadge"),

    audioPlayer: el("audioPlayer"),
    playPauseBtn: el("playPauseBtn"),
    volumeInput: el("volumeInput"),
    nowPlayingLabel: el("nowPlayingLabel"),
    nowPlayingFreq: el("nowPlayingFreq"),
    stateBadge: el("stateBadge"),
    activeProfile: el("activeProfile"),
    activeSignal: el("activeSignal"),
    activeSquelch: el("activeSquelch"),
    audioState: el("audioState"),
    scanResultsGrid: el("scanResultsGrid"),

    captionsToggleBtn: el("captionsToggleBtn"),
    captionOutput: el("captionOutput"),

    apiMode: el("apiMode"),
    uptimeSeconds: el("uptimeSeconds"),
    radioPresent: el("radioPresent"),
    lastError: el("lastError"),
    scanLog: el("scanLog"),
    apiLog: el("apiLog"),
  };

  let scanning = false;
  let currentFreqHz = null;
  // Tracked alongside currentFreqHz so tuneAndPlay() can tell whether a new
  // tune request is an ordinary in-session retune (same profile/backend
  // mode, just a new frequency/gain) versus a real mode change that needs
  // the full stop/apply/start sequence. See the POST /radio/audio/retune
  // note in tuneAndPlay() for why this distinction matters.
  //
  // NOTE: an earlier upload of firmware-api-contract.md was missing
  // /radio/audio/retune entirely (replaced by a gain-less /radio/tune), which
  // turned out to be stale/cached content, not a real firmware change -
  // confirmed by re-uploading the identical file under a new name and getting
  // genuinely different content back. The current, confirmed-fresh contract
  // has /radio/audio/retune again, with gain support, so the fast-retune path
  // below uses it directly rather than gating on a tracked gain value.
  let currentSimulate = null;
  let captionsEnabled = false;
  let captionsTimer = null;
  let audioProgressTimer = null;
  // Counts consecutive status polls where pcm_measured_rate_hz has fallen
  // well below the declared PCM rate. The current firmware contract is
  // explicit that this is expected: "the contract does not promise that
  // every wall-clock interval will deliver at least 48,000 samples per
  // second... clients can warn or recover if sustained delivery falls
  // materially below the declared PCM rate." So this only drives a passive
  // UI hint, not an error state - matches the app's own client-side
  // prebuffer/de-jitter handling, which the same contract text explicitly
  // recommends apps build.
  let underRatePollCount = 0;
  let lastAudioRms = null;
  let gainRetuneTimer = null;

  // ---------- API helpers ----------

  async function apiCall(path, { method = "GET", body } = {}) {
    const url = `${API_ORIGIN}${path}`;
    const opts = { method, headers: {} };
    if (body !== undefined) {
      opts.headers["Content-Type"] = "application/json";
      opts.body = JSON.stringify(body);
    }
    let res;
    try {
      res = await fetch(url, opts);
    } catch (err) {
      throw new Error(`network error calling ${path}: ${err.message}`);
    }
    let json;
    try {
      json = await res.json();
    } catch (err) {
      throw new Error(`invalid JSON from ${path}`);
    }
    els.apiLog.textContent = JSON.stringify(json, null, 2);
    if (!res.ok || json.ok === false) {
      // The documented error shape is {"error": {"code", "message", ...}},
      // but at least one observed firmware response (invalid_state_json,
      // a state-file corruption bug - see
      // docs/firmware-bug-report-ad9361-ensm-stuck.md) instead sends
      // {"error": "invalid_state_json", "message": "...", "ok": false} -
      // a bare string "error" with the real detail in a top-level
      // "message" field. Handle both shapes so we don't silently drop the
      // actual diagnosis down to a generic "failed (NNN)".
      const msg =
        json?.error?.message ||
        (typeof json?.error === "string" && json?.message) ||
        (typeof json?.error === "string" ? json.error : null) ||
        `${path} failed (${res.status})`;
      throw new Error(msg);
    }
    return json;
  }

  function fmtHz(hz) {
    if (typeof hz !== "number") return "-";
    return `${(hz / 1e6).toFixed(3)} MHz`;
  }

  // Score every canonical NOAA channel from one full-band spectrum snapshot.
  // The 12.5 kHz center offset keeps the receiver's DC spur between channels
  // instead of placing it directly on WX4.
  function surveyResults(apiResponse) {
    const spectrum = apiResponse?.spectrum ?? apiResponse;
    const points = Array.isArray(spectrum?.points) ? spectrum.points : [];
    const noiseFloorDbfs = Number.isFinite(spectrum?.noise_floor_dbfs)
      ? spectrum.noise_floor_dbfs
      : null;
    const results = NOAA_CHANNELS.map((channel) => {
      const channelPoints = points.filter(
        (point) =>
          Number.isFinite(point?.frequency_hz) &&
          Number.isFinite(point?.power_dbfs) &&
          Math.abs(point.frequency_hz - channel.hz) <= CHANNEL_HALF_WIDTH_HZ
      );
      if (!channelPoints.length) {
        return { ...channel, peak: null, winner: false };
      }
      const powerDbfs = Math.max(...channelPoints.map((point) => point.power_dbfs));
      return {
        ...channel,
        peak: {
          powerDbfs,
          snrDb: noiseFloorDbfs === null ? null : powerDbfs - noiseFloorDbfs,
          noiseFloorDbfs,
        },
        winner: false,
      };
    });
    if (!results.some((result) => result.peak)) {
      throw new Error("firmware spectrum snapshot did not contain NOAA channel bins");
    }
    return results;
  }

  function fmtPeak(peak) {
    if (!peak) return "n/a";
    const snr = peak.snrDb !== null ? ` (SNR ${peak.snrDb.toFixed(1)} dB)` : "";
    return `${peak.powerDbfs.toFixed(1)} dBFS${snr}`;
  }

  // The NOAA_NFM profile's own default gain (40 dB manual) produced real,
  // correctly-decoded audio (confirmed via debug/pcm_debug.sh's PCM
  // analysis) but at very low amplitude - quiet enough to be effectively
  // inaudible depending on antenna/signal strength. Every debug script that
  // validated end-to-end audio explicitly forced gain_db=60, so that's the
  // default here too rather than silently relying on the profile's quieter
  // default. Exposed as an editable field (els.gainInput) since the right
  // value depends on antenna and local signal strength.
  const DEFAULT_GAIN_DB = 60;
  // Hard limits from the AD9361 driver itself (seen in dmesg: "Invalid gain
  // 80, supported range [-1 - 73]"). A request outside this range doesn't
  // just get rejected cleanly - it can fail the gain-table register write
  // and leave the RX front end in a bad state until the device is power
  // cycled. Clamp here so the app can never send an out-of-range value,
  // regardless of what's typed into the field or set via devtools.
  const MIN_GAIN_DB = -1;
  const MAX_GAIN_DB = 73;

  function currentGainDb() {
    const v = Number(els.gainInput?.value);
    const base = Number.isFinite(v) ? v : DEFAULT_GAIN_DB;
    return Math.min(MAX_GAIN_DB, Math.max(MIN_GAIN_DB, base));
  }

  function currentSquelchDb() {
    const value = Number(els.squelchInput?.value);
    return Number.isFinite(value) ? value : -58;
  }

  function applyBrowserSquelch() {
    if (els.simulateToggle.checked || lastAudioRms === null) {
      els.audioPlayer.muted = false;
      els.activeSquelch.textContent = `${currentSquelchDb()} dBFS (waiting)`;
      els.squelchValue.textContent = `${currentSquelchDb()} dBFS`;
      return;
    }
    const rmsDbfs = 20 * Math.log10(Math.max(lastAudioRms, 1e-12));
    const closed = rmsDbfs <= currentSquelchDb();
    els.audioPlayer.muted = closed;
    const state = closed ? "closed" : "open";
    els.activeSquelch.textContent = `${currentSquelchDb()} dBFS · ${state}`;
    els.squelchValue.textContent = `${currentSquelchDb()} dBFS · ${state}`;
  }

  function updateControlLabels() {
    els.squelchValue.textContent = `${currentSquelchDb()} dBFS`;
    els.gainValue.textContent = `${currentGainDb()} dB`;
    applyBrowserSquelch();
    try {
      localStorage.setItem(
        SETTINGS_KEY,
        JSON.stringify({ squelchDb: currentSquelchDb(), gainDb: currentGainDb() })
      );
    } catch (_) {}
  }

  function loadSettings() {
    try {
      const settings = JSON.parse(localStorage.getItem(SETTINGS_KEY) || "null");
      if (!settings) return;
      if (Number.isFinite(settings.squelchDb)) els.squelchInput.value = String(settings.squelchDb);
      if (Number.isFinite(settings.gainDb)) els.gainInput.value = String(settings.gainDb);
    } catch (_) {}
  }

  async function applyLiveGain() {
    gainRetuneTimer = null;
    if (currentFreqHz === null || scanning) return;
    try {
      await apiCall("/radio/audio/retune", {
        method: "POST",
        body: {
          profile: NOAA_PROFILE,
          frequency_hz: currentFreqHz,
          gain_control_mode: "manual",
          gain_db: currentGainDb(),
        },
      });
      els.dashboardSummary.textContent = `RX gain applied: ${currentGainDb()} dB`;
    } catch (err) {
      els.lastError.textContent = `gain retune failed: ${err.message}`;
    }
  }

  function queueLiveGain(immediate = false) {
    if (gainRetuneTimer !== null) clearTimeout(gainRetuneTimer);
    if (currentFreqHz === null || scanning) return;
    gainRetuneTimer = setTimeout(applyLiveGain, immediate ? 0 : 220);
  }

  // Apply the firmware-owned profile with only documented per-request
  // controls. Used before each spectrum measurement and before a new audio
  // session. Ordinary in-session changes use audio/retune instead.
  async function applyNoaaProfile(freqHz) {
    return apiCall("/radio/profile/apply", {
      method: "POST",
      body: {
        profile: NOAA_PROFILE,
        frequency_hz: freqHz,
        gain_control_mode: "manual",
        gain_db: currentGainDb(),
      },
    });
  }

  // ---------- Navigation ----------

  function openDrawer() {
    els.drawer.classList.add("open");
    els.drawerBackdrop.classList.add("open");
    els.drawer.setAttribute("aria-hidden", "false");
  }
  function closeDrawer() {
    els.drawer.classList.remove("open");
    els.drawerBackdrop.classList.remove("open");
    els.drawer.setAttribute("aria-hidden", "true");
  }
  els.menuBtn.addEventListener("click", openDrawer);
  els.closeDrawerBtn.addEventListener("click", closeDrawer);
  els.drawerBackdrop.addEventListener("click", closeDrawer);

  els.navItems.forEach((btn) => {
    btn.addEventListener("click", () => {
      const target = btn.dataset.screen;
      els.navItems.forEach((b) => b.classList.toggle("active", b === btn));
      els.screens.forEach((s) => s.classList.toggle("active", s.id === target));
      closeDrawer();
    });
  });

  // ---------- Setup ----------

  function populateChannelSelect() {
    els.channelSelect.innerHTML = "";
    NOAA_CHANNELS.forEach((ch) => {
      const opt = document.createElement("option");
      opt.value = String(ch.hz);
      opt.textContent = ch.label;
      els.channelSelect.appendChild(opt);
    });
  }

  // ---------- Health polling ----------

  // Confirmed via debug/endurance_reconnect_test.sh: after enough repeated
  // live.wav reconnects/retunes, the AD9361's ensm_mode can get stuck at
  // "alert" instead of returning to "fdd" (active receive) after a retune.
  // Once wedged, /radio/audio/status and /system/health keep reporting
  // normal-looking state ("running", climbing iio_refills/pcm_bytes) - the
  // API layer doesn't know the RF chain is actually dead - so the dashboard
  // would otherwise look healthy while producing total silence. Verified
  // that NOT EVEN a full /radio/audio/stop + /radio/stop + profile/apply +
  // audio/start cycle recovers this - only a physical power cycle of the
  // Pluto clears it. Surface it explicitly instead of showing a misleading
  // "Streaming" status.
  const RECEIVE_ENSM_MODES = new Set(["fdd", "rx"]);
  let hwStuckWarned = false;

  async function pollHealth() {
    try {
      const health = await apiCall("/system/health");
      els.connectionStatus.textContent = "Online";
      els.connectionStatus.className = "pill ok";
      els.apiMode.textContent = health.system?.api_mode ?? "-";
      els.uptimeSeconds.textContent = health.system?.uptime_seconds ?? "-";
      els.radioPresent.textContent =
        health.radio?.radio_present ?? health.iio?.present ?? "-";
      els.lastError.textContent = health.radio?.last_error ?? "none";

      const ensmMode = health.iio?.ensm_mode;
      const hwStuck =
        !!currentFreqHz && ensmMode && !RECEIVE_ENSM_MODES.has(ensmMode);

      if (hwStuck) {
        hwStuckWarned = true;
        els.dashboardSummary.textContent =
          `Hardware stuck (ensm_mode=${ensmMode}, expected fdd) - ` +
          `power cycle the Pluto to recover. This is a known firmware issue, ` +
          `not an app problem - stop/restart alone will not fix it.`;
        els.audioState.textContent = "Silent - AD9361 stuck, power cycle required";
        els.stateBadge.textContent = "HW Stuck";
        els.stateBadge.className = "pill bad";
      } else {
        if (hwStuckWarned && !currentFreqHz) hwStuckWarned = false;
        els.dashboardSummary.textContent = currentFreqHz
          ? `Tuned to ${fmtHz(currentFreqHz)}`
          : "Idle - not tuned";
      }

      els.lastUpdated.textContent = `Last update: ${new Date().toLocaleTimeString()}`;
    } catch (err) {
      els.connectionStatus.textContent = "Offline";
      els.connectionStatus.className = "pill bad";
      // A known firmware regression (state JSON file corruption under rapid
      // retuning - see docs/firmware-bug-report-ad9361-ensm-stuck.md) makes
      // /system/health itself fail with "invalid_state_json". Give a
      // specific, actionable message instead of a raw parser error, since
      // the fix (power cycle) is the same as the ENSM-stuck case and not
      // obvious from the error text alone.
      if (/invalid_state_json/i.test(err.message)) {
        els.dashboardSummary.textContent =
          "Firmware state file corrupted (invalid_state_json) - power cycle the Pluto to recover.";
      } else {
        els.dashboardSummary.textContent = err.message;
      }
    }
  }

  // ---------- Scan ----------

  // Kept so a click on a scan-result button (see below) can re-render with
  // an updated "active" highlight after switching channels, without needing
  // a fresh scan - renderScanResults() itself always refreshes this.
  let lastScanResults = [];

  function renderScanResults(results) {
    lastScanResults = results;
    els.scanResultsGrid.innerHTML = "";
    results.forEach((r) => {
      // Each result is a real button, not a static box, so tapping any
      // channel after a scan switches straight to it via the same fast
      // /radio/audio/retune path tuneAndPlay() already uses for manual
      // tuning - no need to re-scan just to try a different candidate.
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "scan-result";
      if (r.hz === currentFreqHz) {
        btn.classList.add("active");
      } else if (r.winner) {
        btn.classList.add("winner");
      }
      // NOTE: deliberately not HTML-disabling buttons based on `scanning`
      // here. tuneAndPlay(best.hz, ...) at the end of scanAndPlayStrongest()
      // runs (and triggers a render via applyTunedUiState) BEFORE `scanning`
      // flips back to false in that function's `finally` block - baking
      // disabled=true into every button at that exact moment, with nothing
      // ever re-enabling them afterward. The in-handler `if (scanning)
      // return;` guard below already prevents clicks from doing anything
      // mid-scan, so no separate disabled state is needed.
      const span = document.createElement("span");
      span.textContent = r.label;
      const strong = document.createElement("strong");
      strong.textContent = fmtPeak(r.peak);
      btn.appendChild(span);
      btn.appendChild(strong);
      btn.addEventListener("click", () => {
        if (scanning) return;
        tuneAndPlay(r.hz, els.simulateToggle.checked, r.peak)
          .then(() => renderScanResults(lastScanResults))
          .catch((err) => {
            els.dashboardSummary.textContent = `Tune failed: ${err.message}`;
          });
      });
      els.scanResultsGrid.appendChild(btn);
    });
    els.scanLog.textContent = JSON.stringify(results, null, 2);
  }

  async function scanAndPlayStrongest() {
    if (scanning) return;
    scanning = true;
    els.scanBtn.disabled = true;
    els.scanBtn.textContent = "Scanning...";
    els.stateBadge.textContent = "Scanning";
    els.stateBadge.className = "pill warn";

    const simulate = els.simulateToggle.checked;

    // Tear down any live <audio> connection first - see the matching
    // comment in tuneAndPlay() for why. Without this, a previous session's
    // browser connection (or its "ended" auto-reconnect) can still be open
    // while the bounded spectrum backend needs sole ownership of RX IIO.
    currentFreqHz = null;
    els.audioPlayer.pause();
    els.audioPlayer.removeAttribute("src");
    els.audioPlayer.load();

    // Release the shared radio before the one-shot full-band survey.
    await stopAudioBestEffort();
    try {
      await apiCall("/radio/stop", { method: "POST", body: {} });
    } catch (err) {
      els.apiLog.textContent = `radio/stop before survey: ${err.message}`;
    }
    await new Promise((resolve) => setTimeout(resolve, 100));

    try {
      const lowHz = NOAA_CHANNELS[0].hz;
      const highHz = NOAA_CHANNELS[NOAA_CHANNELS.length - 1].hz;
      const centerHz = Math.round((lowHz + highHz) / 2) + SURVEY_CENTER_OFFSET_HZ;
      els.dashboardSummary.textContent = "Surveying the full NOAA band...";
      const snapshot = await apiCall("/radio/spectrum/snapshot", {
        method: "POST",
        body: {
          profile: NOAA_PROFILE,
          center_frequency_hz: centerHz,
          span_hz: SURVEY_SPAN_HZ,
          bins: SURVEY_BINS,
          top_n: 20,
          gain_control_mode: "manual",
          gain_db: currentGainDb(),
          simulate,
        },
      });
      const results = surveyResults(snapshot);
      const best = results.reduce((left, right) =>
        (right.peak?.powerDbfs ?? -Infinity) > (left.peak?.powerDbfs ?? -Infinity)
          ? right
          : left
      );
      best.winner = true;
      renderScanResults(results);

      await tuneAndPlay(best.hz, simulate, best.peak);
      els.dashboardSummary.textContent = `Strongest: ${best.label}`;
    } catch (err) {
      els.dashboardSummary.textContent = `Scan failed: ${err.message}`;
    } finally {
      scanning = false;
      els.scanBtn.disabled = false;
      els.scanBtn.textContent = "Scan & Play Strongest";
    }
  }

  // ---------- Tune / play / stop ----------

  // Per the audio contract, /radio/audio/start is only idempotent when the
  // requested profile, controls, and backend mode all match the currently
  // running session - otherwise it's supposed to stop and relaunch. Rather
  // than rely on that detection matching our intent exactly, always stop
  // first so every tune/scan gets a clean, unambiguous restart. This also
  // sidesteps stale sessions left running from curl testing or a previous
  // page load.
  async function stopAudioBestEffort() {
    try {
      await apiCall("/radio/audio/stop", { method: "POST" });
    } catch (err) {
      // Fine if nothing was running - only log for visibility.
      els.apiLog.textContent = `audio/stop before restart: ${err.message}`;
    }
  }

  // Shared between the fast in-place /radio/audio/retune path and the full
  // stop/apply/start path below - both need to update the same dashboard
  // fields once a frequency is active.
  function applyTunedUiState(freqHz, simulate, squelch, peak) {
    els.playPauseBtn.disabled = false;
    const chan = NOAA_CHANNELS.find((c) => c.hz === freqHz);
    els.nowPlayingLabel.textContent = chan ? chan.label : "Custom frequency";
    els.nowPlayingFreq.textContent = fmtHz(freqHz);
    els.activeProfile.textContent = NOAA_PROFILE;
    els.activeSquelch.textContent = `${squelch} dBFS (browser)`;
    els.activeSignal.textContent = peak
      ? `${simulate ? "simulated" : "live"} · ${fmtPeak(peak)}`
      : simulate
        ? "simulated"
        : "live";
    // Keep the scan-results grid's "active" highlight in sync whenever a
    // tune completes via ANY path (scan-result click, manual Tune & Play
    // button, or the scan's own auto-tune-to-strongest) - not just clicks
    // originating from the grid itself.
    if (lastScanResults.length) renderScanResults(lastScanResults);
  }

  async function tuneAndPlay(freqHz, simulate, peak) {
    const squelch = currentSquelchDb();

    els.stateBadge.textContent = "Tuning";
    els.stateBadge.className = "pill warn";

    // POST /radio/audio/retune is the dedicated fast-path for live
    // frequency/gain changes while audio is already running: "Only updates
    // RX LO and optional gain controls... Forces ensm_mode=fdd after the
    // retune and preserves stream_state=audio when a session is active."
    // The contract explicitly says apps "should not manually sequence
    // stop/apply/start for ordinary retunes." Using it keeps the continuous
    // live.wav connection open across a channel switch - no reconnect, no
    // gap.
    //
    // Falls back to the full stop -> profile/apply -> audio/start sequence
    // on the first tune, a backend-mode change (simulate flag flips), or if
    // retune itself fails - including 409 audio_retune_profile_mismatch if
    // the profile doesn't match the running session.
    const canFastRetune = currentFreqHz !== null && currentSimulate === simulate;

    if (canFastRetune) {
      try {
        await apiCall("/radio/audio/retune", {
          method: "POST",
          body: {
            profile: NOAA_PROFILE,
            frequency_hz: freqHz,
            gain_control_mode: "manual",
            gain_db: currentGainDb(),
          },
        });
        currentFreqHz = freqHz;
        applyTunedUiState(freqHz, simulate, squelch, peak);
        els.stateBadge.textContent = "Playing";
        els.stateBadge.className = "pill ok";
        startAudioProgressPoll();
        return;
      } catch (err) {
        // Fall through to the full start sequence below rather than fail
        // the whole tune attempt.
        els.apiLog.textContent = `/radio/audio/retune failed, falling back to full start: ${err.message}`;
      }
    }

    // Full (re)start path: tear down the <audio> element's current
    // connection first, then stop -> apply -> start. Only reached on the
    // first tune, a backend-mode change, or if the fast retune above failed.
    currentFreqHz = null;
    els.audioPlayer.pause();
    els.audioPlayer.removeAttribute("src");
    els.audioPlayer.load();

    await stopAudioBestEffort();

    await applyNoaaProfile(freqHz);

    const startResp = await apiCall("/radio/audio/start", {
      method: "POST",
      body: {
        profile: NOAA_PROFILE,
        frequency_hz: freqHz,
        simulate,
        // Keep firmware squelch open so the slider can mute/unmute instantly
        // in the browser without replacing the DSP backend or WAV stream.
        squelch_db: FIRMWARE_SQUELCH_DISABLED_DB,
        gain_control_mode: "manual",
        gain_db: currentGainDb(),
      },
    });

    currentFreqHz = freqHz;
    currentSimulate = simulate;
    applyTunedUiState(freqHz, simulate, squelch, peak);
    els.stateBadge.textContent = "Playing";
    els.stateBadge.className = "pill ok";

    // Confirm the backend actually reports the mode we asked for before
    // assuming audio will show up - audio/start returning ok:true only means
    // the request was accepted. Per the contract, audio.backend is one of:
    // "external" (production/live RF), "simulated_pcm" (simulate=true), or
    // "dry_run" (host validation). A mismatch here - e.g. requesting
    // simulate=true but still seeing "external" - means the backend didn't
    // actually switch modes, which shows up as total silence with no error.
    //
    // Per the current firmware contract, production backend startup
    // failures (e.g. a FIFO sink open failure) are now guaranteed to force
    // audio.state to "error" and populate audio.last_error - surface that
    // directly instead of just falling through to a generic "not streaming"
    // message, since it now carries a real diagnosis from the firmware.
    els.audioState.textContent = "Requesting stream...";
    try {
      const status = await apiCall("/radio/audio/status");
      const backend = status.audio?.backend;
      const expected = simulate ? "simulated_pcm" : "external";
      els.scanLog.textContent = JSON.stringify({ startResp, status }, null, 2);
      if (status.audio?.state === "error") {
        // Firmware's official code for the AD9361-not-actually-streaming
        // condition - see docs/firmware-bug-report-ad9361-ensm-stuck.md.
        // Renamed from audio_ensm_alert to rx_chain_not_streaming in a
        // later contract revision ("if the external backend reports active
        // IIO streaming while AD9361 ensm_mode is not fdd or rx...") -
        // checking both codes so this keeps working against either
        // firmware generation. Worth a distinct, friendlier message since
        // "backend error" alone undersells that a power cycle may be
        // required, not just a retry.
        const RX_CHAIN_STUCK_CODES = new Set(["rx_chain_not_streaming", "audio_ensm_alert"]);
        if (RX_CHAIN_STUCK_CODES.has(status.audio?.last_error?.code)) {
          els.audioState.textContent = "Silent - RX chain not actually streaming, power cycle may be required";
          els.lastError.textContent =
            `Firmware reported ${status.audio.last_error.code}: the AD9361 is stuck outside ` +
            "active-receive mode. Try Stop then Tune again first; if that " +
            "doesn't clear it, a physical power cycle of the Pluto is the " +
            "known fix (known firmware issue, not an app problem).";
        } else {
          const detail = status.audio?.last_error?.message || status.audio?.last_error || "unknown backend error";
          els.audioState.textContent = `Backend error: ${detail}`;
          els.lastError.textContent = `audio backend reported an error: ${detail}`;
        }
      } else if (backend && backend !== expected) {
        els.audioState.textContent = `Backend mismatch: got "${backend}", expected "${expected}"`;
        els.lastError.textContent =
          `audio backend is "${backend}" but ${expected ? `"${expected}"` : "a different mode"} ` +
          `was requested (simulate=${simulate}) - try Stop, then tune again.`;
      } else if (status.audio?.state && !/run|stream|active/i.test(String(status.audio.state))) {
        els.audioState.textContent = `Backend state: ${status.audio.state}`;
        els.lastError.textContent = `audio backend not streaming (state: ${status.audio.state})`;
      }
    } catch (err) {
      els.lastError.textContent = `audio/status check failed: ${err.message}`;
    }

    // Direct logical route per the current API contract - prefer live.wav
    // for browser playback.
    try {
      await loadAndPlayLiveWav();
    } catch (err) {
      // Autoplay can be blocked; user can hit play on the <audio> control.
      // The error/stalled/playing listeners below report what actually
      // happens once the stream itself starts loading.
      if (els.audioState.textContent === "Requesting stream...") {
        els.audioState.textContent = "Ready (tap play)";
      }
    }

    startAudioProgressPoll();
  }

  // The current firmware contract adds live progress telemetry to
  // /radio/audio/status while a session is running: audio.iio_refills
  // (count of successful IQ buffer refills - the thing that was silently
  // stuck at zero forever during the crash bug this app hit repeatedly),
  // audio.pcm_bytes (decoded bytes produced so far), and audio.phase. A
  // session that can no longer refill its IQ buffer is now guaranteed to
  // flip to audio.state === "error" instead of sitting there looking
  // "running" forever with nothing actually happening - so this poll
  // doubles as both a progress indicator and the ongoing failure detector.
  function stopAudioProgressPoll() {
    if (audioProgressTimer) clearInterval(audioProgressTimer);
    audioProgressTimer = null;
  }

  function startAudioProgressPoll() {
    stopAudioProgressPoll();
    underRatePollCount = 0;
    audioProgressTimer = setInterval(async () => {
      if (!currentFreqHz) {
        stopAudioProgressPoll();
        return;
      }
      try {
        const status = await apiCall("/radio/audio/status");
        const a = status.audio || {};
        if (a.state === "error") {
          const RX_CHAIN_STUCK_CODES = new Set(["rx_chain_not_streaming", "audio_ensm_alert"]);
          if (RX_CHAIN_STUCK_CODES.has(a.last_error?.code)) {
            els.audioState.textContent = "Silent - RX chain not actually streaming, power cycle may be required";
            els.lastError.textContent =
              `Firmware reported ${a.last_error.code}: the AD9361 is stuck outside ` +
              "active-receive mode. Try Stop then Tune again first; if that " +
              "doesn't clear it, a physical power cycle of the Pluto is the " +
              "known fix (known firmware issue, not an app problem).";
          } else {
            const detail = a.last_error?.message || a.last_error || "unknown backend error";
            els.audioState.textContent = `Backend error: ${detail}`;
            els.lastError.textContent = `audio backend reported an error: ${detail}`;
          }
          stopAudioProgressPoll();
          return;
        }
        const declaredRate = a.pcm_rate_hz || a.audio_rate_hz;
        if (typeof a.pcm_measured_rate_hz === "number" && typeof declaredRate === "number" && declaredRate > 0) {
          underRatePollCount = a.pcm_measured_rate_hz / declaredRate < 0.7 ? underRatePollCount + 1 : 0;
        }

        const parts = [];
        if (typeof a.phase === "string") parts.push(a.phase);
        if (typeof a.iio_refills === "number") parts.push(`${a.iio_refills} refills`);
        if (typeof a.pcm_bytes === "number") parts.push(`${a.pcm_bytes} bytes`);
        if (typeof a.rms_level === "number") {
          lastAudioRms = a.rms_level;
          applyBrowserSquelch();
          const rmsDbfs = 20 * Math.log10(Math.max(a.rms_level, 1e-12));
          parts.push(`rms ${a.rms_level.toFixed(6)} (${rmsDbfs.toFixed(1)} dBFS)`);
        }
        if (a.squelch_state && a.squelch_state !== "unknown") parts.push(`squelch ${a.squelch_state}`);
        // 2 consecutive polls (~6s) below 70% of declared rate - a real,
        // sustained shortfall rather than a single noisy sample.
        if (underRatePollCount >= 2) parts.push("feed pacing slow, buffering may occur");
        if (parts.length) {
          els.audioState.textContent = `Streaming (${parts.join(", ")})`;
        } else if (a.state) {
          els.audioState.textContent = `Backend state: ${a.state}`;
        }
      } catch (err) {
        // Transient poll failures aren't worth interrupting playback over -
        // just leave the last known status text in place.
      }
    }, SQUELCH_POLL_MS);
  }

  async function stopAll() {
    els.stopBtn.disabled = true;
    stopAudioProgressPoll();
    try {
      await apiCall("/radio/audio/stop", { method: "POST" });
      await apiCall("/radio/stop", { method: "POST" });
    } catch (err) {
      els.lastError.textContent = err.message;
    } finally {
      els.audioPlayer.pause();
      els.audioPlayer.removeAttribute("src");
      els.audioPlayer.load();
      currentFreqHz = null;
      currentSimulate = null;
      lastAudioRms = null;
      els.audioPlayer.muted = false;
      els.nowPlayingLabel.textContent = "Nothing tuned";
      els.nowPlayingFreq.textContent = "-";
      els.audioState.textContent = "Idle";
      els.stateBadge.textContent = "Stopped";
      els.stateBadge.className = "pill";
      els.stopBtn.disabled = false;
      els.playPauseBtn.disabled = true;
      els.playPauseBtn.innerHTML = "&#9658;";
      stopCaptions();
    }
  }

  // ---------- Custom compact audio bar (play/pause + volume) ----------
  //
  // Replaces the native <audio controls> widget entirely (see the
  // .audio-player { display: none } comment in app.css for why) - this is
  // the only playback UI. Pause/resume just toggles the existing element's
  // play state rather than tearing down and reconnecting the live stream,
  // so a brief pause doesn't lose the prebuffer built up in
  // loadAndPlayLiveWav().
  els.playPauseBtn.addEventListener("click", () => {
    if (els.audioPlayer.paused) {
      els.audioPlayer.play().catch(() => {});
    } else {
      els.audioPlayer.pause();
    }
  });
  els.audioPlayer.addEventListener("play", () => {
    els.playPauseBtn.innerHTML = "&#10074;&#10074;";
  });
  els.audioPlayer.addEventListener("pause", () => {
    els.playPauseBtn.innerHTML = "&#9658;";
  });
  els.volumeInput.addEventListener("input", () => {
    els.audioPlayer.volume = Number(els.volumeInput.value);
  });
  els.audioPlayer.volume = Number(els.volumeInput.value);

  els.scanBtn.addEventListener("click", scanAndPlayStrongest);
  els.stopBtn.addEventListener("click", stopAll);
  els.tuneBtn.addEventListener("click", () => {
    const hz = Number(els.channelSelect.value);
    tuneAndPlay(hz, els.simulateToggle.checked).catch((err) => {
      els.dashboardSummary.textContent = `Tune failed: ${err.message}`;
    });
  });

  els.squelchInput.addEventListener("input", updateControlLabels);
  els.squelchInput.addEventListener("change", updateControlLabels);
  els.gainInput.addEventListener("input", () => {
    updateControlLabels();
    queueLiveGain();
  });
  els.gainInput.addEventListener("change", () => {
    updateControlLabels();
    queueLiveGain(true);
  });

  els.simulateToggle.addEventListener("change", () => {
    els.simBadge.textContent = els.simulateToggle.checked ? "Simulated" : "Live RF";
    els.simBadge.className = els.simulateToggle.checked ? "pill warn" : "pill ok";
    applyBrowserSquelch();
  });

  // ---------- Captions (stretch goal scaffold) ----------
  //
  // Real-time speech-to-text on the tuned audio would need either:
  //   (a) a server-side STT backend (e.g. a local Whisper instance) that the
  //       browser posts audio chunks to and polls for transcripts, or
  //   (b) routing the <audio> element's output through the Web Audio API to
  //       a MediaStream and shipping that stream to such a backend.
  // The Web Speech API's SpeechRecognition only listens to the microphone,
  // so it cannot be pointed at this stream directly. This scaffold captures
  // the tuned audio element into a MediaStream and leaves a clearly marked
  // hook (`sendChunkForTranscription`) where that backend call would go.

  function startCaptions() {
    if (!els.audioPlayer.captureStream) {
      els.captionOutput.textContent =
        "This browser does not support audio capture (captureStream) - captions unavailable.";
      return;
    }
    captionsEnabled = true;
    els.captionsToggleBtn.textContent = "Disable Caption Capture";
    els.captionOutput.textContent =
      "Caption capture running. No STT backend is wired in yet - see app.js for the hook.";

    captionsTimer = setInterval(() => {
      if (!currentFreqHz) return;
      // Placeholder tick: in a full implementation this would grab a short
      // audio chunk and call sendChunkForTranscription(chunk).
      sendChunkForTranscription(null);
    }, 5000);
  }

  function stopCaptions() {
    captionsEnabled = false;
    if (captionsTimer) clearInterval(captionsTimer);
    captionsTimer = null;
    els.captionsToggleBtn.textContent = "Enable Caption Capture";
    if (els.captionOutput) els.captionOutput.textContent = "Captions disabled.";
  }

  async function sendChunkForTranscription(_chunk) {
    // TODO: POST the audio chunk to a local STT service, e.g.:
    //   const res = await fetch("http://<stt-host>/transcribe", { method: "POST", body: chunk });
    //   const { text } = await res.json();
    //   els.captionOutput.textContent += `\n${text}`;
    // No backend is configured yet, so this is a no-op.
  }

  els.captionsToggleBtn.addEventListener("click", () => {
    if (captionsEnabled) stopCaptions();
    else startCaptions();
  });

  // ---------- Audio stream diagnostics ----------
  //
  // audio/start returning ok:true only means the API accepted the request,
  // not that audio is actually flowing. These listeners report what the
  // <audio> element itself observes once it tries to load live.wav, so
  // "no audio" shows a real cause (network error, empty/never-loading
  // stream, decode failure) instead of just silence.

  const AUDIO_ERROR_CODES = {
    1: "aborted",
    2: "network error (stream unreachable or dropped)",
    3: "decode error (stream data not valid audio)",
    4: "source not supported (empty or malformed WAV response)",
  };

  els.audioPlayer.addEventListener("error", () => {
    const mediaErr = els.audioPlayer.error;
    const desc = mediaErr
      ? AUDIO_ERROR_CODES[mediaErr.code] || `unknown (code ${mediaErr.code})`
      : "unknown";
    els.audioState.textContent = `Stream error: ${desc}`;
    els.lastError.textContent = `audio element error: ${desc}`;
  });
  els.audioPlayer.addEventListener("stalled", () => {
    if (currentFreqHz) els.audioState.textContent = "Stalled - no data arriving";
  });
  els.audioPlayer.addEventListener("waiting", () => {
    // Confirmed via direct curl throughput measurement (see the firmware
    // bug report doc) that this firmware delivers live PCM at roughly 92%
    // of its declared 48kHz rate, not a stall/error - it's small enough
    // that a deep-enough prebuffer (see PREBUFFER_SECONDS below) mostly
    // hides it, but on long sessions the deficit can still catch up to the
    // player's buffer. This is a normal, expected, self-recovering
    // rebuffer in that case, not a connection failure.
    if (currentFreqHz) els.audioState.textContent = "Buffering (stream pacing, will resume)...";
  });
  els.audioPlayer.addEventListener("playing", () => {
    if (currentFreqHz) els.audioState.textContent = "Streaming";
  });

  // Confirmed via direct curl testing (three independent captures, all
  // landing on exactly 192044 bytes = 44-byte WAV header + 96000 PCM
  // bytes = exactly 2.0s at 48kHz): live.wav with no query params is a
  // BOUNDED ~2s snapshot on this firmware, and the connection is actively
  // closed by the server at that point (not just slow) - reproducing the
  // "plays ~1-2s, buffers, gap, repeats" symptom exactly. This directly
  // contradicts what an earlier, since-confirmed-stale contract upload
  // claimed ("continuous by default"). The current, confirmed-fresh
  // contract corrects this: "When `seconds` is omitted, current firmware
  // returns a bounded default clip... approximately 2 seconds. Browser
  // audio elements... must explicitly request continuous streaming with
  // `?continuous=true` or `?seconds=0`." Restored that param accordingly.
  //
  // A single long-lived response lets the <audio> element just keep
  // playing - no per-snapshot reconnect/prefetch machinery needed. The
  // "ended"/reconnect logic below is kept only as a fallback safety net in
  // case the continuous connection itself drops (network hiccup, backend
  // restart) rather than as the primary playback mechanism.
  let reconnectingAudio = false;

  // Client-side prebuffer, added after confirming (via direct curl
  // throughput measurement) that this firmware delivers live PCM at only
  // ~92% of its declared 48kHz rate - a real, if much smaller, shortfall
  // versus the earlier severe under-delivery bug. A naive play-immediately
  // approach starts consuming that deficit from t=0, so the player's own
  // tiny internal buffer runs dry after roughly 15-20s of playback,
  // producing an audible stall. Waiting for a deeper buffer to accumulate
  // BEFORE starting playback doesn't fix the underlying rate (nothing
  // app-side can), but it pushes the first stall much further out and
  // reduces how often later ones happen, without needing to touch the
  // <audio> element's own opaque buffering internals.
  //
  // This is deliberately bounded by PREBUFFER_MAX_WAIT_MS so a browser that
  // doesn't report `buffered` ranges for a streaming response (or a
  // genuinely slow start) doesn't hang playback indefinitely - it just
  // starts once the timeout hits, same as before this change.
  //
  // The current firmware contract confirms this is the right approach, not
  // just a workaround: "audio_rate_hz... is the PCM format rate written
  // into the stream, not a hard real-time minimum delivery guarantee...
  // Browser clients should treat continuous audio as a real-time stream
  // with normal embedded-device jitter. For smooth playback, start
  // /radio/audio/live.wav?continuous=true, build an initial playback
  // buffer, and use application-side de-jitter/reconnect handling." It also
  // explicitly calls out pcm_measured_rate_hz for detecting sustained
  // shortfalls - see the underRatePollCount handling in
  // startAudioProgressPoll() below.
  const PREBUFFER_SECONDS = 4;
  const PREBUFFER_MAX_WAIT_MS = 6000;

  function bufferedSeconds(audioEl) {
    try {
      const b = audioEl.buffered;
      return b.length ? b.end(b.length - 1) : 0;
    } catch {
      return 0;
    }
  }

  async function loadAndPlayLiveWav() {
    els.audioPlayer.src = `${AUDIO_STREAM_ORIGIN}/radio/audio/live.wav?continuous=true&t=${Date.now()}`;
    els.audioPlayer.load();
    els.audioState.textContent = "Buffering...";

    const start = Date.now();
    while (
      bufferedSeconds(els.audioPlayer) < PREBUFFER_SECONDS &&
      Date.now() - start < PREBUFFER_MAX_WAIT_MS
    ) {
      await new Promise((resolve) => setTimeout(resolve, 150));
    }

    await els.audioPlayer.play();
  }

  els.audioPlayer.addEventListener("ended", () => {
    if (!currentFreqHz || reconnectingAudio) return;
    reconnectingAudio = true;
    loadAndPlayLiveWav()
      .catch((err) => {
        els.audioState.textContent = `Reconnect failed: ${err.message}`;
        els.lastError.textContent = `live.wav reconnect failed: ${err.message}`;
      })
      .finally(() => {
        reconnectingAudio = false;
      });
  });

  // ---------- Init ----------

  loadSettings();
  updateControlLabels();
  populateChannelSelect();
  pollHealth();
  setInterval(pollHealth, 5000);
})();
