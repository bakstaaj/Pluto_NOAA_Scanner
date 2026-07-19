#!/usr/bin/env python3
"""
Quick sanity check on a captured live.wav snapshot: parses the WAV header
and reports basic stats on the PCM samples (min/max/mean absolute
amplitude, % of samples that are exactly zero, RMS). Distinguishes "real
but quiet" audio from "actual silence" from "corrupt/garbage data" -
useful when the backend telemetry (iio_refills, phase) looks healthy but
nothing audible comes out of the speakers.

Usage:
    python3 debug/check_wav_content.py /tmp/live.wav
"""
import struct
import sys
import wave


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "/tmp/live.wav"
    with wave.open(path, "rb") as w:
        nchannels = w.getnchannels()
        sampwidth = w.getsampwidth()
        framerate = w.getframerate()
        nframes = w.getnframes()
        raw = w.readframes(nframes)

    print(f"channels={nchannels} sampwidth={sampwidth} framerate={framerate} "
          f"nframes={nframes} duration_s={nframes / framerate if framerate else 0:.3f}")

    if sampwidth != 2:
        print(f"Unexpected sample width {sampwidth} (expected 16-bit PCM) - "
              "stopping here, inspect manually.")
        return

    count = len(raw) // 2
    samples = struct.unpack(f"<{count}h", raw[: count * 2])

    zero = sum(1 for s in samples if s == 0)
    absmax = max(abs(s) for s in samples) if samples else 0
    mean_abs = sum(abs(s) for s in samples) / count if count else 0
    rms = (sum(s * s for s in samples) / count) ** 0.5 if count else 0

    print(f"samples={count}")
    print(f"zero_samples={zero} ({100 * zero / count:.1f}%)" if count else "no samples")
    print(f"abs_max={absmax} (of 32767 full scale)")
    print(f"mean_abs_amplitude={mean_abs:.1f}")
    print(f"rms={rms:.1f}")
    print()
    if absmax == 0:
        print("=> Pure digital silence. Backend is producing zero-valued PCM - "
              "not a playback bug, the signal chain itself has nothing in it "
              "(squelch closed, no RF, gain/antenna issue upstream of the app).")
    elif absmax < 300:
        print("=> Real but extremely quiet (near noise-floor) content. Consistent "
              "with earlier pcm_debug.sh findings (~146 mean amplitude at gain 60). "
              "This is probably too quiet to perceive even at max volume - points at "
              "antenna/signal strength rather than app or gain settings.")
    else:
        print("=> Real, non-trivial amplitude content. If you still can't hear "
              "anything, this is a playback/volume issue, not a signal issue - "
              "check OS output device, browser tab mute, and the <audio> "
              "element's volume/muted state.")


if __name__ == "__main__":
    main()
