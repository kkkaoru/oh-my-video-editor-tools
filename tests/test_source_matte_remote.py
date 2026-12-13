"""A window's silhouettes read on an offload host: denser, resumable, never re-deleted."""

import json
import re
import subprocess
import sys
from collections.abc import Callable, Sequence
from pathlib import Path

import pytest
from PIL import Image

from replay import source_bust as busted
from replay import source_matte_remote as remote
from replay.core import ReplayError

ALIAS = "host"
WINDOW = (12, 30, 64, 48)
# The host's worker, as this machine can run it: the same options, masks of the window's size
# instead of the model's answers, and the line it prints when it is done.
STAND_IN = """
import argparse
from pathlib import Path
from PIL import Image

parser = argparse.ArgumentParser()
parser.add_argument("--source", type=Path)
parser.add_argument("--window")
parser.add_argument("--rate", type=int)
parser.add_argument("--out", type=Path)
parser.add_argument("--model-dir")
parser.add_argument("--checkpoint")
parser.add_argument("--img-size")
parser.add_argument("--black")
parser.add_argument("--white")
parser.add_argument("--batch")
parser.add_argument("--start", type=int, default=0)
parser.add_argument("--count", type=int, default=0)
parser.add_argument("--ffmpeg")
found = parser.parse_args()
x, y, width, height = (int(part) for part in found.window.split(","))
found.out.mkdir(parents=True, exist_ok=True)
for index in range(found.start, found.start + found.count):
    image = Image.new("L", (width, height), 0)
    image.paste(200, (4, 6, width - 4, height - 2))
    image.save(found.out / f"mask-{index:05d}.png")
print(f"wrote {found.count}")
"""


def host_of(root: Path) -> remote.Host:
    """A host whose workspace is this test's own: its paths are real ones here."""
    workspace = root / "host"
    workspace.mkdir(parents=True, exist_ok=True)
    return remote.Host(
        alias=ALIAS,
        workspace=str(workspace),
        model=str(workspace / "anime-seg"),
        checkpoint=str(workspace / "anime-seg" / "isnetis.ckpt"),
        ffmpeg="/usr/bin/ffmpeg",
        python=sys.executable,
    )


def source_of(root: Path) -> Path:
    source = root / "source.mp4"
    source.write_bytes(b"not really a movie")
    return source


def host_run(arguments: Sequence[str]) -> int:
    """This machine standing in for the host: ssh's line runs in sh, scp's file is copied."""
    command = list(arguments)
    if command[0] == "ssh":
        return subprocess.run(["sh", "-c", command[-1]], check=False).returncode
    if command[0] == "scp":
        origin, target = command[-2], command[-1]
        if target.startswith(f"{ALIAS}:"):
            destination = Path(target.split(":", 1)[1])
            if destination.name == remote.WORKER:
                destination.write_text(STAND_IN, encoding="utf-8")
                return 0
            return subprocess.run(["cp", origin, str(destination)], check=False).returncode
        return subprocess.run(["cp", origin.split(":", 1)[1], target], check=False).returncode
    return subprocess.run(command, check=False).returncode


class Fake:
    """The host's commands, recorded, with an optional fault on the worker's own line."""

    def __init__(self, fault: Callable[[str], int] | None = None) -> None:
        self.commands: list[list[str]] = []
        self.fault = fault

    def __call__(self, arguments: Sequence[str]) -> int:
        command = list(arguments)
        self.commands.append(command)
        if self.fault is not None and command[0] == "ssh" and remote.WORKER in command[-1]:
            return self.fault(command[-1])
        return host_run(command)


def workers(run: Fake) -> list[str]:
    """The host lines that ran the worker."""
    return [line[-1] for line in run.commands if line[0] == "ssh" and remote.WORKER in line[-1]]


def quoted_option(line: str, name: str) -> str:
    """The value one double-quoted option of a host line carries."""
    found = re.search(rf'{name} "([^"]+)"', line)
    assert found is not None
    return found.group(1)


