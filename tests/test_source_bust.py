"""A bust recording keeps the source's centre and cuts the character out of her own corner."""

import json
import os
import subprocess
import sys
import time
from pathlib import Path

import pytest

from replay import source_bust as busted
from replay import source_bust_sr
from replay.core import ReplayError
from replay.source_lead_in import sha256, video_pts

INSET = (1400, 540, 520, 520)
WIDE = (1920, 1080)
PICTURE = (0, 0, 1920, 1080)


def configured(root: Path, orientation: object) -> Path:
    root.mkdir(parents=True, exist_ok=True)
    (root / "video-config.json").write_text(
        json.dumps({"version": 1, "orientation": orientation}), encoding="utf-8"
    )
    return root


def source_movie(root: Path) -> Path:
    """A 1 s 240x180 picture whose luma is its column, with a tone."""
    output = root / "2026-11-29_21-58-26_JST_youtube-x.mp4"
    subprocess.run(
        ["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "nullsrc=size=240x180:rate=30:d=1",
         "-f", "lavfi", "-i", "sine=duration=1:sample_rate=48000",
         "-vf", "geq=lum='X':cb=128:cr=128", "-c:v", "libx264", "-qp", "0",
         "-pix_fmt", "yuv420p", "-c:a", "aac", str(output)],
        check=True,
    )  # fmt: skip
    return output


def size_of(movie: Path) -> str:
    return subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v", "-show_entries",
         "stream=width,height,sample_aspect_ratio", "-of", "csv=p=0", str(movie)],
        capture_output=True, text=True, check=True,
    ).stdout.strip()  # fmt: skip


def fake_picture(root: Path) -> Path:
    """A stand-in for the native measurement: the whole frame is the picture."""
    tool = root / "source-picture"
    tool.write_text(
        f"""#!{sys.executable}
import json, subprocess, sys
request = json.load(open(sys.argv[1]))
size = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0",
  "-show_entries", "stream=width,height", "-of", "csv=p=0", request["path"]],
  capture_output=True, text=True, check=True).stdout.strip().split(",")
print(json.dumps({{"rect": [0, 0, int(size[0]), int(size[1])]}}))
""",
        encoding="utf-8",
    )
    tool.chmod(0o700)
    return tool


def fake_matte(root: Path, box: tuple[int, int, int, int] | None = None) -> Path:
    """A stand-in for the native tool: writes the stretch the request asks for, and says so.

    ``box`` is the silhouette the matte reports inside the window, as ``x, y, width, height``;
    by default the whole window is opaque."""
    tool = root / "foreground-matte"
    reported = "[0, 0, crop['width'], crop['height']]" if box is None else f"list({list(box)})"
    tool.write_text(
        f"""#!{sys.executable}
import json, subprocess, sys
request = json.load(open(sys.argv[1]))
crop, rate = request["crop"], request["rate"]
directory, prefix = request["directory"], request["prefix"]
start = request.get("start", 0)
count = request.get("count", rate)
subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi",
  "-i", f"color=c=white:s={{crop['width']}}x{{crop['height']}}:r={{rate}}",
  "-frames:v", str(count), "-start_number", str(start),
  f"{{directory}}/{{prefix}}-%05d.png"], check=True)
bounds = {{"width": crop["width"], "height": crop["height"], "bounds": {reported}}}
json.dump(bounds, open(f"{{directory}}/{{request.get('bounds', 'masks-bounds.json')}}", "w"))
print(json.dumps({{"masks": [{{"seconds": (start + index) / rate}} for index in range(count)],
  "width": crop["width"], "height": crop["height"], "frames": count,
  "duration": rate / rate, "bounds": {reported}}}))
""",
        encoding="utf-8",
    )
    tool.chmod(0o700)
    return tool


def test_the_window_is_read_only_from_a_bust_orientation(tmp_path: Path) -> None:
    """Every other framing belongs to another module, and the stack's guard must not fire."""
    root = configured(
        tmp_path / "recording", {"aspect": [9, 16], "follow": "bust", "inset": list(INSET)}
    )
    assert busted.intent(root) == INSET
    for other in (
        "source",
        {"aspect": [9, 16], "follow": "fixed"},
        {"aspect": [9, 16], "follow": "character"},
    ):
        assert busted.intent(configured(tmp_path / f"other-{len(str(other))}", other)) is None
    assert busted.intent(tmp_path / "unconfigured") is None


def test_a_bust_orientation_without_its_window_is_refused(tmp_path: Path) -> None:
    root = configured(tmp_path / "recording", {"aspect": [9, 16], "follow": "bust"})
    with pytest.raises(ReplayError, match="orientation.inset is"):
        busted.intent(root)


def test_the_picture_is_the_centre_and_the_bust_is_flush_with_the_bottom() -> None:
    """The excerpt's geometry: a 9:16 centre crop, the window scaled to the panel's share."""
    shape = busted.placement(PICTURE, WIDE, INSET)
    assert shape.crop == (656, 0, 608, 1080)
    assert shape.placed == (204, 1317, 670, 670)
    placed_x, placed_y, placed_w, placed_h = shape.placed
    assert placed_x * 2 + placed_w == 1078  # centred to the even pixel
    # The panel reaches the edge she is cut by, and the window's last rows — the page's own
    # border — hang past it instead of being drawn across the frame.
    assert placed_y + placed_h == 1920 + round(placed_h * busted.OVERHANG)


def test_a_window_the_panel_cannot_hold_whole_is_bounded_by_its_height() -> None:
    """A window taller than the panel's share of the canvas is scaled by its height."""
    shape = busted.placement(PICTURE, WIDE, (1434, 0, 486, 1080))
    assert shape.placed[3] == round(busted.PANEL_HEIGHT_SHARE * 1920 / 2) * 2
    assert shape.placed[2] < shape.placed[3]


def test_her_silhouette_frames_the_panel_not_the_window() -> None:
    """A window carries margin around her: the box inside it is what makes her fill the canvas."""
    loose = busted.placement(PICTURE, WIDE, (1400, 540, 520, 520))
    tight = busted.placement(PICTURE, WIDE, (1400, 540, 520, 520), box=(90, 20, 340, 480))
    assert tight.inset == (1490, 560, 340, 480)
    assert tight.placed[2] < tight.placed[3] or tight.placed[2] > loose.placed[2]
    # She is framed, so the panel follows her own proportions rather than the window's square.
    assert tight.placed[2] != tight.placed[3]


def test_a_box_outside_its_window_is_refused() -> None:
    for outside in ((0, 0, 0, 480), (500, 0, 40, 40), (-4, 0, 40, 40)):
        with pytest.raises(ReplayError):
            busted.placement(PICTURE, WIDE, (1400, 540, 520, 520), box=outside)


def test_a_window_outside_the_frame_is_refused() -> None:
    for outside in ((1700, 540, 520, 520), (-2, 540, 520, 520), (1400, 540, 0, 520)):
        with pytest.raises(ReplayError):
            busted.placement(PICTURE, WIDE, outside)


def test_a_picture_outside_the_frame_is_refused() -> None:
    for outside in ((1700, 0, 520, 1080), (0, 0, 0, 1080), (0, 1000, 1920, 200)):
        with pytest.raises(ReplayError):
            busted.placement(outside, WIDE, INSET)


def test_the_crop_is_the_largest_9_by_16_inside_the_picture() -> None:
    """A decorated page's game is shorter than the frame: the crop follows the game."""
    assert busted.inside((24, 80, 1472, 832), (9, 16)) == (526, 80, 468, 832)
    # A picture narrower than 9:16 is bounded by its width instead.
    assert busted.inside((0, 0, 300, 1080), (9, 16)) == (0, 272, 300, 534)
    assert busted.inside((0, 0, 1920, 1080), (9, 16)) == (656, 0, 608, 1080)


def test_the_graph_cuts_the_window_out_and_overlays_it() -> None:
    graph = busted.graph(busted.placement(PICTURE, WIDE, INSET), "30/1")
    assert "crop=608:1080:656:0" in graph
    assert "crop=520:520:1400:540" in graph
    assert "scale=670:670" in graph
    assert "alphamerge" in graph
    assert "overlay=204:1317" in graph
    assert "fps=30/1" in graph


