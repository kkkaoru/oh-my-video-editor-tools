"""Tests for high-precision 30 fps export-group character-cutout refinement."""

from __future__ import annotations

import json
import subprocess
from pathlib import Path

import cv2
import numpy as np
import pytest
from numpy.typing import NDArray

from replay import bust_segment_refine as refine
from replay.core import ReplayError
from replay.source_matte_local import Predict


def _make_video(path: Path, *, width: int, height: int, seconds: int = 2, fps: int = 30) -> Path:
    subprocess.run(
        [
            "ffmpeg",
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            f"testsrc2=size={width}x{height}:rate={fps}:duration={seconds}",
            "-f",
            "lavfi",
            "-i",
            f"sine=frequency=440:sample_rate=44100:duration={seconds}",
            "-c:v",
            "libx264",
            "-g",
            str(fps),
            "-pix_fmt",
            "yuv420p",
            "-c:a",
            "aac",
            "-shortest",
            str(path),
        ],
        check=True,
    )
    return path


def _square_predictor(img_size: int = 64) -> Predict:
    def predict(batch: NDArray[np.float32]) -> NDArray[np.float32]:
        n = batch.shape[0]
        out = np.zeros((n, 1, img_size, img_size), dtype=np.float32)
        out[:, :, img_size // 4 : 3 * img_size // 4, img_size // 4 : 3 * img_size // 4] = 0.95
        return out

    return predict


def test_load_group_ranges_and_merge_frame_spans(tmp_path: Path) -> None:
    eg = tmp_path / "groups.json"
    eg.write_text(
        json.dumps(
            {
                "version": 12,
                "groups": [
                    {
                        "name": "1",
                        "ranges": [
                            {"start": 10.0, "end": 12.0},
                            {"start": 11.0, "end": 13.0},
                            {"start": 2.0, "end": 3.0},
                        ],
                    }
                ],
            }
        ),
        encoding="utf-8",
    )
    ranges = refine.load_group_ranges(eg, "1")
    assert ranges == [(2.0, 3.0), (10.0, 13.0)]
    spans = refine.merge_frame_spans(ranges, fps=30.0, total_frames=600, pad_frames=3)
    assert spans == [(57, 93), (297, 393)]

    with pytest.raises(ReplayError, match="not found"):
        refine.load_group_ranges(eg, "99")

    eg.write_text(json.dumps({"groups": [{"name": "1", "ranges": []}]}), encoding="utf-8")
    with pytest.raises(ReplayError, match="no ranges"):
        refine.load_group_ranges(eg, "1")

    eg.write_text(json.dumps({"groups": "bad"}), encoding="utf-8")
    with pytest.raises(ReplayError, match="Malformed"):
        refine.load_group_ranges(eg, "1")

    assert refine.merge_ranges([]) == []
    assert refine.merge_frame_spans([], fps=30.0, total_frames=100) == []


def test_load_bust_layout_and_enclosing_keyframes(tmp_path: Path) -> None:
    bj = tmp_path / "bust.json"
    bj.write_text(
        json.dumps(
            {
                "source": "/tmp/src.mp4",
                "crop": [0, 0, 100, 100],
                "reading": [10, 10, 40, 40],
                "placed": [20, 20, 40, 40],
                "fitted": True,
                "fill": "blur",
            }
        ),
        encoding="utf-8",
    )
    layout = refine.load_bust_layout(bj)
    assert layout.crop == (0, 0, 100, 100)
    assert layout.fitted is True
    assert layout.fill == "blur"

    assert refine.enclosing_keyframe_frames(
        [0.0, 2.0, 4.0, 6.0], 70, 110, fps=30.0, total_frames=180
    ) == (
        60,
        120,
    )
    with pytest.raises(ReplayError, match="enclosing keyframes"):
        refine.enclosing_keyframe_frames([0.0], 10, 20, fps=30.0, total_frames=0)

    bj.write_text(json.dumps({"source": "/x", "crop": [1]}), encoding="utf-8")
    with pytest.raises(ReplayError, match="Missing 4-element"):
        refine.load_bust_layout(bj)


def test_infer_tta_probs_and_refine_interval_masks() -> None:
    crops = [np.full((48, 48, 3), 180, dtype=np.uint8) for _ in range(5)]
    probs_tta = refine.infer_tta_probs(crops, infer=_square_predictor(64), img_size=64, tta=True)
    probs_no = refine.infer_tta_probs(crops, infer=_square_predictor(64), img_size=64, tta=False)
    assert len(probs_tta) == 5 and len(probs_no) == 5
    assert refine.infer_tta_probs([], infer=_square_predictor(64)) == []
    masks = refine.refine_interval_masks(crops, infer=_square_predictor(64), img_size=64, tta=True)
    assert len(masks) == 5
    assert int(masks[2][24, 24]) == 255
    assert int(masks[2][0, 0]) == 0


def test_composite_bust_frame_fitted_and_cropped() -> None:
    src = np.full((360, 640, 3), 120, dtype=np.uint8)
    mask = np.zeros((120, 100), dtype=np.uint8)
    mask[20:100, 20:80] = 255
    for fitted, fill in ((True, "blur"), (True, None), (False, None)):
        layout = refine.BustLayout(
            source=Path("src.mp4"),
            crop=(0, 0, 400, 224),
            reading=(400, 100, 100, 120),
            placed=(200, 1200, 600, 720),
            fitted=fitted,
            fill=fill,
        )
        out = refine.composite_bust_frame(src, mask, layout)
        assert out.shape == (1920, 1080, 3)


def test_refine_delivery_group_end_to_end_preserves_frame_count_and_audio(tmp_path: Path) -> None:
    src = _make_video(tmp_path / "source.mp4", width=320, height=180, seconds=3, fps=30)
    delivery = _make_video(tmp_path / "delivery.mp4", width=1080, height=1920, seconds=3, fps=30)
    eg = tmp_path / "delivery.export-groups.json"
    eg.write_text(
        json.dumps(
            {"version": 12, "groups": [{"name": "1", "ranges": [{"start": 1.1, "end": 1.8}]}]}
        ),
        encoding="utf-8",
    )
    bj = tmp_path / "bust.json"
    bj.write_text(
        json.dumps(
            {
                "source": str(src),
                "crop": [0, 0, 200, 112],
                "reading": [200, 20, 100, 120],
                "placed": [200, 1200, 600, 720],
                "fitted": True,
                "fill": "blur",
            }
        ),
        encoding="utf-8",
    )
    out = tmp_path / "refined.mp4"
    stats = refine.refine_delivery_group(
        delivery,
        eg,
        bj,
        group_name="1",
        work_dir=tmp_path / "work",
        output_mp4=out,
        predictor=_square_predictor(64),
        img_size=64,
        tta=True,
        pad_frames=2,
    )
    assert out.is_file()
    assert stats.group == "1"
    assert stats.intervals == 1
    assert stats.refined_frames > 0
    assert stats.max_pop_pixels < 200
    assert len(refine.sha256_file(out)) == 64

    cap = cv2.VideoCapture(str(out))
    assert abs(int(cap.get(cv2.CAP_PROP_FRAME_COUNT)) - stats.total_frames) <= 2
    cap.release()


def test_main_dispatches_to_refine_delivery_group(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    fake = refine.RefineStats(
        group="1",
        intervals=1,
        refined_frames=10,
        span_start_frame=0,
        span_end_frame=30,
        total_frames=90,
        max_pop_pixels=0,
        median_pop_pixels=0.0,
        output=tmp_path / "out.mp4",
    )
    monkeypatch.setattr(refine, "refine_delivery_group", lambda *a, **kw: fake)
    code = refine.main(
        [
            str(tmp_path / "del.mp4"),
            str(tmp_path / "eg.json"),
            str(tmp_path / "bust.json"),
            "--work",
            str(tmp_path / "w"),
            "--output",
            str(tmp_path / "out.mp4"),
            "--no-tta",
        ]
    )
    assert code == 0
    assert '"group": "1"' in capsys.readouterr().out


def test_normalize_spliced_stream_aligns_mismatched_frame_count(tmp_path: Path) -> None:
    clip = _make_video(tmp_path / "short.mp4", width=320, height=180, seconds=1, fps=30)
    nb, v_dur, a_dur, _ = refine.probe_stream_timing(clip, ffprobe="ffprobe")
    assert nb == 30
    assert v_dur > 0 and a_dur > 0
    # Force a +1 frame mismatch so normalize_spliced_stream runs its clean alignment pass.
    refine.normalize_spliced_stream(
        clip,
        total_frames=31,
        fps_int=30,
        work_dir=tmp_path / "norm",
        ffmpeg="ffmpeg",
        ffprobe="ffprobe",
    )
    nb2, v_dur2, a_dur2, _ = refine.probe_stream_timing(clip, ffprobe="ffprobe")
    assert nb2 == 31
    assert abs(v_dur2 - a_dur2) <= 1.0 / 30.0


def test_update_revision_metadata_refreshes_hashes_and_srt(tmp_path: Path) -> None:
    rev = tmp_path / "rev"
    delivery_dir = rev / "delivery"
    meta_dir = rev / "metadata"
    delivery_dir.mkdir(parents=True)
    meta_dir.mkdir(parents=True)
    movie = delivery_dir / "sample-review.mp4"
    movie.write_bytes(b"refined-movie-bytes")
    (meta_dir / "pipeline-evidence.json").write_text(
        json.dumps({"movie": {"path": str(movie), "sha256": "old", "bytes": 0}}),
        encoding="utf-8",
    )
    (meta_dir / "reencode-verification.json").write_text(
        json.dumps({"master": {"path": str(movie), "sha256": "old"}}),
        encoding="utf-8",
    )
    (delivery_dir / "sample-review.captions.json").write_text(
        json.dumps(
            {
                "version": 1,
                "burned": False,
                "titles": [{"text": "テスト", "startFrame": 0, "endFrame": 30}],
            }
        ),
        encoding="utf-8",
    )
    stats = refine.RefineStats(
        group="1",
        intervals=1,
        refined_frames=10,
        span_start_frame=0,
        span_end_frame=30,
        total_frames=90,
        max_pop_pixels=0,
        median_pop_pixels=0.0,
        output=movie,
    )
    refine.update_revision_metadata(movie, stats)
    ev = json.loads((meta_dir / "pipeline-evidence.json").read_text(encoding="utf-8"))
    rv = json.loads((meta_dir / "reencode-verification.json").read_text(encoding="utf-8"))
    expected = refine.sha256_file(movie)
    assert ev["movie"]["sha256"] == expected
    assert ev["movie"]["bytes"] == movie.stat().st_size
    assert rv["master"]["sha256"] == expected
    assert ev["segmentRefinement"]["group"] == "1"
    assert (delivery_dir / "sample-review.srt").is_file()
