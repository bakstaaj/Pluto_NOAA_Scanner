# Pluto NOAA Weather Radio

This is a receive-only, dependency-free browser application for the Pluto
firmware radio API. It scans the seven US NOAA Weather Radio channels, tunes the
strongest result, and streams decoded WAV audio to the browser.

The firmware owns the AD9361, profiles, FIR/sample-rate policy, demodulation,
spectrum capture, audio lifecycle, and telemetry. This application owns the
operator workflow and presentation. It does not use direct IIO writes or TX
endpoints.

## Development baseline

The application targets the current direct-route firmware API:

- `GET /system/health`
- `POST /radio/profile/apply`
- `POST /radio/spectrum/snapshot`
- `POST /radio/audio/start`
- `POST /radio/audio/retune`
- `GET /radio/audio/status`
- `GET /radio/audio/live.wav?continuous=true`
- `POST /radio/audio/stop`
- `POST /radio/stop`

The canonical upstream references are the
[firmware API contract](https://github.com/bakstaaj/pluto_fw_bakstaaj/blob/main/docs/firmware-api-contract.md)
and [radio appliance architecture](https://github.com/bakstaaj/pluto_fw_bakstaaj/blob/main/docs/firmware-radio-appliance-architecture.md).
The host workflow follows
[`../DEVELOPMENT_DEPLOYMENT_PLAYBOOK.md`](../DEVELOPMENT_DEPLOYMENT_PLAYBOOK.md).

Historical diagnostics under `debug/` and the legacy profile override under
`deploy/` are retained for reproducing old-firmware failures. They are not part
of the normal current-firmware deployment path.

## Validate locally

From MSYS2 UCRT64:

```bash
make test
make serve
```

Then open `http://127.0.0.1:8060/`. The UI loads locally; radio calls require a
deployed Pluto origin.

## Deploy

Run the read-only preflight before changing the device:

```bash
./deploy/deploy.sh --check-only
```

Then deploy the static UI and its isolated lighttpd service:

```bash
./deploy/deploy.sh
```

Open `http://192.168.2.1:8060/`. Code and configuration persist under
`/mnt/jffs2/pluto-noaa-scanner`; PID, logs, and uploads are recreated under
`/tmp/pluto-noaa-scanner` after every boot. When an SD card is mounted, the
installer also keeps a read-only recovery bundle under
`/media/pluto-noaa-scanner/install/current`. Runtime never depends on the SD
card. The firmware dashboard on port 80 is untouched.

The installer adds one marked, idempotent block to `/mnt/jffs2/autorun.sh`,
which the firmware's `S98autostart` hook runs at boot. See
[`docs/persistent-deployment.md`](docs/persistent-deployment.md) for storage,
recovery, and troubleshooting details.

Remove only this application with:

```bash
./deploy/undeploy.sh
```

After deployment, verify the served page and JavaScript, API health, simulated
audio, then live receive. Confirm `iio_refills` and `pcm_bytes` grow,
`rms_level` becomes numeric, and Stop releases the radio.

`Scan & Play Strongest` captures the complete NOAA channel range in one
200 kHz, 512-bin spectrum snapshot. It scores the bins around each canonical
WX center and tunes the strongest channel. RX gain is updated live through
`/radio/audio/retune`; squelch is an immediate browser-local mute threshold.
