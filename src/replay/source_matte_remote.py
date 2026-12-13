"""A window's silhouettes read on another machine, denser than this Mac's model service.

The bust copy (``replay.source_bust``) cuts the character out of the game's picture with one mask
per sampled instant. Apple Vision's ``foreground-matte`` reads five a second on this Mac, which is
as dense as the silhouette's own motion needs; anime-segmentation on an offload host reads fifteen
a second, and both the density and the model's quality are why a recording's copy is cut from that
sequence instead (user, 2026-12-06).

The window read here is the one the copy itself measures: ``source_bust.headroom`` raises the
intake's ``inset`` by the room above her face, because hair, ears and a ribbon cross the window's
top edge and a mask that stopped at it would cut them flat. The intake's ``inset`` is *not* the
reading window, and a set read for it does not cover the alpha the copy merges.

The host runs ``scripts/matte_remote_worker.py`` over ssh (``my-win``, ``colab-replay``). The
worker decodes the source, asks the model about the *whole frame* — asked about the bust window
alone it answers her pale backdrop as foreground — and keeps only the window's part of each
answer, at the input levels 0.35/0.65 that drop that backdrop.

A read is resumable. The masks already beside the copy say which indices are present, so only the
missing contiguous ranges are asked for (one ``--start``/``--count`` run each); every range comes
back as a tar over scp and is unpacked into ``masks/``. Nothing already there is deleted, and the
receipt ``masks.json`` is written last, in exactly the shape ``source_bust.masks_for`` reads, with
the rate it names so the copy is cut at fifteen a second rather than five.

Every command — ssh, scp, tar — goes through one callable, so a test drives the whole flow without
a host.
"""

import json
import re
import shutil
import subprocess
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from pathlib import Path

from replay.core import ReplayError
from replay.recordings import record

Run = Callable[[Sequence[str]], int]

# Masks per second of source: three times the model service's own five. The copy is cut at this
# rate, so a sequence read here is never played as if it were the local matte's.
RATE = 15
# The model's square input, and the two input levels that drop her pale backdrop: below 0.35 is
# background, above 0.65 is her. A plain gain around half thins her hair, which a cut cannot undo.
IMG_SIZE = 1024
BLACK = 0.35
WHITE = 0.65
# Frames the model carries at once: enough to keep the host's GPU busy, and bounded memory.
BATCH = 8
# The mask level at or above which a pixel is her silhouette, not the ramp's soft edge.
MASK_LEVEL = 128
MASKS = "masks"
MASKS_BOUNDS = "masks-bounds.json"
MASKS_RECORD = "masks.json"
WORKER = "matte_remote_worker.py"
WROTE = "wrote.txt"
FETCH = "masks-fetch"
# An ssh that cannot connect, or would ask a question, fails at once rather than at a prompt.
CONNECT = ("-o", "BatchMode=yes", "-o", "ConnectTimeout=20")
WORKER_FILE = Path(__file__).resolve().parents[2] / "scripts" / WORKER
MASK_NAME = re.compile(r"mask-(\d{5})\.png")
WROTE_LINE = re.compile(r"wrote (\d+)")


@dataclass(frozen=True, slots=True)
class Host:
    """A machine that reads a window's silhouettes with anime-segmentation at ``RATE``.

    ``workspace`` is the directory the job runs in (``/content`` on Colab,
    ``C:\\Users\\<user>\\replay-offload`` on my-win): the source and the worker are copied into it,
    and the masks are written under ``workspace/matte``. ``model`` and ``checkpoint`` are the
    anime-seg checkout and its pinned ``isnetis.ckpt``, both already on the host.
    """

    alias: str  # ssh destination, e.g. "my-win" or "colab-replay"
    workspace: str  # the directory the job runs in, written as the host's platform writes it
    model: str  # the anime-seg checkout on the host
    checkpoint: str  # its isnetis.ckpt
    ffmpeg: str  # the host's ffmpeg
    batch: int = BATCH  # frames the model carries at once
    python: str = "python3"  # the host's interpreter
    windows: bool = False  # a cmd.exe host rather than a POSIX one


@dataclass(frozen=True, slots=True)
class Matte:
    """The window's masks read on a host, and the box her silhouette fills in that window."""

    directory: Path
    bounds: tuple[int, int, int, int]  # x, y, width, height in window pixels
    rate: int = RATE
    count: int | None = None  # the masks this read covers, as its receipt names them


