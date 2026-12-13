"""Robotic-voice detector and corrector on synthetic speech: detection, correction, bit-identity."""

from __future__ import annotations

import json
import wave
from pathlib import Path

import numpy as np
import numpy.typing as npt
import pytest

from replay import voice_derobot as derobot
from replay import voice_judge as judge
from replay import voice_repair as repair
from replay.core import ReplayError

RATE = 44_100


def _harmonic_voice(
    t: npt.NDArray[np.float64], f0: float, *, robotic: bool
) -> npt.NDArray[np.float64]:
    """Synthetic periodic vowel: gentle natural rolloff vs harsh 2-5 kHz buzz + 6 kHz cliff."""
    signal = np.zeros_like(t)
    for k in range(1, 36):
        freq = f0 * k
        if freq >= 9500.0:
            break
        if robotic:
            if freq < 1200.0:
                amp = 0.14 / (k**0.8)
            elif 2000.0 <= freq <= 5000.0:
                amp = 0.065  # abnormally strong metallic midrange harmonics
            elif freq >= 5800.0:
                amp = 0.0005  # sharp cliff carved above 6 kHz
            else:
                amp = 0.02
        else:
            # Natural -12 dB/octave rolloff with gentle upper air through 8 kHz
            amp = 0.22 / (k**1.55)
        signal += amp * np.sin(2.0 * np.pi * freq * t + 0.3 * k)
    return signal


def synthetic_with_robotic_span(seconds: float = 6.0) -> npt.NDArray[np.float64]:
    """Natural voiced speech with one robotic span (2.0..2.8s) and one unvoiced sibilant burst."""
    rng = np.random.default_rng(42)
    t = np.arange(int(seconds * RATE)) / RATE
    normal = _harmonic_voice(t, 240.0, robotic=False)
    robotic = _harmonic_voice(t, 255.0, robotic=True)

    # Smoothly separate normal speech, robotic span (2.0..2.8s), and unvoiced sibilant (4.5..4.8s).
    robot_mask = ((t >= 2.0) & (t <= 2.8)).astype(np.float64)
    sib_mask = ((t >= 4.5) & (t <= 4.8)).astype(np.float64)
    # Crossfade masks over 15 ms so boundaries stay click-free
    kernel = np.hanning(int(0.03 * RATE))
    kernel /= kernel.sum()
    robot_env = np.convolve(robot_mask, kernel, mode="same")
    sib_env = np.convolve(sib_mask, kernel, mode="same")

    hiss = rng.standard_normal(len(t))
    sibilant = derobot.apply_band(hiss[:, None], derobot.band_filter(RATE, (3500.0, 8500.0)))[:, 0]
    sibilant = sibilant / max(float(np.abs(sibilant).max()), 1e-9) * 0.18

    voice = normal * (1.0 - robot_env) * (1.0 - sib_env) + robotic * robot_env + sibilant * sib_env
    return np.asarray(voice, dtype=np.float64)


def write_wav(path: Path, mono: npt.NDArray[np.float64]) -> Path:
    stereo = np.clip(np.round(np.stack((mono, mono), axis=1) * 32768), -32768, 32767)
    with wave.open(str(path), "wb") as stream:
        stream.setnchannels(2)
        stream.setsampwidth(2)
        stream.setframerate(RATE)
        stream.writeframes(stereo.astype("<i2").tobytes())
    return path


def _band_metrics(path: Path, s0: float, s1: float) -> tuple[float, float]:
    pcm = repair.pcm(path)
    raw = np.asarray(pcm.samples()[int(s0 * RATE) : int(s1 * RATE)], dtype=np.float64) / 32768.0
    mono = raw.mean(axis=1)
    size = 4096
    count = len(mono) // size
    frames = mono[: count * size].reshape(count, size) * np.hanning(size)
    power = (np.abs(np.fft.rfft(frames, axis=1)) ** 2).mean(axis=0)
    freqs = np.fft.rfftfreq(size, 1.0 / RATE)

    def db(lo: float, hi: float) -> float:
        mean_power = float(power[(freqs >= lo) & (freqs <= hi)].mean())
        return float(10.0 * np.log10(max(mean_power, 1e-20)))

    return db(2000, 5000) - db(300, 1200), db(3500, 5500) - db(6000, 9000)


