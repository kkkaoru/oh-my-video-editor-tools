"""The spectrum artifact: a tone must land in its own band, and the bytes must round-trip.

The Viewer reads this file instead of measuring a delivery every time its window opens
(user, 2026-12-13), so the numbers here and the drawing there have to agree: a tone measured here
must be the loudest band a person sees.
"""

from __future__ import annotations

import math
import subprocess
from pathlib import Path

import numpy as np
import pytest

from replay import audio_spectrum


def tone(hz: float, seconds: float = 1.0) -> np.ndarray:
    samples = np.arange(int(audio_spectrum.RATE * seconds))
    return np.sin(2 * math.pi * hz * samples / audio_spectrum.RATE)


def test_a_tone_lands_in_the_band_that_holds_it() -> None:
    for hz in (200.0, 1_000.0, 3_000.0):
        spectrum = audio_spectrum.measure(tone(hz), 1.0)
        loudest = int(np.argmax(spectrum.levels[10]))
        edges = audio_spectrum._band_edges()
        nyquist = audio_spectrum.RATE / 2
        bins = audio_spectrum.SIZE // 2
        expected = int(np.searchsorted(edges, hz / nyquist * bins, side="right") - 1)
        assert abs(loudest - expected) <= 1, f"{hz} Hz landed in band {loudest}, not {expected}"
        assert spectrum.levels[10, loudest] > -20


def test_silence_stays_at_the_floor() -> None:
    spectrum = audio_spectrum.measure(np.zeros(audio_spectrum.RATE, dtype=np.float64), 1.0)
    assert spectrum.columns > 0
    assert float(np.max(spectrum.levels)) == audio_spectrum.FLOOR_DB
    assert spectrum.loudness(0) == audio_spectrum.FLOOR_DB


def test_a_full_scale_tone_reads_near_zero_dbfs() -> None:
    spectrum = audio_spectrum.measure(tone(1_000.0), 1.0)
    assert -6.0 < float(np.max(spectrum.levels)) <= 0.0


def test_the_artifact_round_trips_and_rejects_other_files(tmp_path: Path) -> None:
    movie = tmp_path / "2026-12-13_11-59-36_JST_youtube-8H1xez9Zi9s-review.mp4"
    measured = audio_spectrum.measure(tone(440.0, 0.5), 0.5)
    written = audio_spectrum.write(movie, measured)
    assert written == audio_spectrum.sidecar(movie)
    assert written.name.endswith(".spectrum.bin")

    read = audio_spectrum.read(written)
    assert read is not None
    assert (read.columns, read.bands) == (measured.columns, measured.bands)
    assert read.duration == measured.duration
    assert np.array_equal(read.levels, measured.levels)

    # A file that is not this format, and a truncated one, are both refused rather than guessed.
    assert audio_spectrum.read(tmp_path / "missing.spectrum.bin") is None
    junk = tmp_path / "junk.spectrum.bin"
    junk.write_bytes(b"not a spectrum at all")
    assert audio_spectrum.read(junk) is None
    cut = tmp_path / "cut.spectrum.bin"
    cut.write_bytes(written.read_bytes()[:-8])
    assert audio_spectrum.read(cut) is None


def test_the_artifact_has_one_header_and_no_padding(tmp_path: Path) -> None:
    """The Viewer parses these bytes, so the layout is a contract, not an implementation detail."""
    measured = audio_spectrum.Spectrum(np.zeros((3, audio_spectrum.BANDS), dtype=np.int8), 12.5)
    written = audio_spectrum.write(tmp_path / "m.mp4", measured)
    assert written is not None
    raw = written.read_bytes()
    assert raw[:5] == audio_spectrum.MAGIC
    assert len(raw) == audio_spectrum.HEADER.size + 3 * audio_spectrum.BANDS
    assert audio_spectrum.HEADER.unpack_from(raw, 0)[1:] == (
        audio_spectrum.FRAMES_PER_SECOND,
        audio_spectrum.BANDS,
        3,
        12.5,
    )


