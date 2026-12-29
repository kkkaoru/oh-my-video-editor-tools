"""A movie's spectrogram, measured once during processing and read by the Viewer.

The Viewer's spectrum window can measure a movie's audio itself, but that work belongs to
processing: a delivery is opened many times, measured once (user, 2026-12-13). The numbers are the
same ones `TranscriptViewer`'s ``AudioSpectrogram`` computes -- 16 kHz mono, a 1024-sample Hann
frame hopped by 1/200 s, 128 log-spaced bands from 60 Hz to 7 kHz, dBFS clamped to [-100, 0] -- so
the window draws a stored movie exactly as it draws a freshly measured one. The window that
measures a delivery nobody has measured writes this artifact itself, so the next open reads it
(user, 2026-12-13: the spectrum's resolution and detail were too low).

The artifact is binary rather than JSON: a 2 h 49 m delivery is 2 M columns of 128 int8 values
(260 MB), which JSON would spend over a gigabyte on to say the same numbers. int8 is the measured
precision and halves what a column costs (user, 2026-12-13: the resolution was still too low).
"""

from __future__ import annotations

import argparse
import math
import struct
import subprocess
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path

import numpy as np
from numpy.lib.stride_tricks import sliding_window_view

from replay import metal_fft

SUFFIX = ".spectrum.bin"
# The format's version: a finer measurement is a new one, and an older artifact is remeasured
# rather than drawn as if it held the detail this one does.
MAGIC = b"RSPS3"
# These four must equal `AudioSpectrogram`'s in TranscriptViewer/Sources/TranscriptCore.
RATE = 16_000
# 1024 samples a column: 7.8 Hz bins, so 128 log bands carry real detail instead of one bin's peak.
SIZE = 1_024
BANDS = 128
FRAMES_PER_SECOND = 200
LOW_HZ = 60.0
HIGH_HZ = 7_000.0
FLOOR_DB = -100.0
# 10 ** (dBFS / 10) by stored level: the envelope sums a band per stored value.
POWER_BY_LEVEL = np.power(10.0, np.arange(-128, 128, dtype=np.float64) / 10.0)
# Frames taken at once: the whole movie's frames would hold gigabytes of float samples.
BLOCK_COLUMNS = 8_192
# `MAGIC`, fps, bands, columns, duration.
HEADER = struct.Struct("<5sHHIf")


@dataclass(frozen=True)
class Spectrum:
    """`levels[column * bands + band]` in dBFS, one column per 1/200 s."""

    levels: np.ndarray
    duration: float
    frames_per_second: int = FRAMES_PER_SECOND
    bands: int = BANDS

    @property
    def columns(self) -> int:
        return int(self.levels.shape[0]) if self.levels.ndim == 2 else 0

    def loudness(self, column: int) -> float:
        """The column's band-power mean: the loudest band alone saturates on speech."""
        if not 0 <= column < self.columns:
            return FLOOR_DB
        power = float(np.sum(POWER_BY_LEVEL[self.levels[column].astype(np.int16) + 128]))
        if power <= 0.0:
            return FLOOR_DB
        return min(0.0, max(FLOOR_DB, 10.0 * math.log10(power / self.bands)))


def sidecar(movie: Path) -> Path:
    """Where the artifact for `movie` lives: beside the delivery, named after it."""
    return movie.with_name(f"{movie.stem}{SUFFIX}")


def _pcm(ffmpeg: str, movie: Path) -> np.ndarray:
    """The movie's audio as mono float32 at ``RATE``: empty when ffmpeg cannot read it."""
    try:
        completed = subprocess.run(
            (
                ffmpeg, "-v", "error", "-i", str(movie), "-vn", "-ac", "1", "-ar", str(RATE),
                "-f", "f32le", "-",
            ),
            capture_output=True,
            check=False,
        )  # fmt: skip
    except OSError:
        # A missing or unrunnable ffmpeg leaves the delivery without an artifact, and the Viewer
        # measures the audio itself: the caption step is not failed for it.
        return np.zeros(0, dtype=np.float32)
    if completed.returncode != 0 or not completed.stdout:
        return np.zeros(0, dtype=np.float32)
    return np.frombuffer(completed.stdout, dtype="<f4")


def _band_edges() -> np.ndarray:
    """Bin edges over the audible speech range, log-spaced as the Viewer draws them."""
    nyquist = RATE / 2
    bins = SIZE // 2
    edges = []
    for band in range(BANDS + 1):
        frequency = LOW_HZ * (HIGH_HZ / LOW_HZ) ** (band / BANDS)
        edges.append(min(bins - 1, max(1, int(round(frequency / nyquist * bins)))))
    return np.asarray(edges, dtype=np.int64)