def test_mid_split_and_complement_sum_back_to_input() -> None:
    signal = np.stack((synthetic_with_robotic_span(0.5),) * 2, axis=1)
    low, mid = derobot.split_mid(signal, RATE)
    assert np.allclose(low + mid, signal, atol=1e-14)
    low_tone = np.stack((np.sin(2.0 * np.pi * 250.0 * np.arange(RATE) / RATE),) * 2, axis=1)
    assert float(np.abs(derobot.split_mid(low_tone, RATE)[1][1000:-1000]).max()) < 0.01


def test_robotic_span_is_detected_corrected_and_passes_voice_judge(tmp_path: Path) -> None:
    source = write_wav(tmp_path / "voice.wav", synthetic_with_robotic_span(9.0))
    result = derobot.run(source, tmp_path / "out")
    output = tmp_path / "out/vocals.wav"

    assert result["voice"] == {"path": str(output), "sha256": repair.digest(output)}
    assert int(str(result["detectedSpans"])) == 1
    spans = result["spans"]
    assert isinstance(spans, list) and len(spans) == 1
    span = spans[0]
    assert 1.9 <= float(span["start"]) <= 2.15
    assert 2.65 <= float(span["end"]) <= 2.95

    mid_before, cliff_before = _band_metrics(source, 2.1, 2.7)
    mid_after, cliff_after = _band_metrics(output, 2.1, 2.7)
    # Harsh 2-5 kHz buzz is attenuated and 6-9 kHz cliff is reduced.
    assert mid_after <= mid_before - 4.0
    assert cliff_after <= cliff_before - 5.0

    # Normal speech and unvoiced sibilant remain bit-identical outside the robotic span.
    before = np.asarray(repair.pcm(source).samples(), dtype=np.int16)
    after = np.asarray(repair.pcm(output).samples(), dtype=np.int16)
    assert np.array_equal(before[: int(1.5 * RATE)], after[: int(1.5 * RATE)])
    assert np.array_equal(
        before[int(4.4 * RATE) : int(4.9 * RATE)], after[int(4.4 * RATE) : int(4.9 * RATE)]
    )

    # Judge passes cleanly on the whole clip.
    judged = judge.judged(source, output, judge.same_windows(len(before), RATE, count=2))
    assert judged["passed"] is True

    # Receipt is reused on a second call.
    receipt = json.loads((tmp_path / "out/receipt.json").read_text(encoding="utf-8"))
    assert derobot.run(source, tmp_path / "out") == receipt


def test_clean_voice_and_short_silence_are_copied_unchanged(tmp_path: Path) -> None:
    t = np.arange(int(2.0 * RATE)) / RATE
    clean = write_wav(tmp_path / "clean.wav", _harmonic_voice(t, 220.0, robotic=False))
    result = derobot.run(clean, tmp_path / "out_clean")
    assert result["detectedSpans"] == 0
    assert result["changedSeconds"] == 0.0
    assert repair.digest(tmp_path / "out_clean/vocals.wav") == repair.digest(clean)

    tiny = write_wav(tmp_path / "tiny.wav", np.zeros(512, dtype=np.float64))
    tiny_res = derobot.run(tiny, tmp_path / "out_tiny")
    assert tiny_res["voicedFrames"] == 0
    assert tiny_res["changedSeconds"] == 0.0

    silent = write_wav(tmp_path / "silent.wav", np.zeros(RATE, dtype=np.float64))
    silent_res = derobot.run(silent, tmp_path / "out_silent")
    assert silent_res["voicedFrames"] == 0
    assert silent_res["changedSeconds"] == 0.0


def test_layout_change_is_refused(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    source = write_wav(tmp_path / "voice.wav", synthetic_with_robotic_span(3.0))
    voice = repair.pcm(source)
    real = repair.pcm
    calls: list[Path] = []

    def changed(path: Path) -> repair.Pcm:
        calls.append(path)
        return real(path) if len(calls) == 1 else repair.Pcm(path, voice.offset, 1, 2, RATE)

    monkeypatch.setattr(repair, "pcm", changed)
    with pytest.raises(ReplayError, match="changed its length"):
        derobot.deroboted(voice, tmp_path / "out.wav")


def test_cli_prints_summary_and_respects_max_reduction(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    source = write_wav(tmp_path / "voice.wav", synthetic_with_robotic_span(4.0))
    assert derobot.main([str(source), str(tmp_path / "out"), "--max-reduction-db", "4"]) == 0
    printed = json.loads(capsys.readouterr().out)
    assert set(printed) == {"voice", "detectedSpans", "maxReductionDb", "changedSeconds"}
    assert float(printed["maxReductionDb"]) <= 4.01
