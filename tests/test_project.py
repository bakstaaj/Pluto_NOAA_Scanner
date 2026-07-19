#!/usr/bin/env python3
"""Dependency-free structural checks for the NOAA radio web application."""

from __future__ import annotations

import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


def read(relative_path: str) -> str:
    return (ROOT / relative_path).read_text(encoding="utf-8")


class ProjectStructureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.app = read("web/app.js")
        cls.html = read("web/index.html")
        cls.css = read("web/app.css")
        cls.deploy = read("deploy/deploy.sh")
        cls.undeploy = read("deploy/undeploy.sh")
        cls.lighttpd = read("deploy/lighttpd-noaa.conf")
        cls.start_script = read("deploy/S81lighttpd-noaa")
        cls.installer = read("deploy/install-pluto-noaa.sh")

    def test_required_project_files_exist(self) -> None:
        for relative_path in (
            "README.md",
            "Makefile",
            "web/index.html",
            "web/app.css",
            "web/app.js",
            "deploy/deploy.sh",
            "deploy/undeploy.sh",
            "deploy/lighttpd-noaa.conf",
            "deploy/S81lighttpd-noaa",
            "deploy/install-pluto-noaa.sh",
        ):
            self.assertTrue((ROOT / relative_path).is_file(), relative_path)

    def test_canonical_noaa_channel_plan(self) -> None:
        frequencies = [
            int(value)
            for value in re.findall(r'\bhz:\s*(162\d{6})\b', self.app)
        ]
        self.assertEqual(
            frequencies,
            [
                162_400_000,
                162_425_000,
                162_450_000,
                162_475_000,
                162_500_000,
                162_525_000,
                162_550_000,
            ],
        )
        self.assertEqual(len(frequencies), len(set(frequencies)))

    def test_direct_firmware_routes_are_present(self) -> None:
        for route in (
            "/system/health",
            "/radio/profile/apply",
            "/radio/spectrum/snapshot",
            "/radio/audio/start",
            "/radio/audio/retune",
            "/radio/audio/status",
            "/radio/audio/stop",
            "/radio/stop",
        ):
            self.assertIn(route, self.app)
        self.assertNotIn("/cgi-bin/pluto-radio-api", self.app)

    def test_full_band_spectrum_survey_replaces_linear_scan(self) -> None:
        self.assertIn("SURVEY_SPAN_HZ = 200000", self.app)
        self.assertIn("SURVEY_BINS = 512", self.app)
        self.assertIn("SURVEY_CENTER_OFFSET_HZ = 12500", self.app)
        self.assertIn("CHANNEL_HALF_WIDTH_HZ = 8000", self.app)
        self.assertIn('apiCall("/radio/spectrum/snapshot"', self.app)
        self.assertIn("surveyResults", self.app)
        self.assertIn("point.power_dbfs", self.app)
        self.assertNotIn('apiCall("/radio/spectrum/top"', self.app)
        self.assertNotIn("for (const ch of NOAA_CHANNELS)", self.app)

    def test_gain_and_squelch_are_live_sliders(self) -> None:
        self.assertRegex(
            self.html,
            r'id="squelchInput" type="range"[^>]+min="-100"[^>]+max="0"',
        )
        self.assertRegex(
            self.html,
            r'id="gainInput" type="range"[^>]+min="0"[^>]+max="73"',
        )
        self.assertIn('id="squelchValue"', self.html)
        self.assertIn('id="gainValue"', self.html)
        self.assertIn("FIRMWARE_SQUELCH_DISABLED_DB = -120", self.app)
        self.assertIn("SQUELCH_POLL_MS = 500", self.app)
        self.assertIn("applyBrowserSquelch", self.app)
        self.assertIn('closed ? "closed" : "open"', self.app)
        self.assertIn("queueLiveGain", self.app)
        self.assertIn('apiCall("/radio/audio/retune"', self.app)
        self.assertIn("localStorage.setItem", self.app)
        self.assertIn("localStorage.getItem", self.app)

    def test_firmware_owns_noaa_sample_rate_policy(self) -> None:
        helper = re.search(
            r"async function applyNoaaProfile\(freqHz\) \{(?P<body>.*?)\n  \}",
            self.app,
            re.DOTALL,
        )
        self.assertIsNotNone(helper)
        self.assertNotIn("sample_rate_hz", helper.group("body"))
        self.assertNotIn("MIN_SAMPLE_RATE_HZ", self.app)

    def test_receive_only_boundary(self) -> None:
        combined_ui = self.app + self.html
        self.assertNotRegex(combined_ui, r"/radio/tx(?:/|\b)")
        self.assertNotRegex(combined_ui, r"\bTX_[A-Z0-9_]+\b")

    def test_continuous_audio_bypasses_buffering_app_proxy(self) -> None:
        self.assertIn("AUDIO_STREAM_ORIGIN", self.app)
        self.assertIn("/radio/audio/live.wav?continuous=true", self.app)
        self.assertIn("http://${window.location.hostname}", self.app)

    def test_stop_releases_audio_and_shared_radio(self) -> None:
        stop_all = re.search(
            r"async function stopAll\(\) \{(?P<body>.*?)\n  \}",
            self.app,
            re.DOTALL,
        )
        self.assertIsNotNone(stop_all)
        self.assertIn('apiCall("/radio/audio/stop"', stop_all.group("body"))
        self.assertIn('apiCall("/radio/stop"', stop_all.group("body"))

    def test_linear_rms_is_rendered_with_useful_precision(self) -> None:
        self.assertIn("20 * Math.log10", self.app)
        self.assertIn("a.rms_level.toFixed(6)", self.app)

    def test_static_assets_are_offline_and_utf8_clean(self) -> None:
        combined_ui = self.app + self.html + self.css
        self.assertNotRegex(combined_ui, r"https?://(?:fonts\.|cdn\.)")
        for marker in ("\u00c3", "\u00c2", "\u00e2\u20ac"):
            self.assertNotIn(marker, combined_ui)

    def test_deployment_is_isolated_and_proxy_routes_are_explicit(self) -> None:
        self.assertIn('REMOTE_APP_ROOT="/mnt/jffs2/pluto-noaa-scanner"', self.deploy)
        self.assertIn('APP_ROOT="/mnt/jffs2/pluto-noaa-scanner"', self.undeploy)
        self.assertIn('server.port           = @PORT@', self.lighttpd)
        self.assertIn('/mnt/jffs2/pluto-noaa-scanner/www', self.lighttpd)
        self.assertIn('/tmp/pluto-noaa-scanner/lighttpd.pid', self.lighttpd)
        self.assertIn('"/system/"', self.lighttpd)
        self.assertIn('"/radio/"', self.lighttpd)
        self.assertIn('"127.0.0.1"', self.lighttpd)
        self.assertIn('"port" => 8081', self.lighttpd)
        self.assertNotIn('server.port           = 80\n', self.lighttpd)

    def test_persistent_install_uses_each_storage_class_intentionally(self) -> None:
        self.assertIn("APP_ROOT=/mnt/jffs2/pluto-noaa-scanner", self.installer)
        self.assertIn("AUTORUN=/mnt/jffs2/autorun.sh", self.installer)
        self.assertIn("RUNTIME_DIR=/tmp/pluto-noaa-scanner", self.start_script)
        self.assertIn("MEDIA_INSTALL=/media/pluto-noaa-scanner/install/current", self.installer)
        self.assertIn("# BEGIN pluto-noaa-scanner (managed)", self.installer)
        self.assertIn("# END pluto-noaa-scanner (managed)", self.installer)
        self.assertIn('sed "/^$BEGIN_MARKER$/,/^$END_MARKER$/d"', self.installer)
        self.assertNotIn("/media/", self.lighttpd)
        self.assertNotIn("/media/", self.start_script)

    def test_check_only_preflight_is_non_mutating_and_checks_api_health(self) -> None:
        guarded_stop = re.search(
            r'if \[ "\$CHECK_ONLY" -eq 0 \]; then(?P<body>.*?)\nfi',
            self.deploy,
            re.DOTALL,
        )
        self.assertIsNotNone(guarded_stop)
        self.assertIn('$REMOTE_INIT stop', guarded_stop.group("body"))
        self.assertIn("http://127.0.0.1:8081/system/health", self.deploy)
        self.assertIn("resident API OK", self.deploy)


if __name__ == "__main__":
    unittest.main(verbosity=2)
