"""Tests for local Apple Silicon MPS anime-segmentation matting into a single matte movie."""

from __future__ import annotations

import hashlib
import json
import subprocess
from pathlib import Path

import numpy as np
import pytest
from numpy.typing import NDArray

from replay import source_matte_local as local
from replay.core import ReplayError


def synthetic_video(path: Path, *, width: int = 320, height: int = 180, seconds: int = 1) -> Path:
    """A tiny synthetic MP4 with steady picture for fast FFmpeg pipeline tests."""
    subprocess.run(
        [
            "ffmpeg",
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            f"color=c=blue:s={width}x{height}:r=30:d={seconds}",
            "-c:v",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            str(path),
        ],
        check=True,
    )
    return path


def constant_predictor(img_size: int = 64) -> local.Predict:
    """Fake predictor returning a bright square centered in the frame."""

    def predict(batch: NDArray[np.float32]) -> NDArray[np.float32]:
        n = batch.shape[0]
        out = np.zeros((n, 1, img_size, img_size), dtype=np.float32)
        out[:, :, img_size // 4 : 3 * img_size // 4, img_size // 4 : 3 * img_size // 4] = 0.9
        return out

    return predict


def test_scaled_frame_size_and_window_box_preserve_aspect() -> None:
    assert local.scaled_frame_size((1920, 1080), 1024) == (1024, 576)
    assert local.scaled_frame_size((1080, 1920), 1024) == (576, 1024)
    assert local.scaled_window_box((1920, 1080), (960, 540, 480, 270), (1024, 576)) == (
        512,
        288,
        768,
        432,
    )
    with pytest.raises(ReplayError, match="Invalid frame size"):
        local.scaled_frame_size((1, 100), 1024)


def test_prepare_batch_steepened_and_extract_window_mask() -> None:
    frame = np.full((36, 64, 3), 255, dtype=np.uint8)
    batch = local.prepare_batch([frame], 64)
    assert batch.shape == (1, 3, 64, 64)
    assert float(batch[0, 0, 14, 0]) == pytest.approx(1.0)
    assert float(batch[0, 0, 0, 0]) == 0.0

    with pytest.raises(ReplayError, match="empty frame batch"):
        local.prepare_batch([], 64)
    with pytest.raises(ReplayError, match="must exceed black"):
        local.steepened(np.zeros((4, 4), dtype=np.float32), 0.7, 0.5)

    pred = np.full((1, 64, 64), 0.50, dtype=np.float32)
    mask = local.extract_window_mask(pred, (64, 36), (0, 0, 32, 18), (40, 20), 64)
    assert mask.shape == (20, 40)
    assert int(mask[0, 0]) in (127, 128)
    # The steepened defaults leave almost no semi-transparent fringe: a mid-ramp probability is
    # either solid or background, never a grey band.
    assert local.BLACK == 0.44 and local.WHITE == 0.56
    assert int(mask[0, 0]) >= 127


def test_background_model_suppresses_static_leaks_without_affecting_character() -> None:
    # 8 sampled frames: top half static blue background (0.02), bottom half character (0.95).
    frames: list[NDArray[np.uint8]] = []
    probs: list[NDArray[np.float32]] = []
    for _ in range(8):
        img = np.zeros((32, 32, 3), dtype=np.uint8)
        img[:16, :] = (120, 140, 220)
        img[16:, :] = (240, 240, 245)
        p = np.zeros((32, 32), dtype=np.float32)
        p[:16, :] = 0.02
        p[16:, :] = 0.95
        frames.append(img)
        probs.append(p)

    assert local.build_background_model(frames[:2], probs[:2]) is None
    bg = local.build_background_model(frames, probs)
    assert bg is not None
    assert bool(bg.valid[:16, :].all())
    assert not bool(bg.valid[16:, :].any())

    # Simulate a transient full-frame false-positive leak on the static background (below 0.85 so
    # exterior suppression clears it), while solid interior hair/body (>=0.95) is never punched.
    leaked_frame = frames[0].copy()
    leaked_frame[10:16, 10:22] = (245, 245, 250)  # moving hair over static blue
    leaked_prob = np.full((32, 32), 0.70, dtype=np.float32)
    leaked_prob[10:, :] = 0.95
    cleaned = local.suppress_background(leaked_frame, leaked_prob, bg)
    assert float(cleaned[:8, :].max()) == 0.0
    assert float(cleaned[10:16, 10:22].min()) == pytest.approx(0.95)
    assert float(cleaned[16:, :].min()) == pytest.approx(0.95)
    assert np.array_equal(local.suppress_background(leaked_frame, leaked_prob, None), leaked_prob)


def test_fill_interior_holes_and_guided_refine() -> None:
    ring = np.zeros((32, 32), dtype=np.uint8)
    ring[4:28, 4:28] = 255
    ring[12:20, 12:20] = 0  # interior hole inside solid foreground
    filled = local.fill_interior_holes(ring)
    assert int(filled[16, 16]) == 255
    assert int(filled[0, 0]) == 0
    assert np.array_equal(local.fill_interior_holes(filled), filled)

    rgb = np.zeros((32, 32, 3), dtype=np.uint8)
    rgb[:, 16:] = 240
    prob = np.zeros((32, 32), dtype=np.float32)
    prob[:, 16:] = 1.0
    refined = local.guided_refine(rgb, prob, radius=2, eps=1e-4)
    assert float(refined[:, :12].max()) < 0.05
    assert float(refined[:, 20:].min()) > 0.95

    # Default local matte keeps native 1024px ISNetDIS resolution and 15fps smoothness.
    assert local.IMG_SIZE == 1024
    assert local.RATE == 15
    finalized = local.finalize_mask(prob, (32, 32), rgb=rgb)
    assert finalized.shape == (32, 32)
    assert int(finalized[16, 24]) == 255
    assert int(finalized[16, 4]) == 0


def test_edge_band_measures_soft_fringe_width() -> None:
    crisp = np.zeros((64, 64), dtype=np.uint8)
    crisp[16:48, 16:48] = 255
    assert local.edge_band(crisp) == pytest.approx(0.0)
    blurry = np.zeros((64, 64), dtype=np.uint8)
    blurry[16:48, 16:48] = 255
    blurry[14:16, 16:48] = 128
    blurry[48:50, 16:48] = 128
    assert local.edge_band(blurry) > local.EDGE_BAND_LIMIT / 2
    assert local.edge_band(np.zeros((64, 64), dtype=np.uint8)) is None


def test_background_model_ignores_animated_high_variance_background() -> None:
    frames = [np.full((16, 16, 3), i * 30, dtype=np.uint8) for i in range(8)]
    probs = [np.zeros((16, 16), dtype=np.float32) for _ in range(8)]
    assert local.build_background_model(frames, probs) is None


def test_keep_main_silhouette_drops_tiny_detached_islands_and_keeps_main_body() -> None:
    mask = np.zeros((64, 64), dtype=np.uint8)
    mask[20:60, 16:48] = 255  # main bust silhouette (1280 px)
    mask[2:6, 2:8] = 255  # tiny detached chat bubble (24 px)
    cleaned = local.keep_main_silhouette(mask)
    assert int(cleaned[30, 30]) == 255
    assert int(cleaned[3, 4]) == 0
    # A large screen-artwork blob above her is dropped although it is far bigger than the cutoff.
    two = np.zeros((64, 64), dtype=np.uint8)
    two[24:64, 16:48] = 255  # her bust reaching the bottom row
    two[0:20, 0:40] = 255  # game-screen artwork inside the window, far from the bottom
    cleaned_two = local.keep_main_silhouette(two)
    assert int(cleaned_two[40, 30]) == 255
    assert int(cleaned_two[5, 20]) == 0
    # Single-component mask passes through unchanged.
    single = np.zeros((32, 32), dtype=np.uint8)
    single[8:24, 8:24] = 255
    assert np.array_equal(local.keep_main_silhouette(single), single)


def test_temporal_stabilizer_removes_single_frame_pops_and_tracks_motion() -> None:
    with pytest.raises(ReplayError, match="non-negative"):
        local.TemporalStabilizer(radius=-1)

    stab = local.TemporalStabilizer(radius=2)
    steady_rgb = np.full((16, 16, 3), 100, dtype=np.uint8)
    outputs: list[NDArray[np.float32]] = []
    # Frame 3 has a 1-frame dropout pop (0.0 instead of 0.95); median removes it completely.
    for idx in range(7):
        prob = np.full((16, 16), 0.0 if idx == 3 else 0.95, dtype=np.float32)
        outputs.extend(stab.push(steady_rgb, prob))
    outputs.extend(stab.finish())
    assert len(outputs) == 7
    assert all(float(out.mean()) > 0.9 for out in outputs)

    # Moving frame tracks quickly when RGB jumps above MOTION_HIGH.
    moving_stab = local.TemporalStabilizer(radius=0)
    f0 = np.zeros((16, 16, 3), dtype=np.uint8)
    f1 = np.full((16, 16, 3), 200, dtype=np.uint8)
    out0 = moving_stab.push(f0, np.zeros((16, 16), dtype=np.float32))[0]
    out1 = moving_stab.push(f1, np.ones((16, 16), dtype=np.float32))[0]
    assert float(out0.mean()) == 0.0
    assert float(out1.mean()) == pytest.approx(1.0)


def test_reusable_and_update_bounds() -> None:
    a = np.full((64, 64), 100, dtype=np.uint8)
    b = np.full((64, 64), 100, dtype=np.uint8)
    c = np.full((64, 64), 200, dtype=np.uint8)
    assert local.reusable(None, a, 0) is False
    assert local.reusable(a, b, 0) is True
    assert local.reusable(a, b, local.MAX_REUSE) is False
    assert local.reusable(a, c, 0) is False

    frame = np.full((32, 32, 3), 80, dtype=np.uint8)
    assert local.window_fingerprint(frame).shape == (local.DIFF_SIZE, local.DIFF_SIZE)
    assert local.window_fingerprint(frame, (0, 0, 16, 16)).shape == (
        local.DIFF_SIZE,
        local.DIFF_SIZE,
    )

    empty = np.zeros((20, 20), dtype=np.uint8)
    assert local.update_bounds(None, empty) is None
    m1 = np.zeros((20, 20), dtype=np.uint8)
    m1[4:10, 2:8] = 255
    b1 = local.update_bounds(None, m1)
    assert b1 == [2, 4, 8, 10]
    m2 = np.zeros((20, 20), dtype=np.uint8)
    m2[6:15, 1:12] = 255
    assert local.update_bounds(b1, m2) == [1, 4, 12, 15]


def test_verified_model_paths_and_available(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    checkout = tmp_path / "repo"
    model_dir = checkout / local.MODEL_DIR
    (model_dir / "repo" / "model").mkdir(parents=True)
    script = model_dir / "repo" / "model" / "isnet.py"
    ckpt = model_dir / "isnetis.ckpt"
    script.write_bytes(b"class ISNetDIS: pass\n")
    ckpt.write_bytes(b"weights-bytes")

    def entry(p: Path) -> dict[str, object]:
        return {
            "path": str(p.relative_to(checkout)),
            "bytes": p.stat().st_size,
            "sha256": hashlib.sha256(p.read_bytes()).hexdigest(),
        }

    (model_dir / local.RECORD).write_text(
        json.dumps({"version": 1, "files": {"model": entry(script), "checkpoint": entry(ckpt)}}),
        encoding="utf-8",
    )
    resolved_script, resolved_ckpt = local.verified_model_paths(model_dir)
    assert resolved_script == script
    assert resolved_ckpt == ckpt

    monkeypatch.setattr(local, "mps_available", lambda: True)
    assert local.available(checkout) is True
    monkeypatch.setattr(local, "mps_available", lambda: False)
    assert local.available(checkout) is False

    ckpt.write_bytes(b"tampered")
    with pytest.raises(ReplayError, match="hash or size mismatch"):
        local.verified_model_paths(model_dir)

    ckpt.unlink()
    with pytest.raises(ReplayError, match="missing"):
        local.verified_model_paths(model_dir)

    (model_dir / local.RECORD).write_text(
        json.dumps({"version": 1, "files": {"model": {}, "checkpoint": {}}}), encoding="utf-8"
    )
    with pytest.raises(ReplayError, match="Malformed"):
        local.verified_model_paths(model_dir)

    (model_dir / local.RECORD).unlink()
    assert local.available(checkout) is False
    with pytest.raises(ReplayError, match="acquisition record missing"):
        local.verified_model_paths(model_dir)


def test_read_writes_single_matte_movie_with_temporal_reuse_and_stabilization(
    tmp_path: Path,
) -> None:
    """Steady frames reuse raw probs, run temporal stabilization, and write every mask frame."""
    source = synthetic_video(tmp_path / "steady.mp4", width=320, height=180, seconds=1)
    out_dir = tmp_path / "bust"
    matte = local.read(
        source,
        out_dir,
        (80, 40, 160, 100),
        seconds=1.0,
        ffmpeg="ffmpeg",
        ffprobe="ffprobe",
        rate=15,
        img_size=64,
        batch_size=4,
        predictor=constant_predictor(64),
        reuse=True,
        stabilize=True,
    )
    assert matte.path == out_dir / local.MASKS_MOVIE
    assert matte.path.is_file()
    assert matte.rate == 15
    assert matte.count == 15
    # With MAX_REUSE=10 on 15 static frames: frame 0 and frame 11 are inferred; 13 reuse raw prob.
    assert matte.inferred == 2
    assert matte.reused == 13
    assert matte.bounds[2] > 0 and matte.bounds[3] > 0

    receipt = json.loads((out_dir / local.MASKS_RECORD).read_text(encoding="utf-8"))
    assert receipt["movie"] == local.MASKS_MOVIE
    assert receipt["backend"] == local.BACKEND
    assert receipt["count"] == 15
    assert receipt["inferred"] == 2
    assert receipt["reused"] == 13


def test_read_rejects_bad_inputs_and_empty_silhouette(tmp_path: Path) -> None:
    missing = tmp_path / "nope.mp4"
    with pytest.raises(ReplayError, match="not there"):
        local.read(
            missing,
            tmp_path / "out",
            (0, 0, 64, 64),
            seconds=1.0,
            ffmpeg="ffmpeg",
            ffprobe="ffprobe",
            predictor=constant_predictor(64),
        )
    source = synthetic_video(tmp_path / "clip.mp4", width=160, height=90, seconds=1)
    with pytest.raises(ReplayError, match="too small"):
        local.read(
            source,
            tmp_path / "out",
            (0, 0, 4, 4),
            seconds=1.0,
            ffmpeg="ffmpeg",
            ffprobe="ffprobe",
            predictor=constant_predictor(64),
        )
    with pytest.raises(ReplayError, match="positive integers"):
        local.read(
            source,
            tmp_path / "out",
            (0, 0, 64, 64),
            seconds=1.0,
            ffmpeg="ffmpeg",
            ffprobe="ffprobe",
            rate=0,
            predictor=constant_predictor(64),
        )

    def empty_predictor(batch: NDArray[np.float32]) -> NDArray[np.float32]:
        return np.zeros((batch.shape[0], 1, 64, 64), dtype=np.float32)

    with pytest.raises(ReplayError, match="no character silhouette"):
        local.read(
            source,
            tmp_path / "empty",
            (0, 0, 64, 64),
            seconds=1.0,
            ffmpeg="ffmpeg",
            ffprobe="ffprobe",
            rate=5,
            img_size=64,
            predictor=empty_predictor,
            reuse=False,
            stabilize=False,
        )


def test_character_bounds_skips_full_window_irregular_frames() -> None:
    """A promo card or mid-screen scene filling the window must not widen her box."""
    card = np.full((40, 40), 255, dtype=np.uint8)
    assert local.character_bounds(card, local.frame_bounds(card)) is None
    char = np.zeros((40, 40), dtype=np.uint8)
    char[10:30, 12:28] = 255
    assert local.character_bounds(char, local.frame_bounds(char)) == (12, 10, 28, 30)
    assert local.character_bounds(char, None) is None


def test_robust_bounds_ignores_brief_intro_outliers() -> None:
    """Brief full-window intro/transition frames must not pull top to 0 and shrink the bust."""
    # 1 outlier frame at top=0 out of 100 frames where the character sits at top=110..628
    samples = [(0, 0, 502, 628)] + [(10, 110, 500, 628)] * 99
    box = local.robust_bounds(samples, percentile=2.0, top_margin=4)
    assert box == (10, 106, 490, 522)
    # Short clips (< min_samples) keep exact union
    assert local.robust_bounds([(0, 0, 502, 628), (10, 110, 500, 628)]) == (0, 0, 502, 628)
    assert local.robust_bounds([]) is None


def synthetic_masks_movie(
    path: Path, *, width: int = 64, height: int = 48, frames: int = 20
) -> Path:
    """A mask movie with a steady off-centre silhouette touching the right edge."""
    mask = np.zeros((height, width), dtype=np.uint8)
    mask[10:48, 20:64] = 255
    proc = subprocess.run(
        [
            "ffmpeg",
            "-v",
            "error",
            "-y",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "gray",
            "-s",
            f"{width}x{height}",
            "-r",
            "15",
            "-i",
            "-",
            "-c:v",
            "libx264",
            "-crf",
            "0",
            "-pix_fmt",
            "gray",
            str(path),
        ],
        input=mask.tobytes() * frames,
        check=True,
    )
    assert proc.returncode == 0
    return path


def test_reuse_measures_a_cached_movie_instead_of_reading_again(tmp_path: Path) -> None:
    source = tmp_path / "source.mp4"
    source.write_bytes(b"source")
    old = tmp_path / "layout-old"
    old.mkdir()
    synthetic_masks_movie(old / local.MASKS_MOVIE)
    (old / local.MASKS_RECORD).write_text(
        json.dumps(
            {
                "window": [0, 0, 64, 48],
                "rate": 15,
                "sourceSize": 6,
                "seconds": 1.0,
                "count": 20,
                "bounds": [0, 0, 64, 48],
                "movie": local.MASKS_MOVIE,
                "backend": "local-anime-seg-mps-v5",
                "edgeBand": {"mean": 0.5, "p90": 0.8, "limit": local.EDGE_BAND_LIMIT},
            }
        ),
        encoding="utf-8",
    )
    new = tmp_path / "layout-new"
    new.mkdir()
    reused = local.reuse(new, source, (0, 0, 64, 48), seconds=1.0)
    assert reused is not None
    assert reused.bounds == (20, 10, 44, 38)
    assert reused.center_x == 42
    assert (new / local.MASKS_MOVIE).is_file()
    # A directory that already holds a receipt is not remade.
    assert local.reuse(new, source, (0, 0, 64, 48), seconds=1.0) is None
    # Another source size is not this matte.
    other = tmp_path / "layout-other"
    other.mkdir()
    source.write_bytes(b"changed")
    assert local.reuse(other, source, (0, 0, 64, 48), seconds=1.0) is None