def command(arguments: Sequence[str]) -> int:
    """Run one command (ssh, scp or tar) and return its exit status.

    Nothing is captured: an ssh that cannot reach the host, or the worker's own progress, belongs
    on the terminal. What proves a range is the masks that come back and the count they carry.
    """
    return subprocess.run(list(arguments), stdin=subprocess.DEVNULL, check=False).returncode


def read(
    host: Host,
    source: Path,
    directory: Path,
    window: tuple[int, int, int, int],
    *,
    seconds: float,
    rate: int = RATE,
    run: Run = command,
) -> Matte:
    """The window's masks for the whole source, read on ``host``, left in ``directory/masks``.

    ``window`` is the window the copy itself measures — ``source_bust.headroom``'s raise of the
    intake's ``inset`` — because the masks are merged as that window's alpha. ``seconds`` is the
    source's duration, which the caller has already measured with its own ffprobe; the count and
    the receipt follow from it and ``rate``.

    A read resumes: masks already beside the copy are kept, and only the missing contiguous ranges
    are asked for. The union and the receipt are written last, so an interrupted read leaves the
    masks it made and nothing that claims the sequence is complete.
    """
    if not source.is_file():
        raise ReplayError(f"The source {source} is not there to read a matte from")
    if window[2] < 8 or window[3] < 8:
        raise ReplayError(f"The matte window {window} is too small to read a silhouette from")
    needed = masks_needed(seconds, rate)
    masks = directory / MASKS
    masks.mkdir(mode=0o700, parents=True, exist_ok=True)
    # A sequence read for another window is not this one: the copy would merge another window's
    # alpha, and an hour of a host's work is not a cache to drop on the way past. It is named, and
    # the copy stops rather than mixing the two.
    receipt = directory / MASKS_RECORD
    if receipt.is_file():
        held = record(json.loads(receipt.read_text(encoding="utf-8")))
        if (
            held.get("window") != list(window)
            or held.get("rate") != rate
            or held.get("sourceSize") != source.stat().st_size
        ):
            raise ReplayError(
                f"The masks in {masks} were read {held.get('rate')} times a second for"
                f" {held.get('window')}; this read is {rate} for {list(window)}. Move them aside"
                " or read them again: they are not deleted here"
            )
    spans = missing_ranges(masks, needed)
    if spans:
        copied_source = at(host, host.workspace, f"source-{source.stat().st_size}{source.suffix}")
        if not present(host, copied_source, run=run):
            copied(host, source, copied_source, run=run)
        copied(host, WORKER_FILE, at(host, host.workspace, WORKER), run=run)
        for span in spans:
            read_range(
                host,
                source=copied_source,
                masks=masks,
                window=window,
                rate=rate,
                span=span,
                needed=needed,
                run=run,
            )
    hold_last(masks, needed)
    required(masks, needed)
    box = silhouette_box(masks, needed, window)
    (masks / MASKS_BOUNDS).write_text(
        json.dumps({"width": window[2], "height": window[3], "bounds": list(box)}),
        encoding="utf-8",
    )
    (directory / MASKS_RECORD).write_text(
        json.dumps(
            {
                "window": list(window),
                "rate": rate,
                "sourceSize": source.stat().st_size,
                "seconds": seconds,
                "count": needed,
                "bounds": list(box),
            },
            indent=1,
        )
        + "\n",
        encoding="utf-8",
    )
    return Matte(masks, box, rate, needed)


def masks_needed(seconds: float, rate: int) -> int:
    """How many masks cover ``seconds`` at ``rate``: the count the copy's receipt must name."""
    if rate < 1:
        raise ReplayError(f"The matte rate must be at least one a second; got {rate}")
    needed = round(seconds * rate)
    if needed < 1:
        raise ReplayError("The source is too short to read a silhouette from")
    return needed


def mask_name(index: int) -> str:
    """One mask's name, as the copy's own ffmpeg input reads the sequence."""
    return f"mask-{index:05d}.png"


def missing_ranges(masks: Path, needed: int) -> list[tuple[int, int]]:
    """The stretches of the sequence the copy does not have yet, as (start, count)."""
    spans: list[tuple[int, int]] = []
    for index in range(needed):
        if (masks / mask_name(index)).is_file():
            continue
        if spans and spans[-1][0] + spans[-1][1] == index:
            start, count = spans[-1]
            spans[-1] = (start, count + 1)
        else:
            spans.append((index, 1))
    return spans


