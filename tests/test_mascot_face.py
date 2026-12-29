"""Reviewed-template mascot face supplement: validation, merge and synthetic tracking."""

import json
from pathlib import Path
from typing import Any

import cv2
import numpy as np
import pytest

from replay import caption_faces, mascot_face
from replay.core import ReplayError


def faces_track() -> dict[str, Any]:
    return {
        "version": 2, "clock": "delivery", "rate": 30, "width": 200, "height": 100,
        "source": {"model": "m", "modelSha256": "a" * 64, "file": "t.json", "sha256": "b" * 64},
        "samples": [{"frame": 0, "boxes": []}, {"frame": 2, "boxes": [
            {"x": 1.0, "y": 2.0, "w": 3.0, "h": 4.0, "score": 0.9},
        ]}],
    }


def supplement() -> dict[str, Any]:
    return {
        "version": 1, "clock": "delivery", "movie": {"name": "m.mp4", "sha256": "c" * 64},
        "width": 200, "height": 100, "rate": 30, "method": mascot_face.METHOD,
        "seed": {"frame": 0, "box": [10, 10, 50, 50], "templateSha256": "d" * 64},
        "frames": [{"frame": 2, "box": [20.0, 10.0, 80.0, 50.0, 0.5]}],
    }


def test_validate_and_merge_keeps_existing_boxes() -> None:
    faces = faces_track()
    merged = mascot_face.merge(faces, supplement(), movie_sha="c" * 64)
    boxes = merged["samples"][1]["boxes"]
    assert [box["score"] for box in boxes] == [0.9, 0.5]
    assert boxes[1] == {"x": 20.0, "y": 10.0, "w": 60.0, "h": 40.0, "score": 0.5}


@pytest.mark.parametrize("change, message", [
    ({"version": 2}, "Unsupported"),
    ({"clock": "source"}, "Unsupported"),
    ({"method": "x"}, "Unsupported"),
    ({"movie": {}}, "movie has exactly"),
    ({"movie": {"name": "", "sha256": "c" * 64}}, "names another movie"),
    ({"movie": {"name": "m.mp4", "sha256": "e" * 64}}, "names another movie"),
    ({"width": 201}, "another canvas"),
    ({"height": 101}, "another canvas"),
    ({"rate": 31}, "another canvas"),
    ({"seed": {}}, "seed has exactly"),
    ({"seed": {"frame": 0, "box": [10, 10, 50, 50], "templateSha256": "short"}}, "sha256"),
    ({"frames": []}, "needs frames"),
    ({"frames": [{"frame": 2, "box": [20, 10, 80, 50, 0.5]},
                 {"frame": 2, "box": [20, 10, 80, 50, 0.5]}]}, "strictly ordered"),
    ({"frames": [{"frame": 2, "box": [20, 10, 80, 50, 0.0]}]}, "score must be"),
    ({"frames": [{"frame": 2, "box": [20, 10, 80, 50, 1.5]}]}, "score must be"),
    ({"frames": [{"frame": 2, "box": [20, 10, 300, 50, 0.5]}]}, "inside the delivery"),
])
def test_validate_refuses_bad_supplements(change: dict[str, Any], message: str) -> None:
    data = {**supplement(), **change}
    with pytest.raises(ReplayError, match=message):
        mascot_face.validate(data, movie_sha="c" * 64, width=200, height=100, rate=30)


def test_validate_refuses_non_dict_and_bad_boxes() -> None:
    with pytest.raises(ReplayError, match="has exactly"):
        mascot_face.validate([], movie_sha="c" * 64, width=200, height=100, rate=30)
    for box in ([1, 2, 3], [1, 2, 3, 4, 5, 6], [2, 1, 1, 2], [1, 2, 300, 4], ["x", 1, 2, 3]):
        data = {**supplement(), "seed": {**supplement()["seed"], "box": box}}
        with pytest.raises(ReplayError):
            mascot_face.validate(data, movie_sha="c" * 64, width=200, height=100, rate=30)
    with pytest.raises(ReplayError, match="non-negative integer"):
        mascot_face.validate({**supplement(), "rate": True}, movie_sha="c" * 64,
                             width=200, height=100, rate=30)
    with pytest.raises(ReplayError, match="non-negative integer"):
        mascot_face.validate({**supplement(), "width": float("nan")}, movie_sha="c" * 64,
                             width=200, height=100, rate=30)
    with pytest.raises(ReplayError, match="finite number"):
        mascot_face.validate({**supplement(), "seed": {**supplement()["seed"],
                                                       "box": [float("nan"), 1, 2, 3]}},
                             movie_sha="c" * 64, width=200, height=100, rate=30)
    with pytest.raises(ReplayError, match="frame has exactly"):
        mascot_face.validate({**supplement(), "frames": [{"frame": 2}]},
                             movie_sha="c" * 64, width=200, height=100, rate=30)


