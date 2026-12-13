"""Synthetic unit tests for character-only bust super-resolution (``replay.source_bust_sr``)."""

from __future__ import annotations

import json
import subprocess
from multiprocessing.shared_memory import SharedMemory
from pathlib import Path
from types import ModuleType, SimpleNamespace
from typing import cast

import numpy as np
import pytest

from replay import face_columns_sr as fcs
from replay import source_bust_sr as bsr
from replay.core import ReplayError
from replay.source_lead_in import sha256


def synthetic_video(path: Path, *, width: int = 64, height: int = 48, frames: int = 6) -> Path:
    subprocess.run(
        [
            "ffmpeg",
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            f"testsrc2=size={width}x{height}:rate=30:duration={frames / 30:.4f}",
            "-frames:v",
            str(frames),
            "-c:v",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            str(path),
        ],
        check=True,
    )
    return path


def make_job(tmp_path: Path, **overrides: object) -> dict[str, object]:
    data: dict[str, object] = {
        "source": str(tmp_path / "src.mp4"),
        "output": str(tmp_path / "character-sr.mp4"),
        "crop": [8, 4, 32, 24],
        "size": [64, 48],
        "fps": "30/1",
        "timeBase": "1/15360",
        "frames": 6,
        "model": str(tmp_path / "model.pth"),
        "ffmpeg": "ffmpeg",
        "colour": ["-colorspace", "bt709"],
    }
    data.update(overrides)
    return data


def test_load_job_validates_fields_and_shapes(tmp_path: Path) -> None:
    path = tmp_path / "job.json"
    path.write_text(json.dumps(make_job(tmp_path)), encoding="utf-8")
    job = bsr.load_job(path)
    assert job.in_shape == (1, 24, 32, 3)
    assert job.out_shape == (1, 48, 64, 3)
    assert job.colour == ("-colorspace", "bt709")

    # Missing/extra key
    bad = make_job(tmp_path)
    del bad["frames"]
    path.write_text(json.dumps(bad), encoding="utf-8")
    with pytest.raises(ReplayError, match="requires exactly"):
        bsr.load_job(path)

    # Bad colour list
    path.write_text(json.dumps(make_job(tmp_path, colour=[123])), encoding="utf-8")
    with pytest.raises(ReplayError, match="colour"):
        bsr.load_job(path)

    # Bad crop / size / positive / non-negative ints
    for field, value in (
        ("crop", [0, 0, 10]),
        ("crop", [-1, 0, 10, 10]),
        ("crop", [0, 0, 0, 10]),
        ("size", [64]),
        ("size", [True, 64]),
        ("frames", 0),
    ):
        path.write_text(json.dumps(make_job(tmp_path, **{field: value})), encoding="utf-8")
        with pytest.raises(ReplayError):
            bsr.load_job(path)


def test_available_requires_both_python_and_model(tmp_path: Path) -> None:
    assert bsr.available(tmp_path) is None
    py = tmp_path / bsr.PYTHON_PATH
    py.parent.mkdir(parents=True)
    py.write_text("", encoding="utf-8")
    assert bsr.available(tmp_path) is None
    model = tmp_path / bsr.MODEL_PATH
    model.parent.mkdir(parents=True)
    model.write_bytes(b"weights")
    assert bsr.available(tmp_path) == (py, model)


def test_tile_plan_single_and_multi_tile_with_exact_bands() -> None:
    # Build a simple banded resize matrix (nearest-like 2x downsample from 4*H to out_h)
    def linear_matrix(in_h: int, out_h: int) -> np.ndarray:
        mat = np.zeros((out_h, 4 * in_h), dtype=np.float32)
        for o in range(out_h):
            center = int((o + 0.5) * (4 * in_h) / out_h)
            lo = max(0, center - 2)
            hi = min(4 * in_h, center + 3)
            mat[o, lo:hi] = 1.0 / (hi - lo)
        return mat

    # Single tile when height <= max_tile
    rows_small = linear_matrix(120, 250)
    tiles = bsr.tile_plan(120, 250, rows_small, max_tile=576)
    assert tiles == [bsr.RowTile(start=0, height=120, out_start=0, out_rows=250)]
    sliced = bsr.bands(rows_small, tiles)
    assert len(sliced) == 1 and sliced[0].shape == (250, 480)

    # Multi-tile for tall/non-divisible heights (e.g., 628 -> 1067 with max_tile=400)
    rows_tall = linear_matrix(628, 1067)
    multi = bsr.tile_plan(628, 1067, rows_tall, max_tile=400)
    assert len(multi) >= 2
    assert all(tile.height <= 400 for tile in multi)
    assert sum(tile.out_rows for tile in multi) == 1067
    sliced_multi = bsr.bands(rows_tall, multi)
    assert sum(part.shape[0] for part in sliced_multi) == 1067

    # Error cases
    with pytest.raises(ReplayError, match="Invalid tile heights"):
        bsr.tile_plan(1, 10, np.zeros((10, 4), dtype=np.float32))
    with pytest.raises(ReplayError, match="Resize matrix shape"):
        bsr.tile_plan(10, 10, np.zeros((5, 40), dtype=np.float32))
    with pytest.raises(ReplayError, match="No row tiles fit"):
        bsr.tile_plan(200, 200, linear_matrix(200, 200), max_tile=20)
    # Zero row causes empty used taps
    zero_mat = np.zeros((100, 400), dtype=np.float32)
    with pytest.raises(ReplayError, match="No row tiles fit"):
        bsr.tile_plan(100, 100, zero_mat, max_tile=60)
    # Band leak detection
    with pytest.raises(ReplayError, match="reaches outside"):
        bsr.bands(rows_small, [bsr.RowTile(start=0, height=10, out_start=0, out_rows=250)])