def hold_last(masks: Path, needed: int) -> None:
    """Hold the last silhouette for the fraction of a frame the rate leaves uncovered.

    ``RATE`` does not divide a duration exactly, so the host's own sample count can end one mask
    before the picture, and the copy's frame gate then throws its last frame away (found
    2026-12-06). The last mask is repeated — the same picture the cut-out would have drawn — as
    ``source_bust.extended`` holds the last mask of the local matte.
    """
    last = masks / mask_name(needed - 1)
    before = masks / mask_name(needed - 2)
    if needed < 2 or last.is_file() or not before.is_file():
        return
    last.write_bytes(before.read_bytes())


def required(masks: Path, needed: int) -> None:
    """Refuse a sequence that is short: a prefix would hold her still for the rest of the copy."""
    missing = [index for index in range(needed) if not (masks / mask_name(index)).is_file()]
    if missing:
        raise ReplayError(
            f"The matte sequence is {len(missing)} masks short of {needed}: the masks already"
            " beside the copy are kept, and the next read resumes from them"
        )


def opaque(value: int) -> int:
    """One mask level as one bit: her silhouette is the bright side of the model's ramp."""
    return 255 if value >= MASK_LEVEL else 0


def silhouette_box(
    masks: Path, needed: int, window: tuple[int, int, int, int]
) -> tuple[int, int, int, int]:
    """Where her silhouette is over the whole sequence, inside the reading window.

    The host's worker reports no union (the native ``foreground-matte`` does), so it is measured
    from the masks: the panel is framed by her own box, and framing it by the window's margin
    would leave her small in the middle of the canvas. Every mask is read — a stride would frame
    her tighter than she moves and clip her at the panel's edge.
    """
    from PIL import Image  # the editing extra's Pillow; importing this module must not need it

    left, top = window[2], window[3]
    right = bottom = 0
    for index in range(needed):
        with Image.open(masks / mask_name(index)) as image:
            box = image.convert("L").point(opaque).getbbox()
        if box is None:
            continue
        left, top = min(left, box[0]), min(top, box[1])
        right, bottom = max(right, box[2]), max(bottom, box[3])
    if right - left < 2 or bottom - top < 2:
        raise ReplayError("The matte host's masks show no character to frame")
    return (left, top, right - left, bottom - top)


def at(host: Host, *parts: str) -> str:
    """A path on the host, joined the way its platform writes one."""
    separator = "\\" if host.windows else "/"
    return separator.join(part.rstrip("/\\") for part in parts)


def quoted(value: str) -> str:
    """``value`` as the host's shell takes it, double-quoted so a space survives the ssh hop."""
    if '"' in value:
        raise ReplayError(f"{value!r} cannot be passed to a matte host: it holds a double quote")
    return f'"{value}"'


def job_of(host: Host, window: tuple[int, int, int, int], rate: int) -> str:
    """The host's directory for this window's masks: another window never shares it."""
    x, y, width, height = window
    return at(host, host.workspace, "matte", f"{x}-{y}-{width}x{height}-r{rate}")


def present(host: Host, remote: str, *, run: Run) -> bool:
    """Whether ``remote`` is already on the host: a source that is there is not sent again.

    A copied source's name carries its size, so a file of that name is that source unless it was
    re-encoded to exactly the same length; the receipt's ``sourceSize`` is the same claim.
    """
    line = (
        f"if exist {quoted(remote)} (exit 0) else (exit 1)"
        if host.windows
        else f"test -f {quoted(remote)}"
    )
    return run(["ssh", *CONNECT, host.alias, line]) == 0


def copied(host: Host, local: Path, remote: str, *, run: Run) -> None:
    """Send one file to the host over scp; a host that takes it is a host that answered."""
    if not local.is_file():
        raise ReplayError(f"{local} is not there to send to {host.alias}")
    code = run(["scp", *CONNECT, str(local), f"{host.alias}:{remote}"])
    if code != 0:
        raise ReplayError(f"Copying {local.name} to {host.alias} failed with {code}")