def test_merge_refuses_version_one_and_bad_samples() -> None:
    missing = {**supplement(), "frames": [{"frame": 3, "box": [20, 10, 80, 50, 0.5]}]}
    with pytest.raises(ReplayError, match="not in the face track"):
        mascot_face.merge(faces_track(), missing, movie_sha="c" * 64)
    old = {**faces_track(), "version": 1}
    with pytest.raises(ReplayError, match="version-2"):
        mascot_face.merge(old, supplement(), movie_sha="c" * 64)
    bad = {**faces_track(), "samples": "x"}
    with pytest.raises(ReplayError, match="needs samples"):
        mascot_face.merge(bad, supplement(), movie_sha="c" * 64)
    bad = faces_track()
    bad["samples"][1]["boxes"] = None
    with pytest.raises(ReplayError, match="needs boxes"):
        mascot_face.merge(bad, supplement(), movie_sha="c" * 64)


def test_match_box_finds_template_and_respects_threshold() -> None:
    rng = np.random.default_rng(1)
    template = rng.integers(0, 255, (20, 30, 3), dtype=np.uint8)
    frame = rng.integers(0, 255, (100, 200, 3), dtype=np.uint8)
    frame[40:60, 70:100] = template
    found = mascot_face.match_box(frame, template, threshold=0.8)
    assert found is not None
    assert found[:4] == [70.0, 40.0, 100.0, 60.0]
    other = rng.integers(0, 255, (20, 30, 3), dtype=np.uint8)
    assert mascot_face.match_box(frame, other, threshold=1.0) is None
    with pytest.raises(ReplayError, match="threshold"):
        mascot_face.match_box(frame, template, threshold=0)
    with pytest.raises(ReplayError, match="shape"):
        mascot_face.match_box(frame[0], template, threshold=0.5)
    with pytest.raises(ReplayError, match="shape"):
        mascot_face.match_box(frame[:10], template, threshold=0.5)


def test_track_frames_seeds_then_matches_wanted_frames() -> None:
    rng = np.random.default_rng(2)
    template = rng.integers(0, 255, (20, 30, 3), dtype=np.uint8)
    base = rng.integers(0, 255, (100, 200, 3), dtype=np.uint8)
    frame0 = base.copy()
    frame0[10:30, 10:40] = template
    frame2 = base.copy()
    frame2[30:50, 40:70] = template
    found, rows = mascot_face.track_frames(
        [(0, frame0), (2, frame2)], seed_frame=0, seed_box=[10, 10, 40, 30],
        wanted={2}, threshold=0.8,
    )
    assert found.shape == (20, 30, 3)
    assert len(rows) == 1 and rows[0]["frame"] == 2
    assert rows[0]["box"][:4] == [40.0, 30.0, 70.0, 50.0]
    with pytest.raises(ReplayError, match="Seed box needs"):
        mascot_face.track_frames([], seed_frame=0, seed_box=[1, 2, 3], wanted=set(), threshold=0.5)
    with pytest.raises(ReplayError, match="inside the seed"):
        mascot_face.track_frames([(0, base)], seed_frame=0, seed_box=[0, 0, 300, 30],
                                 wanted=set(), threshold=0.5)
    with pytest.raises(ReplayError, match="seed frame was not decoded"):
        mascot_face.track_frames([(1, base)], seed_frame=0, seed_box=[10, 10, 40, 30],
                                 wanted=set(), threshold=0.5)


class FakeCapture:
    def __init__(self, frames: list[np.ndarray], width: int = 200, height: int = 100,
                 opened: bool = True) -> None:
        self.frames = frames
        self.width, self.height, self.opened = width, height, opened
        self.index = 0

    def isOpened(self) -> bool:
        return self.opened

    def get(self, prop: int) -> float:
        return self.width if prop == cv2.CAP_PROP_FRAME_WIDTH else self.height

    def read(self) -> tuple[bool, np.ndarray | None]:
        if self.index >= len(self.frames):
            return False, None
        frame = self.frames[self.index]
        self.index += 1
        return True, frame

    def release(self) -> None:
        return None