def test_a_fresh_read_asks_the_host_for_the_whole_sequence(tmp_path: Path) -> None:
    host, source = host_of(tmp_path), source_of(tmp_path)
    directory = tmp_path / "bust"
    run = Fake()
    found = remote.read(host, source, directory, WINDOW, seconds=2.0, run=run)
    assert found.rate == 15
    assert found.directory == directory / "masks"
    assert found.bounds == (4, 6, 56, 40)
    made = sorted(found.directory.glob("mask-*.png"))
    assert len(made) == 30
    assert made[0].name == "mask-00000.png"
    assert made[-1].name == "mask-00029.png"
    assert json.loads((directory / remote.MASKS_RECORD).read_text(encoding="utf-8")) == {
        "window": [12, 30, 64, 48],
        "rate": 15,
        "sourceSize": source.stat().st_size,
        "seconds": 2.0,
        "count": 30,
        "bounds": [4, 6, 56, 40],
    }
    assert json.loads((found.directory / remote.MASKS_BOUNDS).read_text(encoding="utf-8")) == {
        "width": 64,
        "height": 48,
        "bounds": [4, 6, 56, 40],
    }
    assert len(workers(run)) == 1
    line = workers(run)[0]
    assert "--window 12,30,64,48" in line
    assert "--rate 15" in line
    assert "--start 0" in line
    assert "--count 30" in line
    assert "--img-size 1024" in line
    assert "--batch 8" in line
    assert "--black 0.35" in line
    assert "--white 0.65" in line
    # The model sees the whole frame; the window is only where its answer is kept.
    assert "--context" not in line
    sent = [line[-2] for line in run.commands if line[0] == "scp" and line[-1].startswith("host:")]
    assert str(source) in sent


def test_a_resumed_read_asks_only_for_the_missing_range(tmp_path: Path) -> None:
    host, source = host_of(tmp_path), source_of(tmp_path)
    directory = tmp_path / "bust"
    masks = directory / "masks"
    masks.mkdir(parents=True)
    already = Image.new("L", (WINDOW[2], WINDOW[3]), 0)
    already.save(masks / remote.mask_name(0))
    for index in range(1, 5):
        already.save(masks / remote.mask_name(index))
    (Path(host.workspace) / f"source-{source.stat().st_size}.mp4").write_bytes(b"already here")
    before = (masks / remote.mask_name(0)).read_bytes()
    run = Fake()
    found = remote.read(host, source, directory, WINDOW, seconds=2.0, run=run)
    assert len(workers(run)) == 1
    line = workers(run)[0]
    assert "--start 5" in line
    assert "--count 25" in line
    # The source the host already holds is not sent again.
    assert [line for line in run.commands if line[0] == "scp" and str(source) in line[-2]] == []
    assert len(sorted(found.directory.glob("mask-*.png"))) == 30
    # A mask that was already there is never replaced.
    assert (masks / remote.mask_name(0)).read_bytes() == before


def test_the_receipt_is_the_shape_masks_for_reads(tmp_path: Path) -> None:
    host, source = host_of(tmp_path), source_of(tmp_path)
    directory = tmp_path / "bust"
    found = remote.read(host, source, directory, WINDOW, seconds=2.0, run=Fake())
    again = busted.masks_for(source, directory, WINDOW, matte="true")
    assert again == busted.Masks(directory / "masks", found.bounds, 15, count=30)
    assert again.rate == 15
    # The names are the copy's own: a receipt masks_for cannot read is a receipt for nothing.
    assert remote.MASKS == busted.MASKS
    assert remote.MASKS_RECORD == busted.MASKS_RECORD
    assert remote.MASKS_BOUNDS == busted.MASKS_BOUNDS


def test_a_run_that_fails_is_reported_with_its_masks_kept(tmp_path: Path) -> None:
    host, source = host_of(tmp_path), source_of(tmp_path)
    directory = tmp_path / "bust"
    masks = directory / "masks"
    masks.mkdir(parents=True)
    for index in range(3):
        Image.new("L", (WINDOW[2], WINDOW[3]), 0).save(masks / remote.mask_name(index))
    with pytest.raises(ReplayError, match="stopped with 3"):
        remote.read(host, source, directory, WINDOW, seconds=2.0, run=Fake(lambda line: 3))
    assert len(sorted(masks.glob("mask-*.png"))) == 3


def test_a_run_that_stops_short_is_refused(tmp_path: Path) -> None:
    def shorter(line: str) -> int:
        found = re.search(r"--count (\d+)", line)
        assert found is not None
        fewer = line.replace(found.group(0), f"--count {int(found.group(1)) - 2}")
        return subprocess.run(["sh", "-c", fewer], check=False).returncode

    host, source = host_of(tmp_path), source_of(tmp_path)
    with pytest.raises(ReplayError, match="are not beside the copy"):
        remote.read(host, source, tmp_path / "bust", WINDOW, seconds=2.0, run=Fake(shorter))