def test_a_column_outside_the_artifact_reads_the_floor() -> None:
    """The Viewer asks for the column under its cursor, which can be past the last one."""
    spectrum = audio_spectrum.measure(tone(440.0, 0.2), 0.2)
    assert spectrum.loudness(-1) == audio_spectrum.FLOOR_DB
    assert spectrum.loudness(spectrum.columns) == audio_spectrum.FLOOR_DB


def test_a_column_of_zero_power_reads_the_floor() -> None:
    """Level -128 is the stored floor; its power must not become a -inf decibel."""
    levels = np.full((2, audio_spectrum.BANDS), -128, dtype=np.int8)
    spectrum = audio_spectrum.Spectrum(levels, 0.01)
    assert spectrum.loudness(0) == audio_spectrum.FLOOR_DB


def test_unreadable_audio_measures_nothing_rather_than_failing(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A missing or failing ffmpeg leaves no artifact; the Viewer then measures the movie itself."""
    movie = tmp_path / "m.mp4"
    movie.write_bytes(b"x")

    def missing(command: tuple[str, ...], **_: object) -> subprocess.CompletedProcess[bytes]:
        raise OSError("no ffmpeg here")

    monkeypatch.setattr(subprocess, "run", missing)
    assert audio_spectrum.read_audio("ffmpeg", movie).columns == 0

    def failed(command: tuple[str, ...], **_: object) -> subprocess.CompletedProcess[bytes]:
        return subprocess.CompletedProcess(command, 1, b"", b"broken")

    monkeypatch.setattr(subprocess, "run", failed)
    assert audio_spectrum.read_audio("ffmpeg", movie).columns == 0

    def silent(command: tuple[str, ...], **_: object) -> subprocess.CompletedProcess[bytes]:
        return subprocess.CompletedProcess(command, 0, b"", b"")

    monkeypatch.setattr(subprocess, "run", silent)
    assert audio_spectrum.read_audio("ffmpeg", movie).columns == 0


def test_read_audio_measures_the_decoded_samples(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The length comes from the decoded samples, so a movie needs no second pass."""
    movie = tmp_path / "m.mp4"
    movie.write_bytes(b"x")
    samples = tone(1_000.0, 0.5).astype("<f4")

    def decode(command: tuple[str, ...], **_: object) -> subprocess.CompletedProcess[bytes]:
        return subprocess.CompletedProcess(command, 0, samples.tobytes(), b"")

    monkeypatch.setattr(subprocess, "run", decode)
    spectrum = audio_spectrum.read_audio("ffmpeg", movie)
    assert spectrum.duration == pytest.approx(samples.size / audio_spectrum.RATE)
    assert spectrum.columns > 0


def test_a_file_shorter_than_its_header_is_refused(tmp_path: Path) -> None:
    """A truncated header is not a version to guess at."""
    stub = tmp_path / "stub.spectrum.bin"
    stub.write_bytes(b"RSPS3")
    assert audio_spectrum.read(stub) is None


def test_the_backfill_command_reports_what_it_cannot_measure(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    """`python -m replay.audio_spectrum` is the backfill for deliveries made before the artifact."""
    assert audio_spectrum.main([str(tmp_path / "absent.mp4")]) == 1
    assert "missing" in capsys.readouterr().out

    movie = tmp_path / "2026-12-13_11-59-36_JST_youtube-8H1xez9Zi9s-review.mp4"
    movie.write_bytes(b"x")
    empty = audio_spectrum.Spectrum(np.zeros((0, audio_spectrum.BANDS), dtype=np.int8), 0.0)
    monkeypatch.setattr(audio_spectrum, "read_audio", lambda ffmpeg, path: empty)
    assert audio_spectrum.main([str(movie)]) == 1
    assert "no audio" in capsys.readouterr().out

    measured = audio_spectrum.measure(tone(440.0, 0.5), 0.5)
    monkeypatch.setattr(audio_spectrum, "read_audio", lambda ffmpeg, path: measured)
    assert audio_spectrum.main([str(movie), "--ffmpeg", "ffmpeg"]) == 0
    written = capsys.readouterr().out
    assert "columns=" in written
    assert audio_spectrum.read(audio_spectrum.sidecar(movie)) is not None
