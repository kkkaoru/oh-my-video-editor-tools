"""Detect and soften metallic / robotic voiced spans in a delivered voice track.

Dynamic noise suppression or speech enhancement in a broadcast chain can misclassify sustained
voiced speech as noise: it carves a sharp cliff above ~6 kHz while leaving 2-5 kHz harmonics
abnormally prominent relative to the voice's own fundamental body (0.3-1.2 kHz). That produces a
hollow, metallic, robotic timbre even when the recording never clips.

This pure-DSP, recording-adaptive stage corrects only those spans and leaves everything else
bit-identical:

1. **Detection (Pass 1)**: measures every 10 ms frame's voiced harmonicity (normalised
   autocorrelation in ``F0_RANGE_HZ``), midrange ratio (``MID_BAND_HZ`` minus ``BODY_BAND_HZ``),
   and upper-harmonic cliff (``SHOULDER_BAND_HZ`` minus ``AIR_BAND_HZ``). Thresholds derive from
   the recording's own voiced medians plus fixed margins, so naturally bright or dark speakers do
   not false-trigger, and unvoiced sibilants (low harmonicity) are left untouched.
2. **Correction (Pass 2)**: inside contiguous spans of at least ``MIN_SPAN_SECONDS``,
   - dynamically attenuates the harsh ``MID_BAND_HZ`` band with a zero-phase Hann-windowed sinc
     FIR complement split (preserving vertical phase coherence), up to ``--max-reduction-db``;
   - where the upper-harmonic cliff exceeds the recording's baseline, blends a small, level-capped
     amount of pitch-locked ``AIR_BAND_HZ`` harmonics excited from the speaker's own
     ``EXCITE_BAND_HZ`` band so the hollowed 6-9 kHz region recovers natural air without hiss.

``python -m replay.voice_derobot VOICE DIRECTORY`` writes ``DIRECTORY/vocals.wav`` and
``DIRECTORY/receipt.json``; an existing receipt is reused.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
from collections.abc import Sequence
from dataclasses import asdict, dataclass
from pathlib import Path

import numpy as np
import numpy.typing as npt

from replay import voice_repair as repair
from replay.core import ReplayError

Floats = npt.NDArray[np.float64]

VERSION = 1
BODY_BAND_HZ = (300.0, 1200.0)
MID_BAND_HZ = (2000.0, 5000.0)
SHOULDER_BAND_HZ = (3500.0, 5500.0)
EXCITE_BAND_HZ = (3000.0, 4500.0)
AIR_BAND_HZ = (6000.0, 9000.0)
F0_RANGE_HZ = (70.0, 420.0)
TAPS = 255
FRAME_SIZE = 2048
HOP_SECONDS = 0.01  # 10 ms control rate
AUDIBLE_RANGE_DB = 30.0
MIN_AUDIBLE_DB = -45.0
VOICED_HARMONICITY = 0.70
EXTREME_HARMONICITY = 0.85
MIN_VOICED_FRAMES = 20
MID_MARGIN_DB = 10.0
MIN_MID_REL_DB = -10.0  # fixed floor: a 2-5 kHz band quieter than -10 dB vs body is never harsh
CLIFF_MARGIN_DB = 4.0
MIN_CLIFF_DB = 20.0  # fixed floor: a gentler 5->7 kHz slope is normal voice rolloff
EXTREME_MID_EXCESS_DB = 5.0  # additional dB above mid threshold for severe metallic saturation
MID_RATIO = 0.75
MAX_REDUCTION_DB = 8.0
MAX_AIR_RESTORE_DB = 8.0
MIN_AIR_DROP_DB = 18.0  # restored 6-9 kHz stays at least this far below 3.5-5.5 kHz
AIR_TARGET_OFFSET_DB = 2.0  # aim slightly gentler than the recording's median drop
MIN_SPAN_SECONDS = 0.12
GAP_BRIDGE_SECONDS = 0.12
ATTACK_SECONDS = 0.025
RELEASE_SECONDS = 0.09
PASS_DB = 0.01
PASS_AIR = 1e-4
BLOCK_SECONDS = 30
FULL_SCALE = 32768
EPSILON = 1e-12


@dataclass(frozen=True)
class Span:
    start: float
    end: float
    peakMidExcessDb: float
    peakCliffExcessDb: float
    maxReductionDb: float


@dataclass(frozen=True)
class Analysis:
    rate: int
    hop: int
    frames: int
    voiced_frames: int
    baseline_mid_rel_db: float
    baseline_cliff_db: float
    mid_gain_db: Floats
    air_target_gain: Floats
    spans: tuple[Span, ...]


def band_filter(rate: int, band_hz: tuple[float, float]) -> Floats:
    """Zero-phase Hann-windowed sinc band-pass filter for ``band_hz``."""
    t = np.arange(TAPS) - TAPS // 2
    low, high = (2 * hz / rate for hz in band_hz)
    return np.asarray((high * np.sinc(high * t) - low * np.sinc(low * t)) * np.hanning(TAPS))


def apply_band(channels: Floats, taps: Floats) -> Floats:
    """Convolve ``channels`` (samples x channels) with zero-phase ``taps`` via FFT."""
    size = 1 << (len(channels) + len(taps) - 2).bit_length()
    spectrum = np.fft.rfft(channels, n=size, axis=0) * np.fft.rfft(taps, n=size)[:, None]
    full = np.fft.irfft(spectrum, n=size, axis=0)
    half = len(taps) // 2
    return np.asarray(full[half : half + len(channels)])


def split_mid(channels: Floats, rate: int) -> tuple[Floats, Floats]:
    """Exact complement and ``MID_BAND_HZ`` band: they sum back to ``channels``."""
    mid = apply_band(channels, band_filter(rate, MID_BAND_HZ))
    return channels - mid, mid


def blocks_of(total_frames: int, step: int) -> list[tuple[int, int, int, int]]:
    """``(read_start, read_stop, keep_start, keep_stop)`` with ``TAPS`` overlap at each edge."""
    reach = TAPS
    return [
        (
            max(0, start - reach),
            min(total_frames, start + step + reach),
            start,
            min(total_frames, start + step),
        )
        for start in range(0, total_frames, step)
    ]


def _smooth_envelope(target: Floats, hop_seconds: float, *, negative: bool) -> Floats:
    """Asymmetric one-pole smoothing: fast attack when engaging, gentle release when recovering."""
    attack = float(np.exp(-hop_seconds / ATTACK_SECONDS))
    release = float(np.exp(-hop_seconds / RELEASE_SECONDS))
    output = np.empty_like(target)
    value = 0.0
    for index, wanted in enumerate(target.tolist()):
        engaging = (wanted < value) if negative else (wanted > value)
        weight = attack if engaging else release
        value = weight * value + (1.0 - weight) * wanted
        output[index] = value
    return output


def _extract_frame_features(
    mono: Floats, rate: int, hop: int
) -> tuple[Floats, Floats, Floats, Floats, Floats]:
    """Per-frame RMS (dB), harmonicity, mid_rel_db, cliff_db, and shoulder_rms."""
    if len(mono) < FRAME_SIZE:
        empty = np.zeros(0, dtype=np.float64)
        return empty, empty, empty, empty, empty
    count = (len(mono) - FRAME_SIZE) // hop + 1
    window = np.hanning(FRAME_SIZE)
    frames = np.lib.stride_tricks.sliding_window_view(mono, FRAME_SIZE)[::hop][:count]
    rms = np.sqrt(np.mean(frames * frames, axis=1) + EPSILON)
    rms_db = 20.0 * np.log10(rms)

    windowed = frames * window
    spectrum = np.abs(np.fft.rfft(windowed, n=FRAME_SIZE, axis=1)) ** 2
    freqs = np.fft.rfftfreq(FRAME_SIZE, 1.0 / rate)

    def band_mean(band_hz: tuple[float, float]) -> Floats:
        mask = (freqs >= band_hz[0]) & (freqs <= band_hz[1])
        return np.asarray(np.mean(spectrum[:, mask], axis=1) + 1e-20, dtype=np.float64)

    body = band_mean(BODY_BAND_HZ)
    mid = band_mean(MID_BAND_HZ)
    shoulder = band_mean(SHOULDER_BAND_HZ)
    air = band_mean(AIR_BAND_HZ)
    mid_rel_db = 10.0 * np.log10(mid / body)
    cliff_db = 10.0 * np.log10(shoulder / air)

    # Normalised autocorrelation over the F0 lag range identifies periodic voiced speech.
    ac_fft = np.abs(np.fft.rfft(windowed, n=2 * FRAME_SIZE, axis=1)) ** 2
    ac = np.fft.irfft(ac_fft, n=2 * FRAME_SIZE, axis=1)[:, :FRAME_SIZE]
    ac_zero = np.maximum(ac[:, :1], 1e-20)
    low_lag = max(1, int(rate / F0_RANGE_HZ[1]))
    high_lag = min(FRAME_SIZE - 1, int(rate / F0_RANGE_HZ[0]))
    harmonicity = np.max(ac[:, low_lag : high_lag + 1] / ac_zero, axis=1)
    shoulder_air_ratio = np.sqrt(shoulder / np.maximum(air, 1e-20))
    return rms_db, harmonicity, mid_rel_db, cliff_db, shoulder_air_ratio


def _keep_spans(
    mask: npt.NDArray[np.bool_], min_frames: int, bridge_frames: int
) -> list[tuple[int, int]]:
    """Bridge short gaps inside robotic spans and keep spans at least ``min_frames`` long."""
    if not mask.any():
        return []
    bridged = mask.copy()
    indices = np.flatnonzero(bridged)
    for left, right in zip(indices[:-1], indices[1:], strict=True):
        gap = int(right - left - 1)
        if 0 < gap <= bridge_frames:
            bridged[left + 1 : right] = True
    padded = np.concatenate(([False], bridged, [False]))
    edges = np.diff(padded.astype(np.int8))
    starts = np.flatnonzero(edges == 1)
    ends = np.flatnonzero(edges == -1)
    return [(int(s), int(e)) for s, e in zip(starts, ends, strict=True) if int(e - s) >= min_frames]


def analyze_pcm(voice: repair.Pcm, max_reduction_db: float = MAX_REDUCTION_DB) -> Analysis:
    """Pass 1: measure recording voiced baselines, detect robotic spans and build control curves."""
    hop = max(1, round(voice.rate * HOP_SECONDS))
    hop_seconds = hop / voice.rate
    data = voice.samples()
    step = (voice.rate * BLOCK_SECONDS // hop) * hop
    rms_parts: list[Floats] = []
    harm_parts: list[Floats] = []
    mid_parts: list[Floats] = []
    cliff_parts: list[Floats] = []

    for start in range(0, voice.frames, step):
        stop = min(voice.frames, start + step + FRAME_SIZE - hop)
        block = np.asarray(data[start:stop], dtype=np.float64) / FULL_SCALE
        mono = block.mean(axis=1) if block.ndim == 2 else block
        if len(mono) < FRAME_SIZE:
            break
        rms_db, harm, mid_rel, cliff, _ = _extract_frame_features(mono, voice.rate, hop)
        expected = min(len(rms_db), max(0, (min(voice.frames, start + step) - start) // hop))
        if expected <= 0:
            expected = len(rms_db)
        rms_parts.append(rms_db[:expected])
        harm_parts.append(harm[:expected])
        mid_parts.append(mid_rel[:expected])
        cliff_parts.append(cliff[:expected])

    if not rms_parts:
        empty = np.zeros(0, dtype=np.float64)
        return Analysis(voice.rate, hop, 0, 0, 0.0, 0.0, empty, empty, ())

    rms_all = np.concatenate(rms_parts)
    harm_all = np.concatenate(harm_parts)
    mid_all = np.concatenate(mid_parts)
    cliff_all = np.concatenate(cliff_parts)
    total = len(rms_all)

    audible_floor = max(float(np.percentile(rms_all, 95)) - AUDIBLE_RANGE_DB, MIN_AUDIBLE_DB)
    voiced = (rms_all >= audible_floor) & (harm_all >= VOICED_HARMONICITY)
    voiced_count = int(np.count_nonzero(voiced))
    if voiced_count < MIN_VOICED_FRAMES:
        zeros = np.zeros(total, dtype=np.float64)
        return Analysis(voice.rate, hop, total, voiced_count, 0.0, 0.0, zeros, zeros, ())

    baseline_mid = float(np.median(mid_all[voiced]))
    baseline_cliff = float(np.median(cliff_all[voiced]))
    mid_threshold = max(baseline_mid + MID_MARGIN_DB, MIN_MID_REL_DB)
    cliff_threshold = max(baseline_cliff + CLIFF_MARGIN_DB, MIN_CLIFF_DB)

    mid_excess = np.maximum(0.0, mid_all - mid_threshold)
    cliff_excess = np.maximum(0.0, cliff_all - cliff_threshold)
    robot_raw = (
        voiced
        & (mid_excess > 0.0)
        & (
            (cliff_excess > 0.0)
            | ((mid_excess >= EXTREME_MID_EXCESS_DB) & (harm_all >= EXTREME_HARMONICITY))
        )
    )

    min_frames = max(1, round(MIN_SPAN_SECONDS / hop_seconds))
    bridge_frames = max(0, round(GAP_BRIDGE_SECONDS / hop_seconds))
    kept = _keep_spans(robot_raw, min_frames, bridge_frames)

    target_mid = np.zeros(total, dtype=np.float64)
    target_air = np.zeros(total, dtype=np.float64)
    spans: list[Span] = []

    for start_f, end_f in kept:
        # Once a robotic span is confirmed, steer harsh 2-5 kHz back toward the recording's own
        # voiced median (baseline + 3 dB), capped at max_reduction_db.
        span_mid_excess = mid_excess[start_f:end_f]
        above_baseline = np.maximum(0.0, mid_all[start_f:end_f] - (baseline_mid + 3.0))
        reduction = np.minimum(max_reduction_db, above_baseline * MID_RATIO)
        target_mid[start_f:end_f] = -reduction

        # Restore 6-9 kHz air only where the cliff exceeds the recording's natural drop.
        span_cliff_excess = cliff_excess[start_f:end_f]
        desired_drop_db = np.maximum(MIN_AIR_DROP_DB, baseline_cliff + AIR_TARGET_OFFSET_DB)
        # Amount of air amplitude relative to 3.5-5.5 kHz shoulder to synthesize smoothly
        air_db = np.minimum(MAX_AIR_RESTORE_DB, span_cliff_excess)
        # Convert excess cliff into a gentle mixing ratio bounded by desired_drop_db and depth.
        depth_scale = max(0.0, min(1.0, max_reduction_db / MAX_REDUCTION_DB))
        active_cliff = span_cliff_excess > 0.0
        mix = np.where(
            active_cliff,
            depth_scale
            * (10.0 ** (-desired_drop_db / 20.0))
            * np.minimum(1.0, air_db / MAX_AIR_RESTORE_DB),
            0.0,
        )
        target_air[start_f:end_f] = mix

        spans.append(
            Span(
                start=round(start_f * hop_seconds, 3),
                end=round(end_f * hop_seconds, 3),
                peakMidExcessDb=round(float(span_mid_excess.max()), 2),
                peakCliffExcessDb=round(float(span_cliff_excess.max()), 2),
                maxReductionDb=round(float(reduction.max()), 2),
            )
        )

    mid_gain = _smooth_envelope(target_mid, hop_seconds, negative=True)
    air_gain = _smooth_envelope(target_air, hop_seconds, negative=False)
    return Analysis(
        rate=voice.rate,
        hop=hop,
        frames=total,
        voiced_frames=voiced_count,
        baseline_mid_rel_db=round(baseline_mid, 2),
        baseline_cliff_db=round(baseline_cliff, 2),
        mid_gain_db=mid_gain,
        air_target_gain=air_gain,
        spans=tuple(spans),
    )


def correct_block(
    signal: Floats,
    mid_gain_db: Floats,
    air_mix: Floats,
    rate: int,
    *,
    mid_taps: Floats | None = None,
    excite_taps: Floats | None = None,
    air_taps: Floats | None = None,
) -> Floats:
    """Apply zero-phase midrange attenuation and pitch-locked upper-harmonic air restoration."""
    m_taps = band_filter(rate, MID_BAND_HZ) if mid_taps is None else mid_taps
    mid = apply_band(signal, m_taps)
    low = signal - mid
    result = low + mid * (10.0 ** (mid_gain_db / 20.0))[:, None]

    if float(air_mix.max(initial=0.0)) > PASS_AIR:
        e_taps = band_filter(rate, EXCITE_BAND_HZ) if excite_taps is None else excite_taps
        a_taps = band_filter(rate, AIR_BAND_HZ) if air_taps is None else air_taps
        excite_src = apply_band(signal, e_taps)
        # Full-wave rectification of 3-4.5 kHz harmonics generates exact pitch-locked 6-9 kHz
        # overtones; band-passing strips DC and out-of-band products.
        rectified = np.abs(excite_src)
        air_gen = apply_band(rectified, a_taps)
        # Normalise generated air amplitude to match the source 3-4.5 kHz envelope before scaling.
        src_rms = np.sqrt(np.mean(excite_src * excite_src, axis=0) + EPSILON)
        gen_rms = np.sqrt(np.mean(air_gen * air_gen, axis=0) + EPSILON)
        normalised_air = air_gen * (src_rms / gen_rms)[None, :]
        result = result + normalised_air * air_mix[:, None]
    return np.asarray(result, dtype=np.float64)


def deroboted(
    voice: repair.Pcm,
    output: Path,
    max_reduction_db: float = MAX_REDUCTION_DB,
) -> dict[str, object]:
    """Write the corrected voice to ``output`` and return receipt measurements."""
    analysis = analyze_pcm(voice, max_reduction_db=max_reduction_db)
    staged = output.with_name(f".{output.name}.partial")
    shutil.copyfile(voice.path, staged)

    changed = processed_samples = 0
    if analysis.spans:
        target = repair.pcm(staged).samples("r+")
        data = voice.samples()
        mid_taps = band_filter(voice.rate, MID_BAND_HZ)
        excite_taps = band_filter(voice.rate, EXCITE_BAND_HZ)
        air_taps = band_filter(voice.rate, AIR_BAND_HZ)
        step = (voice.rate * BLOCK_SECONDS // analysis.hop) * analysis.hop
        frame_centers = np.arange(analysis.frames) * analysis.hop + FRAME_SIZE / 2.0

        for low, high, keep, stop in blocks_of(voice.frames, step):
            positions = np.arange(keep, stop, dtype=np.float64)
            per_mid = np.interp(positions, frame_centers, analysis.mid_gain_db)
            per_air = np.interp(positions, frame_centers, analysis.air_target_gain)
            active = (per_mid < -PASS_DB) | (per_air > PASS_AIR)
            if not active.any():
                continue

            signal = np.asarray(data[low:high], dtype=np.float64) / FULL_SCALE
            pad_mid = np.zeros(high - low, dtype=np.float64)
            pad_air = np.zeros(high - low, dtype=np.float64)
            pad_mid[keep - low : stop - low] = per_mid
            pad_air[keep - low : stop - low] = per_air
            corrected = correct_block(
                signal,
                pad_mid,
                pad_air,
                voice.rate,
                mid_taps=mid_taps,
                excite_taps=excite_taps,
                air_taps=air_taps,
            )[keep - low : stop - low]
            values = np.clip(np.round(corrected * FULL_SCALE), -FULL_SCALE, FULL_SCALE - 1)
            original = np.asarray(data[keep:stop])
            block_out = original.copy()
            block_out[active] = values[active].astype(np.int16)
            changed += int(np.count_nonzero((block_out != original).any(axis=1)))
            processed_samples += int(np.count_nonzero(active))
            target[keep:stop] = block_out
        target.flush()
        del target

    written = repair.pcm(staged)
    if (written.frames, written.channels, written.rate) != (
        voice.frames,
        voice.channels,
        voice.rate,
    ):
        raise ReplayError("The deroboted voice changed its length, channels or rate")
    os.replace(staged, output)
    return {
        "voicedFrames": analysis.voiced_frames,
        "baselineMidRelDb": analysis.baseline_mid_rel_db,
        "baselineCliffDb": analysis.baseline_cliff_db,
        "detectedSpans": len(analysis.spans),
        "spans": [asdict(span) for span in analysis.spans],
        "maxReductionDb": round(float(-analysis.mid_gain_db.min(initial=0.0)), 2),
        "processedSeconds": round(processed_samples / voice.rate, 3),
        "changedSeconds": round(changed / voice.rate, 3),
        "changedShare": round(changed / voice.frames, 6) if voice.frames else 0.0,
    }


def run(
    voice_path: Path,
    directory: Path,
    max_reduction_db: float = MAX_REDUCTION_DB,
) -> dict[str, object]:
    receipt = directory / "receipt.json"
    if receipt.exists():
        return dict(json.loads(receipt.read_text(encoding="utf-8")))
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    voice = repair.pcm(voice_path)
    output = directory / "vocals.wav"
    measured = deroboted(voice, output, max_reduction_db=max_reduction_db)
    result: dict[str, object] = {
        "version": VERSION,
        "input": {"path": str(voice_path), "sha256": repair.digest(voice_path)},
        "voice": {"path": str(output), "sha256": repair.digest(output)},
        **measured,
        "qualityApproved": False,
    }
    repair.write_json(receipt, result)
    return result


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("voice", type=Path, help="the voice (16-bit PCM WAV)")
    parser.add_argument("directory", type=Path, help="where the corrected voice and receipt go")
    parser.add_argument("--max-reduction-db", type=float, default=MAX_REDUCTION_DB)
    args = parser.parse_args(argv)
    result = run(args.voice, args.directory, args.max_reduction_db)
    print(
        json.dumps(
            {
                key: result[key]
                for key in ("voice", "detectedSpans", "maxReductionDb", "changedSeconds")
            }
        )
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