def test_a_run_that_does_not_say_how_many_masks_it_wrote_is_refused(tmp_path: Path) -> None:
    def silent(line: str) -> int:
        code = subprocess.run(["sh", "-c", line], check=False).returncode
        (Path(quoted_option(line, "--out")) / remote.WROTE).unlink()
        return code

    host, source = host_of(tmp_path), source_of(tmp_path)
    with pytest.raises(ReplayError, match="did not say how many"):
        remote.read(host, source, tmp_path / "bust", WINDOW, seconds=2.0, run=Fake(silent))


def test_the_last_silhouette_is_held_for_the_fraction_of_a_frame(tmp_path: Path) -> None:
    """Fifteen a second does not divide two seconds exactly, and the copy would lose a frame."""

    def one_short(line: str) -> int:
        found = re.search(r"--count (\d+)", line)
        assert found is not None
        fewer = line.replace(found.group(0), f"--count {int(found.group(1)) - 1}")
        return subprocess.run(["sh", "-c", fewer], check=False).returncode

    host, source = host_of(tmp_path), source_of(tmp_path)
    directory = tmp_path / "bust"
    found = remote.read(host, source, directory, WINDOW, seconds=2.0, run=Fake(one_short))
    assert len(sorted(found.directory.glob("mask-*.png"))) == 30
    held = found.directory / remote.mask_name(29)
    before = found.directory / remote.mask_name(28)
    assert held.read_bytes() == before.read_bytes()
    assert json.loads((directory / remote.MASKS_RECORD).read_text(encoding="utf-8"))["count"] == 30