def test_weights_and_tensors_of_verify_pin_and_keys(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    model = tmp_path / "model.pth"
    model.write_bytes(b"fake")
    with pytest.raises(ReplayError, match="pinned SHA-256"):
        bsr.weights(cast(ModuleType, SimpleNamespace()), model)

    monkeypatch.setattr(fcs, "digest", lambda _p: fcs.MODEL_SHA256)
    fake_params = {k: np.ones((1,), dtype=np.float32) for k in fcs.TENSORS}

    class FakeTensor:
        @staticmethod
        def numpy(val: np.ndarray) -> np.ndarray:
            return val

    fake_torch = SimpleNamespace(
        load=lambda *_a, **_kw: {"params": fake_params},
        Tensor=FakeTensor,
    )
    loaded = bsr.weights(cast(ModuleType, fake_torch), model)
    assert set(loaded) == fcs.TENSORS

    # Missing tensor rejected
    bad_torch = SimpleNamespace(
        load=lambda *_a, **_kw: {"params": {"body.0.weight": np.ones((1,), np.float32)}},
        Tensor=FakeTensor,
    )
    with pytest.raises(ReplayError, match="SRVGGNetCompact"):
        bsr.weights(cast(ModuleType, bad_torch), model)

    # tensors_of adds rows and cols
    monkeypatch.setattr(fcs, "resize_matrix", lambda _t, s, o: np.zeros((o, s), dtype=np.float32))
    job_path = tmp_path / "job.json"
    job_path.write_text(json.dumps(make_job(tmp_path, model=str(model))), encoding="utf-8")
    job = bsr.load_job(job_path)
    tensors = bsr.tensors_of(cast(ModuleType, fake_torch), job)
    assert tensors["rows"].shape == (48, 96)
    assert tensors["cols"].shape == (64, 128)


def test_view_and_answer_helpers(monkeypatch: pytest.MonkeyPatch) -> None:
    mem = SharedMemory(create=True, size=12)
    try:
        arr = bsr.view(mem, (1, 2, 2, 3))
        arr[:] = 7
        assert int(arr.sum()) == 84
    finally:
        mem.close()
        mem.unlink()

    class FakeConn:
        def __init__(self, reply: object, *, eof: bool = False) -> None:
            self.reply = reply
            self.eof = eof

        def recv(self) -> object:
            if self.eof:
                raise EOFError
            return self.reply

    conn_ok = FakeConn(True)
    monkeypatch.setattr(bsr, "wait", lambda items: [items[0]])
    bsr.answer(conn_ok, 0)  # type: ignore[arg-type]

    monkeypatch.setattr(bsr, "wait", lambda items: [items[1]])
    with pytest.raises(ReplayError, match="ended"):
        bsr.answer(conn_ok, 0)  # type: ignore[arg-type]

    monkeypatch.setattr(bsr, "wait", lambda items: [items[0]])
    with pytest.raises(ReplayError, match="ended"):
        bsr.answer(FakeConn(None, eof=True), 0)  # type: ignore[arg-type]
    with pytest.raises(ReplayError, match="boom"):
        bsr.answer(FakeConn("RuntimeError: boom"), 0)  # type: ignore[arg-type]


def test_commands_and_iter_crops_with_real_ffmpeg(tmp_path: Path) -> None:
    video = synthetic_video(tmp_path / "src.mp4", width=64, height=48, frames=5)
    job_path = tmp_path / "job.json"
    job_path.write_text(
        json.dumps(make_job(tmp_path, source=str(video), frames=5)), encoding="utf-8"
    )
    job = bsr.load_job(job_path)

    dec = bsr.decode_command(job)
    assert "crop=32:24:8:4" in dec
    enc = bsr.encode_command(job, tmp_path / "out.mp4")
    assert "64x48" in enc and "libx264" in enc and "-colorspace" in enc
    assert bsr.colour_arguments({"color_space": "bt709", "color_range": "unknown"}) == [
        "-colorspace",
        "bt709",
    ]

    crops = list(bsr.iter_crops(job))
    assert len(crops) == 5
    assert all(c.shape == (1, 24, 32, 3) for c in crops)

    # Missing source triggers decode error
    bad_job = bsr.Job(
        source=tmp_path / "missing.mp4",
        output=job.output,
        crop=job.crop,
        size=job.size,
        fps=job.fps,
        time_base=job.time_base,
        frames=5,
        model=job.model,
        ffmpeg=job.ffmpeg,
        colour=(),
    )
    with pytest.raises(ReplayError, match="decode failed"):
        list(bsr.iter_crops(bad_job))


def test_upscale_frames_orders_reuses_exact_duplicates_and_reports_errors() -> None:
    f0 = np.full((1, 4, 4, 3), 10, dtype=np.uint8)
    f1 = f0.copy()  # exact duplicate of f0
    f2 = np.full((1, 4, 4, 3), 20, dtype=np.uint8)
    f3 = np.full((1, 4, 4, 3), 30, dtype=np.uint8)

    calls = 0

    def engine_a(x: np.ndarray) -> np.ndarray:
        nonlocal calls
        calls += 1
        return (x + 1).astype(np.uint8)

    def engine_b(x: np.ndarray) -> np.ndarray:
        nonlocal calls
        calls += 1
        return (x + 1).astype(np.uint8)

    written: list[bytes] = []
    progress_calls: list[tuple[int, int, int]] = []
    total, reused = bsr.upscale_frames(
        [f0, f1, f2, f3],
        4,
        [engine_a, engine_b],
        written.append,
        progress=lambda done, tot, r, _dt: progress_calls.append((done, tot, r)),
    )
    assert total == 4 and reused == 1 and calls == 3
    assert [buf[0] for buf in written] == [11, 11, 21, 31]
    assert progress_calls and progress_calls[-1][0] == 4

    with pytest.raises(ReplayError, match="At least one"):
        bsr.upscale_frames([f0], 1, [], written.append)

    def broken(_x: np.ndarray) -> np.ndarray:
        raise RuntimeError("engine crashed")

    with pytest.raises(ReplayError, match="upscaling failed"):
        bsr.upscale_frames([f0], 1, [broken], written.append)

    with pytest.raises(ReplayError, match="upscaling failed"):
        bsr.upscale_frames([f0], 3, [engine_a], written.append)


def test_enhance_character_caches_and_main_dispatches(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    source = tmp_path / "src.mp4"
    source.write_bytes(b"source-bytes")
    model = tmp_path / "realesr-animevideov3.pth"
    model.write_bytes(b"model-bytes")
    work = tmp_path / "work"
    runs: list[list[str]] = []

    def fake_run(cmd: list[str], **_kw: object) -> None:
        runs.append(cmd)
        job_data = json.loads(Path(cmd[4]).read_text(encoding="utf-8"))
        Path(job_data["output"]).write_bytes(b"enhanced-mp4")

    monkeypatch.setattr(subprocess, "run", fake_run)
    stream: dict[str, object] = {"r_frame_rate": "30/1", "time_base": "1/15360"}
    out = bsr.enhance_character(
        source,
        work,
        (10, 20, 32, 24),
        (64, 48),
        stream,
        frames=5,
        ffmpeg="ffmpeg",
        python=tmp_path / "python",
        model=model,
        checkout=tmp_path,
    )
    assert out == work / bsr.MOVIE
    assert len(runs) == 1
    assert not (work / "character-sr-job.json").exists()
    assert bsr.receipt_matches(
        work / bsr.RECORD,
        out,
        source=source,
        crop=(10, 20, 32, 24),
        size=(64, 48),
        frames=5,
        model_sha256=fcs.MODEL_SHA256,
    )
    # Second call reuses cached file without spawning subprocess
    again = bsr.enhance_character(
        source,
        work,
        (10, 20, 32, 24),
        (64, 48),
        stream,
        frames=5,
        ffmpeg="ffmpeg",
        python=tmp_path / "python",
        model=model,
        checkout=tmp_path,
    )
    assert again == out and len(runs) == 1

    # Corrupt output invalidates receipt
    out.write_bytes(b"tampered")
    assert not bsr.receipt_matches(
        work / bsr.RECORD,
        out,
        source=source,
        crop=(10, 20, 32, 24),
        size=(64, 48),
        frames=5,
        model_sha256=fcs.MODEL_SHA256,
    )
    assert sha256(out) != json.loads((work / bsr.RECORD).read_text())["outputSHA256"]

    # CLI main validation & dispatch
    job_path = tmp_path / "cli-job.json"
    job_path.write_text(json.dumps(make_job(tmp_path)), encoding="utf-8")
    seen: list[tuple[bsr.Job, list[str]]] = []

    def record_job(job: bsr.Job, engines: list[str]) -> tuple[int, int]:
        seen.append((job, list(engines)))
        return (0, 0)

    monkeypatch.setattr(bsr, "run_job", record_job)
    assert bsr.main([str(job_path), "--engines", "gpu"]) == 0
    assert seen and seen[0][1] == ["gpu"]
    with pytest.raises(ReplayError, match="--engines"):
        bsr.main([str(job_path), "--engines", "unknown"])