def test_build_writes_source_bound_supplement(tmp_path: Path) -> None:
    movie = tmp_path / "m.mp4"
    movie.write_bytes(b"movie")
    rng = np.random.default_rng(3)
    template = rng.integers(0, 255, (20, 30, 3), dtype=np.uint8)
    frame0 = rng.integers(0, 255, (100, 200, 3), dtype=np.uint8)
    frame2 = frame0.copy()
    frame2[20:40, 50:80] = template
    frames_file = tmp_path / "faces.json"
    frames_file.write_text(json.dumps({
        "width": 200, "height": 100, "rate": 30,
        "samples": [{"frame": 0}, {"frame": 2}],
    }), encoding="utf-8")
    output = tmp_path / "supplement.json"
    capture = FakeCapture([frame0, frame0, frame2])
    mascot_face.build(movie, output, seed_frame=0, seed_box=[10, 10, 40, 30],
                      frames_from=frames_file, start=0, end=2, threshold=0.8,
                      capture_factory=lambda _path: capture)
    data = json.loads(output.read_text(encoding="utf-8"))
    assert data["movie"]["sha256"] == mascot_face.sha256(movie)
    assert data["seed"]["frame"] == 0 and data["frames"][0]["frame"] == 2
    assert len(data["seed"]["templateSha256"]) == 64


def test_build_refuses_bad_inputs(tmp_path: Path) -> None:
    movie = tmp_path / "m.mp4"
    movie.write_bytes(b"movie")
    good = tmp_path / "faces.json"
    good.write_text(json.dumps({"width": 200, "height": 100, "rate": 30,
                                "samples": [{"frame": 0}]}), encoding="utf-8")
    with pytest.raises(ReplayError, match="No sample frames"):
        mascot_face.build(movie, tmp_path / "o.json", seed_frame=0, seed_box=[0, 0, 10, 10],
                          frames_from=good, start=10, end=20, threshold=0.5,
                          capture_factory=lambda _p: FakeCapture([]))
    bad_samples = tmp_path / "bad.json"
    bad_samples.write_text(json.dumps({"width": 200, "height": 100, "rate": 30,
                                       "samples": "x"}), encoding="utf-8")
    with pytest.raises(ReplayError, match="needs samples"):
        mascot_face.build(movie, tmp_path / "o.json", seed_frame=0, seed_box=[0, 0, 10, 10],
                          frames_from=bad_samples, start=0, end=2, threshold=0.5)
    with pytest.raises(ReplayError, match="Cannot decode"):
        mascot_face.build(movie, tmp_path / "o.json", seed_frame=0, seed_box=[0, 0, 10, 10],
                          frames_from=good, start=0, end=0, threshold=0.5,
                          capture_factory=lambda _p: FakeCapture([], opened=False))
    with pytest.raises(ReplayError, match="canvas differ"):
        mascot_face.build(movie, tmp_path / "o.json", seed_frame=0, seed_box=[0, 0, 10, 10],
                          frames_from=good, start=0, end=0, threshold=0.5,
                          capture_factory=lambda _p: FakeCapture([], width=10, height=10))


def test_cli_build_and_bad_range(tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
                                 capsys: pytest.CaptureFixture[str]) -> None:
    seen: list[dict[str, Any]] = []
    def fake_build(movie: Path, output: Path, **kwargs: Any) -> Path:
        seen.append({"movie": movie, "output": output, **kwargs})
        return output
    monkeypatch.setattr(mascot_face, "build", fake_build)
    assert mascot_face.main(["m.mp4", "out.json", "--seed-frame", "0", "--seed-box",
                             "0", "0", "10", "10", "--frames-from", "faces.json",
                             "--to-frame", "2"]) == 0
    assert seen[0]["start"] == 0 and seen[0]["end"] == 2
    assert capsys.readouterr().out.endswith("out.json\n")
    with pytest.raises(ReplayError, match="Invalid frame range"):
        mascot_face.main(["m.mp4", "out.json", "--seed-frame", "0", "--seed-box",
                          "0", "0", "10", "10", "--frames-from", "faces.json",
                          "--from-frame", "3", "--to-frame", "2"])


def test_caption_faces_write_replaces_only_when_asked(tmp_path: Path) -> None:
    movie = tmp_path / "m.mp4"
    movie.write_bytes(b"movie")
    faces = faces_track()
    target = caption_faces.write(faces, movie)
    changed = {**faces, "rate": 30}
    changed["samples"] = [{"frame": 0, "boxes": []}]
    with pytest.raises(ReplayError, match="exists with other content"):
        caption_faces.write(changed, movie)
    assert caption_faces.write(changed, movie, replace=True) == target
    assert json.loads(target.read_text(encoding="utf-8")) == changed
    assert list(tmp_path.glob("m.faces.json.superseded-*"))