def test_the_matte_tool_is_the_natives_neighbour(tmp_path: Path) -> None:
    native = tmp_path / "release" / "apple-pro-apps"
    native.parent.mkdir(parents=True)
    native.write_text("", encoding="utf-8")
    with pytest.raises(ReplayError, match="is not beside"):
        busted.matte_tool(str(native))
    (native.parent / busted.MATTE).write_text("", encoding="utf-8")
    assert busted.matte_tool(str(native)) == str(native.parent / busted.MATTE)
    with pytest.raises(ReplayError, match="is not beside"):
        busted.picture_tool(str(native))
    (native.parent / busted.PICTURE).write_text("", encoding="utf-8")
    assert busted.picture_tool(str(native)) == str(native.parent / busted.PICTURE)


def test_the_masks_are_asked_for_once(tmp_path: Path) -> None:
    """A second call reuses the sequence instead of running the detector again."""
    source = source_movie(tmp_path)
    directory = tmp_path / "bust"
    directory.mkdir()
    tool = fake_matte(tmp_path)
    masks = busted.masks_for(source, directory, INSET, matte=str(tool))
    made = sorted(masks.directory.glob("mask-*.png"))
    assert len(made) == busted.MATTE_RATE
    assert not (directory / "matte-request.json").exists()
    first = made[0].stat().st_mtime_ns
    assert busted.masks_for(source, directory, INSET, matte=str(tool)) == masks
    assert made[0].stat().st_mtime_ns == first


def test_a_bust_copy_keeps_every_source_frame(tmp_path: Path) -> None:
    """The composed picture is 1080x1920, frame for frame, and its record says what it is."""
    source = source_movie(tmp_path)
    native = tmp_path / "release" / "apple-pro-apps"
    native.parent.mkdir(parents=True)
    native.write_text("", encoding="utf-8")
    fake_matte(native.parent)
    fake_picture(native.parent)
    directory = tmp_path / "bust"
    copy = busted.prepared(
        source, directory, (0, 0, 240, 180), ffmpeg="ffmpeg", ffprobe="ffprobe",
        native=str(native),
    )  # fmt: skip
    assert size_of(copy) == "1080,1920,1:1"
    assert video_pts(copy, "ffprobe") == video_pts(source, "ffprobe")
    recorded = json.loads((directory / busted.RECORD).read_text(encoding="utf-8"))
    assert recorded["window"] == [0, 0, 240, 180]
    assert recorded["placed"] == [204, 1468, 670, 502]
    assert recorded["box"] == [0, 0, 240, 180]
    assert recorded["masks"] == busted.MATTE_RATE
    assert not (directory / busted.MASKS).exists()
    # A second call is the same file, not another render.
    assert busted.prepared(
        source, directory, (0, 0, 240, 180), ffmpeg="ffmpeg", ffprobe="ffprobe",
        native=str(native),
    ) == copy  # fmt: skip


def test_a_mask_run_that_stopped_early_is_not_reused(tmp_path: Path) -> None:
    """A prefix of the sequence would hold her still for the rest of the copy: remake it."""
    source = source_movie(tmp_path)
    directory = tmp_path / "bust"
    directory.mkdir()
    tool = fake_matte(tmp_path)
    masks = busted.masks_for(source, directory, INSET, matte=str(tool))
    made = sorted(masks.directory.glob("mask-*.png"))
    assert len(made) == busted.MATTE_RATE
    # A run killed part-way leaves fewer masks than its receipt claims.
    made[-1].unlink()
    again = busted.masks_for(source, directory, INSET, matte=str(tool))
    assert again == masks
    assert len(sorted(masks.directory.glob("mask-*.png"))) == busted.MATTE_RATE


def test_a_copy_that_no_longer_matches_its_record_is_refused(tmp_path: Path) -> None:
    source = source_movie(tmp_path)
    native = tmp_path / "release" / "apple-pro-apps"
    native.parent.mkdir(parents=True)
    native.write_text("", encoding="utf-8")
    fake_matte(native.parent)
    fake_picture(native.parent)
    directory = tmp_path / "bust"
    copy = busted.prepared(
        source, directory, (0, 0, 240, 180), ffmpeg="ffmpeg", ffprobe="ffprobe",
        native=str(native),
    )  # fmt: skip
    copy.write_bytes(copy.read_bytes() + b"0")
    with pytest.raises(ReplayError, match="no longer matches"):
        busted.prepared(
            source, directory, (0, 0, 240, 180), ffmpeg="ffmpeg", ffprobe="ffprobe",
            native=str(native),
        )  # fmt: skip


def test_a_changed_window_makes_another_copy(tmp_path: Path) -> None:
    """The recording's window is the intake's measurement: a new one is a new picture."""
    source = source_movie(tmp_path)
    native = tmp_path / "release" / "apple-pro-apps"
    native.parent.mkdir(parents=True)
    native.write_text("", encoding="utf-8")
    fake_matte(native.parent)
    fake_picture(native.parent)
    directory = tmp_path / "bust"
    busted.prepared(
        source, directory, (0, 0, 240, 180), ffmpeg="ffmpeg", ffprobe="ffprobe",
        native=str(native),
    )  # fmt: skip
    assert busted.relaid(
        (0, 0, 240, 180), source, directory, ffmpeg="ffmpeg", ffprobe="ffprobe",
        native=str(native),
    ) == source  # fmt: skip
    other = busted.relaid(
        (20, 0, 200, 180), source, directory, ffmpeg="ffmpeg", ffprobe="ffprobe",
        native=str(native),
    )  # fmt: skip
    assert other != source and other.parent.parent == directory
    assert json.loads((other.parent / busted.RECORD).read_text())["window"] == [20, 0, 200, 180]


def test_relaid_prepares_a_fresh_directory_and_replaces_an_older_version(tmp_path: Path) -> None:
    """A fresh recording gets its base copy; a copy from older code moves aside to a new layout."""
    source = source_movie(tmp_path)
    native = tmp_path / "release" / "apple-pro-apps"
    native.parent.mkdir(parents=True)
    native.write_text("", encoding="utf-8")
    fake_matte(native.parent)
    fake_picture(native.parent)
    directory = tmp_path / "bust"
    fresh = busted.relaid(
        (0, 0, 240, 180), source, directory, ffmpeg="ffmpeg", ffprobe="ffprobe",
        native=str(native),
    )  # fmt: skip
    assert fresh.parent == directory
    receipt = directory / busted.RECORD
    stale = json.loads(receipt.read_text())
    stale["codeVersion"] = "bust-v6"
    receipt.write_text(json.dumps(stale), encoding="utf-8")
    rebuilt = busted.relaid(
        (0, 0, 240, 180), source, directory, ffmpeg="ffmpeg", ffprobe="ffprobe",
        native=str(native),
    )  # fmt: skip
    assert rebuilt.parent.parent == directory
    assert (
        json.loads((rebuilt.parent / busted.RECORD).read_text())["codeVersion"]
        == busted.CODE_VERSION
    )


def test_the_matte_reads_above_a_face_measured_window() -> None:
    """Hair, ears and a ribbon reach above the window, so the masks are read with headroom."""
    picture = (0, 0, 1920, 1080)
    assert busted.headroom(picture, (1400, 540, 520, 520)) == (1400, 410, 520, 650)


def test_the_headroom_window_keeps_even_dimensions() -> None:
    """The yuv420p mask movie needs even width and height (a 548x548 inset raised by 137)."""
    picture = (0, 0, 1920, 1080)
    assert busted.headroom(picture, (1372, 530, 548, 548)) == (1372, 392, 548, 686)
    assert busted.headroom((0, 40, 1920, 1000), (1400, 47, 520, 520)) == (1400, 41, 520, 526)


def test_the_headroom_stops_at_the_picture() -> None:
    """The picture's own top edge bounds the reading window: there is nothing above it to read."""
    picture = (0, 40, 1920, 1000)
    assert busted.headroom(picture, (1400, 50, 520, 520)) == (1400, 40, 520, 530)


