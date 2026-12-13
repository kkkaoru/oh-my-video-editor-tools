"""An original the Viewer cannot open takes an H.264 body, keeping the undecodable stream."""

import json
import subprocess
from pathlib import Path

import pytest

from replay import playable_original
from replay.core import ReplayError

REAL_RUN = subprocess.run
TONE = "0.1*sin(2*PI*440*t)|0.1*sin(2*PI*440*t)"


def movie_at(root: Path, codec: str, sound: bool = True) -> Path:
    """A 1 s, 30 fps clip in `codec`, with a stereo tone when `sound`."""
    movie = root / "2026-12-08_07-30-17_JST_youtube-x.mp4"
    REAL_RUN(
        [
            "ffmpeg",
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "testsrc2=size=64x112:rate=30:d=1",
            *(["-f", "lavfi", "-i", f"aevalsrc={TONE}:s=48000:d=1"] if sound else []),
            "-c:v",
            "libvpx-vp9" if codec == "vp9" else "libx264",
            *(["-c:a", "aac", "-shortest"] if sound else []),
            str(movie),
        ],
        check=True,
    )
    return movie


def test_shape_reports_the_codec_bitrate_duration_and_sound(tmp_path: Path) -> None:
    movie = movie_at(tmp_path, "vp9")
    codec, bitrate, duration, sound = playable_original.shape("ffprobe", movie)
    assert (codec, sound) == ("vp9", True)
    assert bitrate > 0
    assert abs(duration - 1) < 0.2


def test_shape_derives_the_bitrate_from_the_size_when_the_stream_has_none(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    payload = {
        "streams": [{"codec_type": "video", "codec_name": "vp9"}],
        "format": {"duration": "10", "size": "1000000"},
    }
    monkeypatch.setattr(
        subprocess,
        "run",
        lambda *a, **k: subprocess.CompletedProcess(a, 0, json.dumps(payload), ""),
    )
    assert playable_original.shape("ffprobe", Path("x.mp4")) == (
        "vp9",
        800_000,
        10.0,
        False,
    )


def test_shape_rejects_a_movie_without_a_video_stream(tmp_path: Path) -> None:
    movie = tmp_path / "sound-only.mp4"
    REAL_RUN(
        ["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "aevalsrc=0:d=1",
         "-c:a", "aac", str(movie)],
        check=True,
    )  # fmt: skip
    with pytest.raises(ReplayError):
        playable_original.shape("ffprobe", movie)


def test_encoder_prefers_videotoolbox_and_falls_back_to_libx264(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(
        subprocess,
        "run",
        lambda *a, **k: subprocess.CompletedProcess(a, 0, " V....D h264_videotoolbox", ""),
    )
    assert playable_original.encoder("ffmpeg") == ["-c:v", "h264_videotoolbox"]
    monkeypatch.setattr(
        subprocess,
        "run",
        lambda *a, **k: subprocess.CompletedProcess(a, 0, " V....D libx264", ""),
    )
    assert playable_original.encoder("ffmpeg") == [
        "-c:v",
        "libx264",
        "-preset",
        "veryfast",
    ]


def test_replace_keeps_an_already_decodable_movie(tmp_path: Path) -> None:
    movie = movie_at(tmp_path, "h264")
    assert playable_original.replace(movie) == movie
    assert sorted(path.name for path in tmp_path.iterdir()) == [movie.name]


def test_replace_swaps_in_h264_and_keeps_the_vp9_stream(tmp_path: Path) -> None:
    movie = movie_at(tmp_path, "vp9")
    before = playable_original.shape("ffprobe", movie)
    playable_original.replace(movie)
    after = playable_original.shape("ffprobe", movie)
    kept = playable_original.kept_name(movie, "vp9")
    assert after[0] == "h264" and after[3] is True
    assert abs(after[2] - before[2]) <= playable_original.TOLERANCE_SECONDS
    assert playable_original.shape("ffprobe", kept)[0] == "vp9"
    # The audio is copied, so the sound the transcript was timed against is unchanged.
    assert after[2] == before[2]
    # A second run finds it decodable and copies nothing again.
    playable_original.replace(movie)
    assert sorted(path.name for path in tmp_path.iterdir()) == sorted([movie.name, kept.name])


def test_replace_refuses_to_overwrite_a_kept_stream(tmp_path: Path) -> None:
    movie = movie_at(tmp_path, "vp9")
    playable_original.kept_name(movie, "vp9").write_bytes(b"")
    with pytest.raises(ReplayError):
        playable_original.replace(movie)


def test_replace_drops_a_copy_that_does_not_match(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    movie = movie_at(tmp_path, "vp9")
    real = playable_original.shape
    calls: list[Path] = []

    def shape(ffprobe: str, path: Path) -> tuple[str, int, float, bool]:
        result = real(ffprobe, path)
        calls.append(path)
        return (result[0], result[1], result[2] + 5, result[3]) if len(calls) == 2 else result

    monkeypatch.setattr(playable_original, "shape", shape)
    with pytest.raises(ReplayError):
        playable_original.replace(movie)
    assert [path.name for path in tmp_path.iterdir()] == [movie.name]


def test_main_prints_the_playable_movie(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    movie = movie_at(tmp_path, "vp9")
    monkeypatch.setattr("sys.argv", ["playable_original", str(movie)])
    playable_original.main()
    assert capsys.readouterr().out.strip() == str(movie)


def test_main_reports_a_missing_movie(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr("sys.argv", ["playable_original", str(tmp_path / "missing.mp4")])
    with pytest.raises(SystemExit):
        playable_original.main()