def measure(samples: np.ndarray, duration: float) -> Spectrum:
    """Band levels for `samples`, using the same window, hop and offset as the Viewer.

    One column per 1/200 s and 128 bands of it: a zoomed window then shows the speech's own detail
    instead of stretching a coarse picture (user, 2026-12-13: 1/100 s and 64 bands were too coarse).
    """
    hop = max(1, round(RATE / FRAMES_PER_SECOND))
    if samples.size < SIZE:
        return Spectrum(np.zeros((0, BANDS), dtype=np.int8), duration)
    columns = (samples.size - SIZE) // hop + 1
    # vDSP's real FFT (what the Viewer uses) scales by 2, and it normalises the Hann window the
    # same way, so a full-scale sine reads about 0 dB in both.
    offset = 20 * math.log10(SIZE / 4)
    window = np.hanning(SIZE).astype(np.float32)
    edges = _band_edges()
    lower = edges[:-1]
    same = edges[1:] == lower
    stop = int(edges[-1])
    starts = np.unique(lower[lower < stop])
    mapping = np.searchsorted(starts, lower)
    levels = np.full((columns, BANDS), FLOOR_DB, dtype=np.float32)
    windows = sliding_window_view(samples, SIZE)
    for first in range(0, columns, BLOCK_COLUMNS):
        last = min(first + BLOCK_COLUMNS, columns)
        frames = windows[first * hop : last * hop : hop].astype(np.float32)
        power = metal_fft.frame_power(frames, window, SIZE)
        # One reduceat per block gives every non-degenerate band's maximum; bands whose next
        # edge repeats theirs cover one bin, the column at their lower edge (exact).
        peaks = np.empty((power.shape[0], BANDS))
        peaks[:, ~same] = np.maximum.reduceat(power[:, :stop], starts, axis=1)[:, mapping[~same]]
        peaks[:, same] = power[:, lower[same]]
        with np.errstate(divide="ignore"):
            decibels = 10 * np.log10(np.maximum(peaks, 1e-30)) - offset
        levels[first:last] = np.clip(decibels, FLOOR_DB, 0.0)
    return Spectrum(np.rint(levels).astype(np.int8), duration)


def read_audio(ffmpeg: str, movie: Path) -> Spectrum:
    """Measure the movie's own audio track. The length comes from the decoded samples, so no
    second pass over the movie is needed to learn it."""
    samples = _pcm(ffmpeg, movie)
    return measure(samples, samples.size / RATE)


def write(movie: Path, spectrum: Spectrum) -> Path | None:
    """Write `spectrum` beside `movie`, atomically: a half-written artifact is never read.

    None when the movie has no measured audio: an empty artifact would make the Viewer draw a
    blank strip instead of measuring the audio it can read.
    """
    if spectrum.columns == 0:
        return None
    target = sidecar(movie)
    target.parent.mkdir(parents=True, exist_ok=True)
    scratch = target.with_name(f"{target.name}.part")
    with scratch.open("wb") as handle:
        handle.write(
            HEADER.pack(
                MAGIC,
                spectrum.frames_per_second,
                spectrum.bands,
                spectrum.columns,
                spectrum.duration,
            )
        )
        handle.write(spectrum.levels.astype(np.int8).tobytes())
    scratch.replace(target)
    return target


def read(path: Path) -> Spectrum | None:
    """The artifact at `path`, or None when it is missing or not this format."""
    try:
        raw = path.read_bytes()
    except OSError:
        return None
    if len(raw) < HEADER.size:
        return None
    magic, fps, bands, columns, duration = HEADER.unpack_from(raw, 0)
    if magic != MAGIC or bands == 0 or columns == 0:
        return None
    expected = HEADER.size + columns * bands
    if len(raw) < expected:
        return None
    levels = np.frombuffer(raw, dtype=np.int8, count=columns * bands, offset=HEADER.size)
    return Spectrum(levels.reshape(columns, bands), duration, fps, bands)


def main(argv: Sequence[str] | None = None) -> int:
    """Write the artifact beside each named movie: the backfill for deliveries made before it."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("movie", type=Path, nargs="+")
    parser.add_argument("--ffmpeg", default="ffmpeg")
    args = parser.parse_args(argv)
    for movie in args.movie:
        if not movie.is_file():
            print(f"missing {movie}")
            return 1
        measured = read_audio(args.ffmpeg, movie)
        if measured.columns == 0:
            print(f"no audio {movie}")
            return 1
        written = write(movie, measured)
        print(f"{written} columns={measured.columns} seconds={measured.duration:.2f}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