def test_the_reading_window_widens_left_to_measure_the_whole_silhouette() -> None:
    """The corner character's hair reaches left of her face-measured window, so the matte reads
    further left inside the picture: the top band is cut at that measured left edge."""
    picture = (0, 68, 1916, 1012)
    raised = busted.headroom(picture, (1370, 528, 550, 550))
    window = busted.reading_window(picture, (1370, 528, 550, 550))
    assert window[0] < raised[0]
    assert window[1] == raised[1] and window[3] == raised[3]
    assert window[2] % 2 == 0 and window[0] + window[2] == raised[0] + raised[2]
    # It stops at the picture's left edge and keeps even dimensions.
    left = busted.reading_window((0, 0, 1920, 1080), (100, 530, 548, 548))
    assert left[0] == 0 and left[2] % 2 == 0


def test_a_character_cut_by_the_reading_window_is_refused() -> None:
    """A silhouette touching the window's left edge leaves part of her unmeasured, and the band
    cut at that edge would still draw her: the layout stops instead of guessing."""
    box = (0, 0, 550, 688)
    with pytest.raises(busted.ReplayError, match="left edge"):
        busted.placement(PICTURE, WIDE, (1370, 390, 550, 688), box=box, screen=True)
    # With her whole silhouette inside the window the band is cut clear of her.
    shape = busted.placement(
        PICTURE, WIDE, (958, 390, 962, 688), box=(412, 0, 550, 688), screen=True
    )
    assert shape.crop[0] + shape.crop[2] <= 958 + 412
    assert shape.crop[0] + shape.crop[2] <= shape.inset[0]


def test_a_silhouette_that_fills_the_reading_window_is_cut() -> None:
    """The flag says the panel would draw a silhouette cut by the window's top edge."""
    directory = Path("/nonexistent")
    assert busted.Masks(directory, (0, 0, 520, 520)).cut
    assert not busted.Masks(directory, (0, 8, 520, 512)).cut


class FakeRun:
    """A stand-in for one run of the matte tool: it writes what the request asks for."""

    def __init__(self, request: Path, masks: int | None = None, code: int = 0) -> None:
        self.request = request
        self.masks = masks
        self.code = code
        self.returncode = code

    def communicate(self, timeout: float | None = None) -> tuple[str, str]:
        if self.masks == 0 and self.code != 0:
            return "", "died"
        found = json.loads(self.request.read_text(encoding="utf-8"))
        start, count = found["start"], found["count"]
        directory = Path(found["directory"])
        directory.mkdir(parents=True, exist_ok=True)
        written = count if self.masks is None else min(count, self.masks)
        for index in range(start, start + written):
            (directory / f"mask-{index:05d}.png").write_bytes(b"")
        (directory / found["bounds"]).write_text(
            json.dumps(
                {"width": found["crop"]["width"], "height": found["crop"]["height"],
                 "bounds": [0, 0, found["crop"]["width"], found["crop"]["height"]]}
            ),
            encoding="utf-8",
        )  # fmt: skip
        return json.dumps({"bounds": [0, 0, 1, 1]}), "" if self.code == 0 else "died"

    def kill(self) -> None:
        self.returncode = -9