def test_masks_for_reads_a_remote_matte_at_fifteen(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    host, source = host_of(tmp_path), source_of(tmp_path)
    directory = tmp_path / "bust"
    run = Fake()
    real = remote.read

    def with_run(
        host: remote.Host,
        source: Path,
        directory: Path,
        window: tuple[int, int, int, int],
        *,
        seconds: float,
        rate: int = remote.RATE,
    ) -> remote.Matte:
        return real(host, source, directory, window, seconds=seconds, rate=rate, run=run)

    monkeypatch.setattr(remote, "read", with_run)
    # The source is a stand-in, so its duration is the one this read is told.
    monkeypatch.setattr(busted, "seconds_of", lambda source, ffprobe: 2.0)
    found = busted.masks_for(source, directory, WINDOW, matte="true", remote=host)
    assert found.rate == 15
    assert found.bounds == (4, 6, 56, 40)
    assert found.directory == directory / "masks"
    assert json.loads((directory / busted.MASKS_RECORD).read_text(encoding="utf-8"))["rate"] == 15
    # The sequence it left is reused: the host is not asked twice.
    assert busted.masks_for(source, directory, WINDOW, matte="true", remote=host) == found
    assert len(workers(run)) == 1


def test_a_source_that_is_not_there_is_refused(tmp_path: Path) -> None:
    host = host_of(tmp_path)
    with pytest.raises(ReplayError, match="is not there"):
        remote.read(host, tmp_path / "missing.mp4", tmp_path / "bust", WINDOW, seconds=2.0,
                    run=Fake())  # fmt: skip


def test_a_window_too_small_for_the_host_is_refused(tmp_path: Path) -> None:
    host, source = host_of(tmp_path), source_of(tmp_path)
    with pytest.raises(ReplayError, match="too small"):
        remote.read(host, source, tmp_path / "bust", (0, 0, 4, 4), seconds=2.0, run=Fake())


def test_masks_read_for_another_window_are_not_mixed(tmp_path: Path) -> None:
    host, source = host_of(tmp_path), source_of(tmp_path)
    directory = tmp_path / "bust"
    directory.mkdir()
    (directory / remote.MASKS_RECORD).write_text(
        json.dumps(
            {
                "window": [0, 0, 64, 48],
                "rate": 15,
                "sourceSize": source.stat().st_size,
                "seconds": 2.0,
                "count": 30,
                "bounds": [0, 0, 64, 48],
            }
        ),
        encoding="utf-8",
    )
    with pytest.raises(ReplayError, match="Move them aside"):
        remote.read(host, source, directory, WINDOW, seconds=2.0, run=Fake())


def test_a_source_the_host_will_not_take_is_refused(tmp_path: Path) -> None:
    host, source = host_of(tmp_path), source_of(tmp_path)

    def refusing(arguments: Sequence[str]) -> int:
        return 1 if list(arguments)[0] == "scp" else host_run(arguments)

    with pytest.raises(ReplayError, match="failed with 1"):
        remote.read(host, source, tmp_path / "bust", WINDOW, seconds=2.0, run=refusing)


def test_a_file_that_is_not_there_cannot_be_sent(tmp_path: Path) -> None:
    host = host_of(tmp_path)
    with pytest.raises(ReplayError, match="is not there to send"):
        remote.copied(host, tmp_path / "missing.mp4", "remote.mp4", run=lambda arguments: 0)


def test_a_host_that_says_nothing_readable_says_nothing(tmp_path: Path) -> None:
    wrote = tmp_path / "wrote.txt"
    wrote.write_text("frame 5\n", encoding="utf-8")
    assert remote.wrote_of(wrote) is None
    assert remote.wrote_of(tmp_path / "missing.txt") is None


def test_a_rate_or_a_source_that_cannot_make_a_sequence_is_refused() -> None:
    with pytest.raises(ReplayError, match="at least one a second"):
        remote.masks_needed(2.0, 0)
    with pytest.raises(ReplayError, match="too short"):
        remote.masks_needed(0.01, 15)


def test_a_sequence_that_is_short_is_refused(tmp_path: Path) -> None:
    masks = tmp_path / "masks"
    masks.mkdir()
    with pytest.raises(ReplayError, match="masks short of"):
        remote.required(masks, 3)


def test_masks_that_show_no_character_are_refused(tmp_path: Path) -> None:
    masks = tmp_path / "masks"
    masks.mkdir()
    for index in range(2):
        Image.new("L", (WINDOW[2], WINDOW[3]), 0).save(masks / remote.mask_name(index))
    with pytest.raises(ReplayError, match="no character"):
        remote.silhouette_box(masks, 2, WINDOW)


def test_the_fetched_masks_never_replace_the_ones_already_there(tmp_path: Path) -> None:
    scratch = tmp_path / "fetch"
    masks = tmp_path / "masks"
    scratch.mkdir()
    masks.mkdir()
    (scratch / "mask-00003.png").write_bytes(b"fetched")
    (scratch / "mask-00004.png").write_bytes(b"fetched")
    (scratch / "mask-1.png").write_bytes(b"odd")
    (masks / "mask-00003.png").write_bytes(b"already here")
    remote.kept(scratch, masks)
    assert (masks / "mask-00003.png").read_bytes() == b"already here"
    assert (masks / "mask-00004.png").read_bytes() == b"fetched"
    assert not (masks / "mask-1.png").exists()


def test_the_default_runner_reports_the_exit_status() -> None:
    assert remote.command(["true"]) == 0
    assert remote.command(["false"]) == 1


def test_a_value_holding_a_quote_cannot_be_passed_to_the_host() -> None:
    with pytest.raises(ReplayError, match="double quote"):
        remote.quoted('a"b')


def test_a_windows_host_gets_a_cmd_line() -> None:
    host = remote.Host(
        alias="my-win",
        workspace=r"C:\Users\ockac\replay-offload",
        model=r"C:\Users\ockac\replay-offload\jobs\anime-seg",
        checkpoint=r"C:\Users\ockac\replay-offload\jobs\anime-seg\isnetis.ckpt",
        ffmpeg=r"C:\Users\ockac\replay-offload\bin\ffmpeg.exe",
        python="python",
        windows=True,
    )
    line = remote.worker_line(host, r"C:\w\source-9.mp4", r"C:\w\matte\out", WINDOW, 15, (0, 30))
    assert line.startswith('cd /d "C:\\Users\\ockac\\replay-offload" && ')
    assert 'if not exist "C:\\w\\matte\\out" mkdir "C:\\w\\matte\\out"' in line
    assert f' > "C:\\w\\matte\\out\\{remote.WROTE}" 2>&1' in line
    assert remote.at(host, host.workspace, "matte") == "C:\\Users\\ockac\\replay-offload\\matte"
    asked: list[list[str]] = []

    def run(arguments: Sequence[str]) -> int:
        asked.append(list(arguments))
        return 1

    assert remote.present(host, r"C:\w\source-9.mp4", run=run) is False
    assert asked[0][-1] == 'if exist "C:\\w\\source-9.mp4" (exit 0) else (exit 1)'