def worker_line(
    host: Host,
    source: str,
    out: str,
    window: tuple[int, int, int, int],
    rate: int,
    span: tuple[int, int],
) -> str:
    """The host's command: the worker over the source's whole frame, into ``out``.

    ``--context`` is left at its default, the whole frame: asked about the bust window alone the
    model answers her pale backdrop as foreground, so the window is only where its answer is kept.
    The worker's own line goes to a file, because the count it claims has to come back with the
    masks: what proves a range is both.
    """
    start, count = span
    x, y, width, height = window
    arguments = [
        quoted(host.python), WORKER, "--source", quoted(source),
        "--window", f"{x},{y},{width},{height}", "--rate", str(rate), "--out", quoted(out),
        "--model-dir", quoted(host.model), "--checkpoint", quoted(host.checkpoint),
        "--img-size", str(IMG_SIZE), "--black", str(BLACK), "--white", str(WHITE),
        "--batch", str(max(1, host.batch)), "--start", str(start), "--count", str(count),
        "--ffmpeg", quoted(host.ffmpeg),
    ]  # fmt: skip
    made = (
        f"if not exist {quoted(out)} mkdir {quoted(out)}"
        if host.windows
        else f"mkdir -p {quoted(out)}"
    )
    change = "cd /d" if host.windows else "cd"
    return (
        f"{change} {quoted(host.workspace)} && {made} && "
        + " ".join(arguments)
        + f" > {quoted(at(host, out, WROTE))} 2>&1"
    )


def read_range(
    host: Host,
    *,
    source: str,
    masks: Path,
    window: tuple[int, int, int, int],
    rate: int,
    span: tuple[int, int],
    needed: int,
    run: Run,
) -> None:
    """One ``--start``/``--count`` run on the host, its masks fetched back beside the copy."""
    start, count = span
    out = at(host, job_of(host, window, rate), f"{start:05d}-{count:05d}")
    code = run(["ssh", *CONNECT, host.alias, worker_line(host, source, out, window, rate, span)])
    if code != 0:
        raise ReplayError(
            f"The matte host {host.alias} stopped with {code} reading masks {start} to"
            f" {start + count - 1}; the masks it wrote are kept"
        )
    archive = f"{out}.tar"
    code = run(["ssh", *CONNECT, host.alias, f"tar -cf {quoted(archive)} -C {quoted(out)} ."])
    if code != 0:
        raise ReplayError(
            f"The matte host {host.alias} could not pack masks {start} to {start + count - 1}:"
            f" tar exited {code}"
        )
    directory = masks.parent
    fetched = directory / f"{FETCH}-{start:05d}.tar"
    code = run(["scp", *CONNECT, f"{host.alias}:{archive}", str(fetched)])
    if code != 0:
        raise ReplayError(
            f"Fetching masks {start} to {start + count - 1} from {host.alias} failed with {code}"
        )
    scratch = directory / f"{FETCH}-{start:05d}"
    scratch.mkdir(mode=0o700, parents=True, exist_ok=True)
    code = run(["tar", "-xf", str(fetched), "-C", str(scratch)])
    if code != 0:
        raise ReplayError(f"The masks fetched from {host.alias} could not be unpacked: tar {code}")
    wrote = wrote_of(scratch / WROTE)
    kept(scratch, masks)
    shutil.rmtree(scratch)
    fetched.unlink()
    if wrote is None:
        raise ReplayError(
            f"The matte host {host.alias} did not say how many masks it wrote for {start} to"
            f" {start + count - 1}"
        )
    missing = [
        index for index in range(start, start + count) if not (masks / mask_name(index)).is_file()
    ]
    # The sequence may end one mask before the picture, and ``hold_last`` fills that one; anything
    # else is a run that stopped short, and a prefix would hold her still for the rest of the copy.
    if missing and not (start + count == needed and missing == [needed - 1]):
        raise ReplayError(
            f"The matte host wrote {wrote} masks for {start} to {start + count - 1}, but"
            f" {len(missing)} of them are not beside the copy"
        )


def wrote_of(path: Path) -> int | None:
    """How many masks the worker said it wrote, or None when it did not say."""
    if not path.is_file():
        return None
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        found = WROTE_LINE.fullmatch(line.strip())
        if found is not None:
            return int(found.group(1))
    return None


def index_of(path: Path) -> int | None:
    """The sequence index a mask's name carries, or None for any other file."""
    found = MASK_NAME.fullmatch(path.name)
    return None if found is None else int(found.group(1))


def kept(scratch: Path, masks: Path) -> None:
    """Move the fetched masks beside the copy, leaving every mask already there alone."""
    for path in sorted(scratch.glob("mask-*.png")):
        index = index_of(path)
        if index is None:
            continue
        target = masks / mask_name(index)
        if not target.is_file():
            path.replace(target)