def test_a_matte_run_the_service_stopped_is_restarted_and_resumed(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A stopped run keeps its masks; the restart asks only for the ones still missing."""
    source = source_movie(tmp_path)
    directory = tmp_path / "bust"
    started: list[int] = []
    restarts: list[int] = []

    def run(matte: str, request: Path) -> FakeRun:
        found = json.loads(request.read_text(encoding="utf-8"))
        started.append(found["start"])
        first = len(started) == 1
        return FakeRun(request, masks=2 if first else None, code=1 if first else 0)

    monkeypatch.setattr(busted, "start_run", run)
    monkeypatch.setattr(busted, "spans_of", lambda total: [(0, total)])
    monkeypatch.setattr(busted, "restart_service", lambda: restarts.append(1))
    found = busted.masks_for(source, directory, INSET, matte="matte")
    assert started == [0, 2]
    assert restarts == [1]
    assert found.bounds == (0, 0, 520, 520)


def test_a_matte_that_never_finishes_is_reported_with_its_masks_kept(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    source = source_movie(tmp_path)
    directory = tmp_path / "bust"
    restarts: list[int] = []

    monkeypatch.setattr(busted, "start_run", lambda matte, request: FakeRun(request, masks=0))
    monkeypatch.setattr(busted, "spans_of", lambda total: [(0, total)])
    monkeypatch.setattr(busted, "restart_service", lambda: restarts.append(1))
    with pytest.raises(ReplayError, match="stopped after 0 masks of"):
        busted.masks_for(source, directory, INSET, matte="matte")
    assert len(restarts) == busted.RESTARTS


def test_a_run_that_says_nothing_but_writes_every_mask_is_accepted(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """What the run prints is not what proves it: the masks on disk are."""
    source = source_movie(tmp_path)
    directory = tmp_path / "bust"
    monkeypatch.setattr(busted, "start_run", lambda matte, request: FakeRun(request))
    monkeypatch.setattr(busted, "spans_of", lambda total: [(0, total)])
    found = busted.masks_for(source, directory, INSET, matte="matte")
    assert found.bounds == (0, 0, 520, 520)
    assert len(list(found.directory.glob("mask-*.png"))) == busted.MATTE_RATE


def test_the_sequence_is_split_into_the_machines_cores(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """One run reads about four masks a second whatever the others do: the stretches run at once."""
    monkeypatch.setattr(os, "cpu_count", lambda: 16)
    spans = busted.spans_of(1_000)
    assert len(spans) == 8
    assert spans[0] == (0, 125) and spans[-1][0] + spans[-1][1] == 1_000
    # A short sequence is not split further than it has masks.
    assert busted.spans_of(3) == [(0, 1), (1, 1), (2, 1)]
    monkeypatch.setattr(os, "cpu_count", lambda: 1)
    assert busted.spans_of(1_000) == [(0, 1_000)]


def test_a_stopped_run_resumes_from_the_masks_it_wrote(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The masks an interrupted run left are kept, and only the rest are inferred again."""
    source = source_movie(tmp_path)
    directory = tmp_path / "bust"
    masks = directory / busted.MASKS
    masks.mkdir(parents=True)
    for index in range(2):
        (masks / f"mask-{index:05d}.png").write_bytes(b"")
    (masks / busted.MASKS_BOUNDS).write_text(
        json.dumps({"width": 520, "height": 520, "count": 2, "bounds": [4, 5, 300, 400]}),
        encoding="utf-8",
    )
    asked: list[tuple[int, int]] = []

    def run(matte: str, request: Path) -> FakeRun:
        found = json.loads(request.read_text(encoding="utf-8"))
        asked.append((found["start"], found["count"]))
        return FakeRun(request)

    monkeypatch.setattr(busted, "start_run", run)
    monkeypatch.setattr(busted, "spans_of", lambda total: [(0, total)])
    found = busted.masks_for(source, directory, INSET, matte="matte")
    assert asked == [(2, busted.MATTE_RATE - 2)]
    assert len(list(found.directory.glob("mask-*.png"))) == busted.MATTE_RATE


def test_masks_without_their_union_are_made_again(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Without the union the box is unknown, so the sequence is read from the start."""
    source = source_movie(tmp_path)
    directory = tmp_path / "bust"
    masks = directory / busted.MASKS
    masks.mkdir(parents=True)
    (masks / "mask-00000.png").write_bytes(b"")
    asked: list[int] = []

    def run(matte: str, request: Path) -> FakeRun:
        found = json.loads(request.read_text(encoding="utf-8"))
        asked.append(found["start"])
        return FakeRun(request)

    monkeypatch.setattr(busted, "start_run", run)
    monkeypatch.setattr(busted, "spans_of", lambda total: [(0, total)])
    busted.masks_for(source, directory, INSET, matte="matte")
    assert asked == [0]


def bust_copy(tmp_path: Path) -> tuple[Path, Path, Path]:
    """A source, the bust copy made from it, and the native tools that made it."""
    source = source_movie(tmp_path)
    native = tmp_path / "release" / "apple-pro-apps"
    native.parent.mkdir(parents=True)
    native.write_text("", encoding="utf-8")
    fake_matte(native.parent)
    fake_picture(native.parent)
    directory = tmp_path / "bust"
    busted.prepared(
        source, directory, (0, 0, 240, 180), ffmpeg="ffmpeg", ffprobe="ffprobe",
        native=str(native),
    )  # fmt: skip
    return source, directory, native


def test_a_record_that_does_not_say_how_many_masks_were_written_is_refused(
    tmp_path: Path,
) -> None:
    source, directory, native = bust_copy(tmp_path)
    receipt = directory / busted.RECORD
    recorded = json.loads(receipt.read_text(encoding="utf-8"))
    del recorded["seconds"]
    recorded["masks"] = 0
    receipt.write_text(json.dumps(recorded), encoding="utf-8")
    with pytest.raises(ReplayError, match="no longer matches"):
        busted.prepared(
            source, directory, (0, 0, 240, 180), ffmpeg="ffmpeg", ffprobe="ffprobe",
            native=str(native),
        )  # fmt: skip


def test_a_copy_that_moved_a_source_frame_is_not_used(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    source = source_movie(tmp_path)
    native = tmp_path / "release" / "apple-pro-apps"
    native.parent.mkdir(parents=True)
    native.write_text("", encoding="utf-8")
    fake_matte(native.parent)
    fake_picture(native.parent)
    directory = tmp_path / "bust"
    real = video_pts

    def drifted(path: Path, ffprobe: str) -> list[int]:
        if Path(path).parent == directory:
            return []
        return real(path, ffprobe)

    monkeypatch.setattr(busted, "video_pts", drifted)
    with pytest.raises(ReplayError, match="moved a source frame"):
        busted.prepared(
            source, directory, (0, 0, 240, 180), ffmpeg="ffmpeg", ffprobe="ffprobe",
            native=str(native),
        )  # fmt: skip


def test_a_copy_that_draws_the_pages_line_is_not_used(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    source = source_movie(tmp_path)
    native = tmp_path / "release" / "apple-pro-apps"
    native.parent.mkdir(parents=True)
    native.write_text("", encoding="utf-8")
    fake_matte(native.parent)
    fake_picture(native.parent)
    monkeypatch.setattr(busted, "bottom_line", lambda *args, **kwargs: 3)
    with pytest.raises(ReplayError, match="3-row line"):
        busted.prepared(
            source, tmp_path / "bust", (0, 0, 240, 180), ffmpeg="ffmpeg", ffprobe="ffprobe",
            native=str(native),
        )  # fmt: skip


def test_the_layers_are_the_picture_her_cut_out_and_the_mask_that_cuts_her_out(
    tmp_path: Path,
) -> None:
    """A viewer lays the two over each other; the copy the pipeline reads is the same three."""
    source, directory, _ = bust_copy(tmp_path)
    layers = directory / busted.LAYERS
    recorded = json.loads((layers / busted.LAYERS_RECORD).read_text(encoding="utf-8"))
    assert recorded["canvas"] == [1080, 1920]
    assert recorded["audio"] == busted.LAYER_BACKGROUND
    roles = {layer["role"]: layer for layer in recorded["layers"]}
    assert set(roles) == {"background", "character"}
    assert roles["character"]["alpha"] == busted.LAYER_ALPHA
    for name in (busted.LAYER_BACKGROUND, busted.LAYER_CHARACTER, busted.LAYER_ALPHA):
        assert (layers / name).is_file()
    # The character's own file is the panel alone, placed on the canvas by its offset.
    x, y, width, height = roles["character"]["offset"] + roles["character"]["size"]
    assert roles["character"]["size"][0] < recorded["canvas"][0]
    assert x + width <= recorded["canvas"][0]
    # The panel hangs past the bottom edge by the overhang the copy takes off her page.
    assert recorded["canvas"][1] <= y + height < recorded["canvas"][1] * 1.1


def band(low: float, high: float, width: int = 4) -> list[busted.Colour]:
    """A row whose pixels run between two brightnesses: the game's picture is not flat."""
    return [(low, low, low), (high, high, high)] * (width // 2)


def flat(value: float, width: int = 4) -> list[busted.Colour]:
    """A row of one colour: the page is flat."""
    return [(value, value, value)] * width


def test_each_row_is_averaged_and_measured_across_its_width() -> None:
    row = [(0.0, 0.0, 0.0), (100.0, 60.0, 20.0)]
    assert busted.row_means([row]) == [(50.0, 30.0, 10.0)]
    assert busted.row_spread([row]) == [60.0]


def test_a_flat_row_is_measured_apart_from_a_varied_one() -> None:
    """The page is flat across its width; the game's picture is not."""
    assert busted.row_flatness([flat(200.0, 10)]) == [0.0]
    assert busted.row_flatness([band(0.0, 100.0, 10)]) == [100.0]


def test_the_pages_own_rows_say_where_the_picture_stops() -> None:
    """The rows of the measured rectangle that are the page are taken off both edges."""
    rows = [flat(200.0)] * 3 + [band(0.0, 100.0)] * 8 + [flat(200.0)] * 3
    assert busted.page_edges(rows, [flat(200.0)] * 4) == (3, 3)


def test_a_picture_that_reaches_both_edges_keeps_every_row() -> None:
    """Every row is the game's: nothing is taken off the picture."""
    rows = [band(0.0, 100.0)] * 14
    assert busted.page_edges(rows, [flat(200.0)] * 4) == (0, 0)


def test_a_page_the_same_colour_as_the_picture_marks_no_boundary() -> None:
    assert busted.page_edges([flat(50.0)] * 14, [flat(50.0)] * 4) == (0, 0)


def test_a_band_more_than_half_the_rectangle_is_not_a_picture() -> None:
    """A clip that is mostly the page (c0000) is left as measured."""
    rows = [flat(200.0)] * 8 + [band(0.0, 100.0)] * 5
    assert busted.page_edges(rows, [flat(200.0)] * 4) == (0, 0)


def test_a_short_band_inside_the_picture_is_not_trimmed() -> None:
    """A band of fewer than three rows is left: it is not a boundary worth cutting."""
    rows = [flat(200.0)] * 2 + [band(0.0, 100.0)] * 12
    assert busted.page_edges(rows, [flat(200.0)] * 4) == (0, 0)


def test_the_pictures_edges_are_taken_off_it(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    calls: list[tuple[int, int, int]] = []

    def probe(
        source: Path, x: int, y: int, width: int, count: int, **kwargs: object
    ) -> list[list[busted.Colour]]:
        calls.append((y, count, width))
        if y == 10:
            return [flat(200.0)] * 4 + [band(0.0, 100.0)] * 130 + [flat(200.0)] * 6
        return [flat(200.0)] * count

    monkeypatch.setattr(busted, "probe_rows", probe)
    picture = (0, 10, 240, 140)
    assert busted.trimmed_picture(
        tmp_path / "movie.mp4", picture, ffmpeg="ffmpeg", frame_height=180
    ) == (0, 14, 240, 130)
    assert calls == [(10, 140, 240), (0, 10, 240), (150, 30, 240)]


def test_a_picture_with_no_page_rows_beside_it_is_left_whole(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    def probe(*args: object, **kwargs: object) -> list[list[busted.Colour]]:
        raise AssertionError("nothing to probe")

    monkeypatch.setattr(busted, "probe_rows", probe)
    picture = (0, 0, 240, 180)
    assert busted.trimmed_picture(
        tmp_path / "movie.mp4", picture, ffmpeg="ffmpeg", frame_height=180
    ) == picture


def test_a_band_too_narrow_to_measure_is_no_line(tmp_path: Path) -> None:
    """The strip beside her has to be wide enough to compare with the frame above it."""
    output = tmp_path / "copy.mp4"
    panel = (0, 0, 1076, 100)
    assert busted.bottom_line(output, ffmpeg="ffmpeg", panel=panel) == 0


def test_a_picture_too_small_for_the_canvas_is_refused() -> None:
    with pytest.raises(ReplayError, match="too small"):
        busted.inside((0, 0, 1, 1), (9, 16))


def probe(root: Path, name: str, body: str) -> Path:
    """A stand-in for ffprobe that answers with ``body``."""
    tool = root / name
    tool.write_text(f"#!{sys.executable}\nprint({body!r})\n", encoding="utf-8")
    tool.chmod(0o700)
    return tool


def test_a_source_that_reports_no_size_or_duration_is_refused(tmp_path: Path) -> None:
    source = tmp_path / "movie.mp4"
    source.write_bytes(b"")
    with pytest.raises(ReplayError, match="no frame size"):
        busted.frame_size(source, str(probe(tmp_path, "no-size", "{}")))
    with pytest.raises(ReplayError, match="no duration"):
        busted.seconds_of(source, str(probe(tmp_path, "no-duration", '{"format": {}}')))


def test_a_picture_measurement_without_a_rectangle_is_refused(tmp_path: Path) -> None:
    source = tmp_path / "movie.mp4"
    source.write_bytes(b"")
    tool = probe(tmp_path, "no-rect", "{}")
    with pytest.raises(ReplayError, match="no rectangle"):
        busted.picture_for(source, tmp_path, tool=str(tool))


def test_a_union_that_names_no_box_is_refused(tmp_path: Path) -> None:
    masks = tmp_path / "masks"
    masks.mkdir()
    with pytest.raises(ReplayError, match="did not report"):
        busted.merge_bounds(masks, [(0, 1)])
    (masks / busted.MASKS_BOUNDS).write_text(json.dumps({"bounds": "no"}), encoding="utf-8")
    with pytest.raises(ReplayError, match="did not report"):
        busted.bounds_of(masks)


def test_the_stretches_are_merged_into_one_union(tmp_path: Path) -> None:
    """Two runs report a box each; the panel is framed by both, and each file is spent."""
    masks = tmp_path / "masks"
    masks.mkdir()
    for start, box in ((0, [10, 20, 30, 40]), (50, [5, 15, 60, 50])):
        (masks / f"masks-bounds-{start:05d}.json").write_text(
            json.dumps({"width": 100, "height": 200, "bounds": box}), encoding="utf-8"
        )
    busted.merge_bounds(masks, [(0, 50), (50, 50)])
    found = json.loads((masks / busted.MASKS_BOUNDS).read_text(encoding="utf-8"))
    assert found["bounds"] == [5, 15, 60, 50]
    assert not list(masks.glob("masks-bounds-*.json"))


def test_a_source_too_short_for_a_silhouette_is_refused(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    source = source_movie(tmp_path)
    monkeypatch.setattr(busted, "seconds_of", lambda path, ffprobe: 0.0)
    with pytest.raises(ReplayError, match="too short"):
        busted.masks_for(source, tmp_path / "bust", INSET, matte="matte")


def test_a_stretch_already_read_is_not_read_again(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """One stretch with every mask is skipped; a run that hangs is killed and reported."""
    source = source_movie(tmp_path)
    masks = tmp_path / "masks"
    masks.mkdir()
    (masks / "mask-00000.png").write_bytes(b"")

    class Hanging:
        returncode = -9

        def __init__(self) -> None:
            self.hung = False

        def communicate(self, timeout: float | None = None) -> tuple[str, str]:
            if not self.hung:
                self.hung = True
                raise subprocess.TimeoutExpired("matte", 1.0)
            return "", ""

        def kill(self) -> None:
            pass

    monkeypatch.setattr(busted, "start_run", lambda *args: Hanging())
    failed = busted.read_spans("matte", source, masks, INSET, [(0, 1), (1, 2)], tmp_path)
    assert failed == [(1, 2)]


def test_the_shared_model_service_is_restarted(monkeypatch: pytest.MonkeyPatch) -> None:
    asked: list[list[str]] = []

    def run(command: list[str], **kwargs: object) -> None:
        asked.append(command)

    monkeypatch.setattr(subprocess, "run", run)
    monkeypatch.setattr(time, "sleep", lambda seconds: None)
    busted.restart_service()
    assert asked == [["sudo", "-n", "/usr/bin/killall", "-9", "modelmanagerd"]]


def test_the_copy_needs_a_directory_of_its_own(tmp_path: Path) -> None:
    source = source_movie(tmp_path)
    with pytest.raises(ReplayError, match="apart from its source"):
        busted.prepared(
            source, tmp_path, INSET, ffmpeg="ffmpeg", ffprobe="ffprobe", native="native",
        )  # fmt: skip


def test_a_record_without_its_picture_is_refused(tmp_path: Path) -> None:
    source = source_movie(tmp_path)
    directory = tmp_path / "bust"
    directory.mkdir()
    (directory / busted.RECORD).write_text(json.dumps({"window": list(INSET)}), encoding="utf-8")
    with pytest.raises(ReplayError, match="no longer matches"):
        busted.prepared(
            source, directory, INSET, ffmpeg="ffmpeg", ffprobe="ffprobe", native="native",
        )  # fmt: skip


def test_the_copy_carries_the_sources_colour_and_its_own_audio_codec() -> None:
    shape = busted.placement(PICTURE, WIDE, INSET)
    stream: dict[str, object] = {
        "r_frame_rate": "30/1",
        "time_base": "1/30",
        "color_range": "tv",
        "color_space": "bt709",
    }
    command = busted.render_command(
        Path("in.mp4"), Path("out.mp4"), shape, stream, {"codec_name": "aac"},
        ffmpeg="ffmpeg", masks=Path("masks"),
    )  # fmt: skip
    assert "-color_range" in command and "tv" in command
    assert command[command.index("-c:a") + 1] == "copy"
    other = busted.render_command(
        Path("in.mp4"), Path("out.mp4"), shape, stream, {"codec_name": "opus"},
        ffmpeg="ffmpeg", masks=Path("masks"),
    )  # fmt: skip
    assert other[other.index("-c:a") + 1] == "alac"


def test_a_fitted_picture_keeps_the_short_screen_below_the_safe_zone() -> None:
    """``picture: "screen"`` cuts the screen short to drop the corner character and puts it
    between the upper safe zone and the enlarged character."""
    shape = busted.placement(PICTURE, WIDE, INSET, screen=True)
    # The screen is cut at the character's left edge, never drawing her corner twice.
    assert shape.crop == (0, 0, 1400, 1080)
    assert shape.picture[2] <= 1080
    assert shape.picture[3] % 2 == 0
    assert shape.picture[1] == busted.screen_band_top() == 192  # top of the upper safe zone
    assert shape.picture[1] + shape.picture[3] <= shape.placed[1]  # clear of the character
    assert shape.bars == (shape.picture[1], 1920 - shape.picture[1] - shape.picture[3])
    assert shape.bars[0] == 192 and shape.bars[1] > 0
    # A tall 4:3 screen placed above the character starts at the safe zone too.
    tall = busted.fitted_picture((0, 0, 1440, 1080), above_y=960)
    assert tall[1] == 192 and tall[1] + tall[3] <= 960
    # Without above_y, fitted_picture centres vertically
    centred = busted.fitted_picture(PICTURE)
    assert centred[1] == (1920 - centred[3]) // 2


def test_the_short_screen_excludes_the_corner_character() -> None:
    """The screen band never carries the bottom-right character the panel already draws."""
    # Her left edge cuts the picture's right side when that keeps more of the screen.
    assert busted.shortened((0, 0, 1920, 1080), (1700, 540, 220, 540)) == (0, 0, 1700, 1080)
    # Her top edge cuts the bottom when that keeps more.
    assert busted.shortened((0, 0, 1920, 1080), (200, 300, 120, 780)) == (0, 0, 1920, 300)
    # A character outside the picture leaves it whole.
    assert busted.shortened((0, 0, 1920, 1080), (1920, 540, 0, 540)) == (0, 0, 1920, 1080)
    assert busted.shortened((0, 0, 1200, 800), (1300, 540, 200, 540)) == (0, 0, 1200, 800)
    # A character at the picture's own corner still leaves the widest part of the screen.
    cut = busted.shortened((0, 0, 1200, 800), (20, 20, 400, 400))
    assert cut[2] * cut[3] > 0 and (cut[2] < 1200 or cut[3] < 800)
    # An odd left edge is rounded down: the cut never keeps one column of her.
    assert busted.shortened((0, 0, 1920, 1080), (1701, 540, 220, 540)) == (0, 0, 1700, 1080)


def test_a_fitted_picture_leaves_the_character_framed_by_the_canvas() -> None:
    """In the default game-screen layout the bust fills the bottom half of the portrait canvas."""
    fitted = busted.placement(PICTURE, WIDE, INSET, screen=True)
    cropped = busted.placement(PICTURE, WIDE, INSET)
    # The panel fills the bottom half: scaled by whichever of width or height fills it more.
    assert fitted.placed[2] >= 1080 or fitted.placed[3] >= 1060
    assert fitted.placed[1] <= 1920 // 2
    assert (
        fitted.placed[1] + fitted.placed[3] - round(fitted.placed[3] * busted.OVERHANG) >= 1920 // 2
    )
    # Half-screen bust is larger than the 9:16 centre-crop overlay panel
    assert fitted.placed[3] > cropped.placed[3]


def test_a_fitted_picture_fills_the_canvas_with_a_blurred_copy() -> None:
    shape = busted.placement(PICTURE, WIDE, INSET, screen=True)
    graph = busted.graph(shape, "30/1")
    placed_x, _, placed_w, placed_h = shape.picture
    crop_x, crop_y, crop_w, crop_h = shape.crop
    assert f"crop={crop_w}:{crop_h}:{crop_x}:{crop_y}" in graph
    assert f"scale={placed_w}:{placed_h}" in graph
    # the room above and below is the picture itself, blurred, never a flat bar
    assert f"gblur=sigma={busted.BLUR_SIGMA}" in graph
    assert f"overlay={placed_x}:" in graph
    assert "pad=" not in graph


def test_a_fitted_copy_records_the_blurred_fill_it_was_made_with() -> None:
    """A copy made before the fill was blurred is not the copy this code makes now."""
    assert busted.FILL == "blur"
    assert "fill" in busted.IDENTITY


def test_the_masks_stop_at_the_sources_last_frame(tmp_path: Path) -> None:
    """Masks that outlast the source add frames to the copy that the source never had."""
    import shutil

    ffmpeg, ffprobe = shutil.which("ffmpeg"), shutil.which("ffprobe")
    assert ffmpeg is not None
    assert ffprobe is not None
    source = tmp_path / "source.mp4"
    subprocess.run(
        [
            ffmpeg,
            "-y",
            "-v",
            "error",
            "-f",
            "lavfi",
            "-i",
            "testsrc2=size=480x270:rate=30:duration=2",
            "-f",
            "lavfi",
            "-i",
            "anullsrc=r=48000:cl=stereo",
            "-shortest",
            "-c:v",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            "-c:a",
            "aac",
            str(source),
        ],  # fmt: skip
        check=True,
        capture_output=True,
        timeout=120,
    )
    masks = tmp_path / "masks"
    masks.mkdir()
    one = masks / "mask-00000.png"
    subprocess.run(
        [ffmpeg, "-y", "-v", "error", "-f", "lavfi", "-i", "color=c=black:s=480x480:d=1",
         "-vf", "drawbox=x=120:y=120:w=240:h=240:c=white:t=fill", "-frames:v", "1", str(one)],
        check=True, capture_output=True, timeout=120,
    )  # fmt: skip
    # Twelve masks at MATTE_RATE cover 2.4 s: their last one runs past the source's last frame.
    for index in range(1, 12):
        (masks / f"mask-{index:05d}.png").write_bytes(one.read_bytes())
    shape = busted.placement(
        (0, 0, 480, 270), (480, 270), (300, 60, 160, 200), box=(0, 0, 160, 200)
    )
    stream: dict[str, object] = {"time_base": "1/15360", "r_frame_rate": "30/1"}
    pts = video_pts(source, ffprobe)
    copy = tmp_path / "copy.mp4"
    command = busted.render_command(
        source, copy, shape, stream, {"codec_name": "aac"}, ffmpeg=ffmpeg, masks=masks,
        frames=len(pts),
    )  # fmt: skip
    command[command.index("-enc_time_base") + 1] = "1/15360"
    subprocess.run(command, check=True, capture_output=True, timeout=300)
    assert len(video_pts(copy, ffprobe)) == len(pts)
    assert video_pts(copy, ffprobe) == pts


def test_a_cropped_picture_is_still_stretched_to_the_canvas() -> None:
    graph = busted.graph(busted.placement(PICTURE, WIDE, INSET), "30/1")
    assert "pad=" not in graph
    assert "scale=1080:1920" in graph


def test_the_fitted_intent_is_read_from_the_orientation(tmp_path: Path) -> None:
    root = configured(
        tmp_path / "recording",
        {"aspect": [9, 16], "follow": "bust", "inset": list(INSET), "picture": "screen"},
    )
    assert busted.fits(root) is True
    assert busted.intent(root) == INSET
    assert (
        busted.fits(
            configured(
                tmp_path / "plain", {"aspect": [9, 16], "follow": "bust", "inset": list(INSET)}
            )
        )
        is False
    )
    assert busted.fits(tmp_path / "unconfigured") is False


def test_a_denser_matte_is_reused_and_cut_at_its_own_rate(tmp_path: Path) -> None:
    """A matte read on another host is denser than the model service's five a second.

    The copy has to be cut at the rate the masks were read at, or ffmpeg would play 87,000 masks
    as if they were 29,000 and her silhouette would run ahead of the picture.
    """
    directory = tmp_path / "copy"
    masks = directory / busted.MASKS
    masks.mkdir(parents=True)
    source = tmp_path / "source.mp4"
    source.write_bytes(b"not really a movie")
    for index in range(30):
        (masks / f"mask-{index:05d}.png").write_bytes(b"x")
    (directory / busted.MASKS_RECORD).write_text(
        json.dumps(
            {
                "window": [0, 0, 490, 490],
                "rate": 15,
                "sourceSize": source.stat().st_size,
                "seconds": 2.0,
                "count": 30,
                "bounds": [1, 2, 3, 4],
            }
        ),
        encoding="utf-8",
    )
    found = busted.masks_for(source, directory, (0, 0, 490, 490), matte="true", ffprobe="ffprobe")
    assert found.rate == 15
    assert found.bounds == (1, 2, 3, 4)
    command = busted.layers_command(
        source,
        tmp_path / "layers",
        busted.Placement(
            crop=(0, 0, 1080, 1920),
            inset=(0, 0, 490, 490),
            window=(0, 0, 490, 490),
            placed=(204, 1168, 670, 836),
        ),
        {"r_frame_rate": "30/1", "time_base": "1/30"},
        {},
        ffmpeg="ffmpeg",
        masks=found.directory,
        copy=None,
        rate=found.rate,
    )
    at = command.index(str(found.directory / "mask-%05d.png"))
    assert command[at - 5 : at - 3] == ["-framerate", "15"]


def test_a_mat_read_at_another_rate_stops_the_copy_instead_of_being_deleted(
    tmp_path: Path,
) -> None:
    """A matte read at fifteen a second is not deleted on the way past.

    The copy cannot play it at five, and it is not a cache: an hour of another host's work is
    kept, and the copy stops naming both readings (user, 2026-12-06).
    """
    directory = tmp_path / "copy"
    masks = directory / busted.MASKS
    masks.mkdir(parents=True)
    source = tmp_path / "source.mp4"
    source.write_bytes(b"not really a movie")
    for index in range(30):
        (masks / f"mask-{index:05d}.png").write_bytes(b"x")
    (directory / busted.MASKS_RECORD).write_text(
        json.dumps(
            {
                "window": [1406, 446, 490, 612],
                "rate": 15,
                "sourceSize": source.stat().st_size,
                "seconds": 2.0,
                "count": 30,
                "bounds": [0, 0, 490, 612],
            }
        ),
        encoding="utf-8",
    )
    with pytest.raises(ReplayError, match="read 15 times a second"):
        busted.masks_for(source, directory, (1406, 568, 490, 490), matte="true")
    assert len(list(masks.glob("mask-*.png"))) == 30


def test_the_last_silhouette_is_held_for_the_fraction_a_rate_leaves(
    tmp_path: Path,
) -> None:
    """A sequence one frame short of the picture is held, not read again.

    Fifteen a second does not divide this duration, so the sequence ends a fraction of a frame
    before the source and the copy's frame gate throws its last frame away (found 2026-12-06).
    """
    directory = tmp_path / "copy"
    masks = directory / busted.MASKS
    masks.mkdir(parents=True)
    source = tmp_path / "source.mp4"
    source.write_bytes(b"not really a movie")
    for index in range(29):
        (masks / f"mask-{index:05d}.png").write_bytes(b"silhouette")
    (masks / busted.MASKS_BOUNDS).write_text(
        json.dumps({"width": 490, "height": 612, "bounds": [0, 0, 490, 612]}), encoding="utf-8"
    )
    (directory / busted.MASKS_RECORD).write_text(
        json.dumps(
            {
                "window": [1406, 446, 490, 612],
                "rate": 15,
                "sourceSize": source.stat().st_size,
                "seconds": 2.0,
                "count": 29,
                "bounds": [0, 0, 490, 612],
            }
        ),
        encoding="utf-8",
    )
    found = busted.masks_for(source, directory, (1406, 446, 490, 612), matte="true")
    assert found.rate == 15
    assert len(list(masks.glob("mask-*.png"))) == 30
    assert (masks / "mask-00029.png").read_bytes() == (masks / "mask-00028.png").read_bytes()


def test_a_copy_whose_masks_were_retired_is_reused_not_rebuilt(
    tmp_path: Path,
) -> None:
    """The copy remembers the density it was cut at after its masks are retired.

    Reading the default five beside a fifteen-a-second copy made every later run rebuild
    thirty-four minutes of video for nothing (found 2026-12-06).
    """
    directory = tmp_path / "bust"
    directory.mkdir()
    source = tmp_path / "source.mp4"
    source.write_bytes(b"not really a movie")
    output = directory / source.name
    output.write_bytes(b"a copy")
    (directory / busted.MASKS).mkdir()
    (directory / busted.RECORD).write_text(
        json.dumps(
            {
                "source": str(source),
                "sourceSize": source.stat().st_size,
                "sourceSHA256": sha256(source),
                "window": list(INSET),
                "picture": list(PICTURE),
                "matte": {"rate": 15, "tool": busted.MATTE},
                "codeVersion": busted.CODE_VERSION,
                "fitted": True,
                "fill": busted.FILL,
                "output": str(output),
                "outputSHA256": sha256(output),
                "seconds": 2.0,
                "masks": 30,
            }
        ),
        encoding="utf-8",
    )
    monkeypatch = pytest.MonkeyPatch()
    monkeypatch.setattr(
        busted, "masks_for", lambda *a, **k: pytest.fail("the retired masks were read again")
    )
    try:
        found = busted.prepared(
            source,
            directory,
            INSET,
            ffmpeg="ffmpeg",
            ffprobe="ffprobe",
            native="native",
            fitted=True,
        )
    finally:
        monkeypatch.undo()
    assert found == output


def test_the_configured_host_is_the_one_the_copy_reads_on(tmp_path: Path) -> None:
    """A checkout that names a matte host reads there, without anyone choosing one.

    The game-screen pattern then runs on a new recording with no window, density or machine
    picked by hand (user, 2026-12-06).
    """
    named = {
        "hosts": [
            {
                "alias": "colab-replay",
                "workspace": "/content",
                "model": "/content/anime-seg",
                "checkpoint": "/content/anime-seg/isnetis.ckpt",
                "ffmpeg": "/usr/bin/ffmpeg",
                "batch": 8,
            }
        ]
    }
    checkout = tmp_path / "checkout"
    (checkout / "edits" / "work" / "recording-pipeline").mkdir(parents=True)
    (checkout / "edits" / "work" / "recording-pipeline" / busted.MATTE_HOSTS).write_text(
        json.dumps(named), encoding="utf-8"
    )
    monkeypatch = pytest.MonkeyPatch()
    monkeypatch.setattr(busted, "checkout_root", lambda: checkout)
    try:
        found = busted.chosen_host()
    finally:
        monkeypatch.undo()
    assert found is not None
    assert found.alias == "colab-replay"
    assert found.workspace == "/content"
    assert found.batch == 8
    assert found.windows is False


def test_a_checkout_without_a_matte_host_reads_on_the_model_service(
    tmp_path: Path,
) -> None:
    """No configuration means the model service, exactly as before."""
    monkeypatch = pytest.MonkeyPatch()
    monkeypatch.setattr(busted, "checkout_root", lambda: tmp_path)
    try:
        assert busted.chosen_host() is None
    finally:
        monkeypatch.undo()


def test_scaled_bitrate_handles_megabits_and_kilobits() -> None:
    assert busted.scaled_bitrate("10M", 0.35) == "3500k"
    assert busted.scaled_bitrate("10000k", 0.35) == "3500k"
    assert busted.scaled_bitrate("auto", 0.35) == "auto"


def test_prepared_clears_stale_layers_on_retry_and_supports_single_stream(
    tmp_path: Path,
) -> None:
    """Interrupted layer files must not block retries, and layers=False skips extra encodes."""
    source = source_movie(tmp_path)
    tools = tmp_path / "tools"
    tools.mkdir()
    native = tools / "apple-pro-apps"
    native.write_text("", encoding="utf-8")
    fake_picture(tools)
    fake_matte(tools)
    inset = (140, 80, 96, 96)

    with_layers = tmp_path / "with-layers"
    stale_dir = with_layers / busted.LAYERS
    stale_dir.mkdir(parents=True)
    for stale in (busted.LAYER_BACKGROUND, busted.LAYER_CHARACTER, busted.LAYER_ALPHA):
        (stale_dir / stale).write_bytes(b"interrupted")
    out = busted.prepared(
        source, with_layers, inset, ffmpeg="ffmpeg", ffprobe="ffprobe", native=str(native)
    )
    assert out.is_file()
    assert (stale_dir / busted.LAYERS_RECORD).is_file()

    single = tmp_path / "single-stream"
    out_single = busted.prepared(
        source,
        single,
        inset,
        ffmpeg="ffmpeg",
        ffprobe="ffprobe",
        native=str(native),
        layers=False,
    )
    assert out_single.is_file()
    assert not (single / busted.LAYERS).exists()


def test_prepared_uses_local_matte_movie_and_reuses_receipt(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Local MPS matte writes a single masks.mp4, composes from it, and cleans it up."""
    from replay import source_matte_local as local_matte

    source = source_movie(tmp_path)
    tools = tmp_path / "tools"
    tools.mkdir()
    native = tools / "apple-pro-apps"
    native.write_text("", encoding="utf-8")
    fake_picture(tools)
    fake_matte(tools)
    inset = (140, 80, 96, 96)
    directory = tmp_path / "local-mps"
    fake_model = tmp_path / "anime-seg"
    fake_model.mkdir()

    def fake_read(
        src: Path,
        out_dir: Path,
        window: tuple[int, int, int, int],
        *,
        seconds: float,
        ffmpeg: str,
        ffprobe: str,
        model_dir: Path | None = None,
    ) -> local_matte.LocalMatte:
        assert model_dir == fake_model
        movie = out_dir / local_matte.MASKS_MOVIE
        subprocess.run(
            [
                ffmpeg,
                "-v",
                "error",
                "-y",
                "-f",
                "lavfi",
                "-i",
                f"color=c=white:s={window[2]}x{window[3]}:r=15:d={seconds}",
                "-c:v",
                "libx264",
                "-pix_fmt",
                "yuv420p",
                str(movie),
            ],
            check=True,
        )
        bounds = (0, 0, window[2], window[3])
        (out_dir / local_matte.MASKS_RECORD).write_text(
            json.dumps(
                {
                    "window": list(window),
                    "rate": 15,
                    "sourceSize": src.stat().st_size,
                    "seconds": seconds,
                    "count": 15,
                    "bounds": list(bounds),
                    "movie": local_matte.MASKS_MOVIE,
                    "backend": local_matte.BACKEND,
                }
            ),
            encoding="utf-8",
        )
        return local_matte.LocalMatte(movie, bounds, rate=15, count=15)

    monkeypatch.setattr(local_matte, "read", fake_read)
    out = busted.prepared(
        source,
        directory,
        inset,
        ffmpeg="ffmpeg",
        ffprobe="ffprobe",
        native=str(native),
        layers=False,
        local_model=fake_model,
    )
    assert out.is_file()
    assert not (directory / local_matte.MASKS_MOVIE).exists()
    receipt = json.loads((directory / busted.RECORD).read_text(encoding="utf-8"))
    assert receipt["matte"] == {"rate": 15, "tool": local_matte.BACKEND}
    assert receipt["masks"] == 15

    # Re-calling prepared() reuses the completed bust copy without running matte again.
    monkeypatch.setattr(local_matte, "read", lambda *a, **k: pytest.fail("should reuse"))
    assert (
        busted.prepared(
            source,
            directory,
            inset,
            ffmpeg="ffmpeg",
            ffprobe="ffprobe",
            native=str(native),
            layers=False,
            local_model=fake_model,
        )
        == out
    )


def test_large_png_mask_directory_is_packed_into_a_single_movie(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A large legacy PNG mask sequence packs sequentially into masks.mp4 before encoding."""
    directory = tmp_path / "copy"
    masks = directory / busted.MASKS
    masks.mkdir(parents=True)
    source = tmp_path / "source.mp4"
    source.write_bytes(b"not really a movie")
    subprocess.run(
        [
            "ffmpeg",
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "color=c=white:s=64x64:r=5:d=1",
            "-frames:v",
            "5",
            "-start_number",
            "0",
            str(masks / "mask-%05d.png"),
        ],
        check=True,
    )
    (directory / busted.MASKS_RECORD).write_text(
        json.dumps(
            {
                "window": [0, 0, 64, 64],
                "rate": 5,
                "sourceSize": source.stat().st_size,
                "seconds": 1.0,
                "count": 5,
                "bounds": [0, 0, 64, 64],
            }
        ),
        encoding="utf-8",
    )
    monkeypatch.setattr(busted, "PACK_PNG_THRESHOLD", 5)
    found = busted.masks_for(source, directory, (0, 0, 64, 64), matte="true", ffmpeg="ffmpeg")
    assert found.directory == directory / "masks.mp4"
    assert found.directory.is_file()
    assert not masks.exists()
    assert found.count == 5


def test_enhanced_character_graphs_and_commands_wire_third_input(tmp_path: Path) -> None:
    """Pre-enhanced character streams enter as input [2:v] without re-cropping [0:v]."""
    shape = busted.placement(PICTURE, WIDE, INSET, screen=True)
    sr_movie = tmp_path / "character-sr.mp4"
    stream: dict[str, object] = {"r_frame_rate": "30/1", "time_base": "1/15360"}
    audio: dict[str, object] = {"codec_name": "aac"}

    fg = busted.graph(shape, "30/1", frames=30, enhanced_character=True)
    assert "[2:v]scale=" in fg and "[0:v]split=2" not in fg
    cmd = busted.render_command(
        tmp_path / "src.mp4",
        tmp_path / "out.mp4",
        shape,
        stream,
        audio,
        ffmpeg="ffmpeg",
        masks=tmp_path / "masks",
        frames=30,
        character=sr_movie,
    )
    assert str(sr_movie) in cmd and "[2:v]scale=" in cmd[cmd.index("-filter_complex") + 1]

    lg_comp = busted.layers_graph(shape, "30/1", composite=True, frames=30, enhanced_character=True)
    lg_only = busted.layers_graph(
        shape, "30/1", composite=False, frames=30, enhanced_character=True
    )
    assert "[2:v]scale=" in lg_comp and "[0:v]split=2" not in lg_comp
    assert "[2:v]scale=" in lg_only and "[0:v]split=2" not in lg_only
    lcmd = busted.layers_command(
        tmp_path / "src.mp4",
        tmp_path / "layers",
        shape,
        stream,
        audio,
        ffmpeg="ffmpeg",
        masks=tmp_path / "masks",
        copy=tmp_path / "copy.mp4",
        frames=30,
        character=sr_movie,
    )
    assert str(sr_movie) in lcmd


def test_fitted_prepared_enhances_character_before_compositing_and_retires_intermediate(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Game-screen bust copies enhance only the character crop before compositing, then clean up."""
    source = source_movie(tmp_path)
    native = tmp_path / "release" / "apple-pro-apps"
    native.parent.mkdir(parents=True)
    native.write_text("", encoding="utf-8")
    # Her silhouette sits inside the window: touching its left edge would be refused.
    fake_matte(native.parent, box=(60, 30, 120, 120))
    fake_picture(native.parent)
    directory = tmp_path / "bust"

    seen: list[tuple[tuple[int, int, int, int], tuple[int, int]]] = []

    def fake_enhance(
        src: Path,
        out_dir: Path,
        crop: tuple[int, int, int, int],
        size: tuple[int, int],
        stream: dict[str, object],
        *,
        frames: int,
        ffmpeg: str,
        python: Path,
        model: Path,
        checkout: Path,
    ) -> Path:
        seen.append((crop, size))
        out = out_dir / "character-sr.mp4"
        subprocess.run(
            [
                ffmpeg,
                "-v",
                "error",
                "-y",
                "-i",
                str(src),
                "-vf",
                f"crop={crop[2]}:{crop[3]}:{crop[0]}:{crop[1]},scale={size[0]}:{size[1]}",
                "-c:v",
                "libx264",
                "-pix_fmt",
                "yuv420p",
                str(out),
            ],
            check=True,
        )
        (out_dir / "character-sr.json").write_text("{}", encoding="utf-8")
        return out

    monkeypatch.setattr(source_bust_sr, "enhance_character", fake_enhance)
    copy = busted.prepared(
        source,
        directory,
        (0, 0, 240, 180),
        ffmpeg="ffmpeg",
        ffprobe="ffprobe",
        native=str(native),
        fitted=True,
        layers=False,
        sr_runtime=(tmp_path / "python", tmp_path / "realesr-animevideov3.pth"),
    )
    assert size_of(copy) == "1080,1920,1:1"
    assert video_pts(copy, "ffprobe") == video_pts(source, "ffprobe")
    assert len(seen) == 1
    assert seen[0][0] == (60, 30, 120, 120)
    assert not (directory / "character-sr.mp4").exists()
    assert not (directory / "character-sr.json").exists()
    recorded = json.loads((directory / busted.RECORD).read_text(encoding="utf-8"))
    assert recorded["codeVersion"] == busted.CODE_VERSION
    assert recorded["characterSR"]["model"] == "realesr-animevideov3.pth"
    assert recorded["characterSR"]["size"] == list(seen[0][1])
    assert len(recorded["screenRect"]) == 4

    # Chosen SR runtime helper delegates to source_bust_sr.available
    monkeypatch.setattr(busted, "checkout_root", lambda: tmp_path)
    assert busted.chosen_sr_runtime() is None


def test_her_silhouette_centre_not_her_clipped_box_centres_the_panel() -> None:
    """A corner character is cut at the frame's right edge: centring her box leaves her right."""
    window = (958, 390, 962, 688)
    box = (412, 0, 550, 688)  # reaches the window's right edge
    boxed = busted.placement(PICTURE, WIDE, window, box=box, screen=True)
    centred = busted.placement(PICTURE, WIDE, window, box=box, screen=True, center_x=590)
    assert boxed.placed[1] == 960  # height-framed: she always starts at the middle line
    assert boxed.placed[0] == busted.even((1080 - boxed.placed[2]) / 2)  # box centred, her right
    placed_x, _, placed_w, _ = centred.placed
    assert placed_x + (590 - box[0]) * placed_w / box[2] == pytest.approx(540, abs=1.0)


def test_a_narrow_silhouette_never_starts_above_the_middle_line() -> None:
    """A narrower box is framed by height too, not stretched past y=960 (c0005 regression)."""
    narrow = busted.placement(
        PICTURE, WIDE, (974, 396, 946, 676), box=(437, 145, 509, 531), screen=True
    )
    wide = busted.placement(
        PICTURE, WIDE, (960, 394, 960, 686), box=(385, 147, 575, 539), screen=True
    )
    assert narrow.placed[1] == wide.placed[1] == 960
    assert narrow.placed[3] == wide.placed[3]


def test_a_silhouette_centre_outside_her_window_is_refused() -> None:
    with pytest.raises(ReplayError, match="centre"):
        busted.placement(
            PICTURE, WIDE, (958, 390, 962, 688), box=(412, 0, 550, 688), screen=True, center_x=2000
        )
