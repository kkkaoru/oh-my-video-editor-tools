"""A written movie's picture again, upscaled by AI to 1080p or 720p.

The Viewer's export writes the ranges it was asked for; this rebuilds that movie's frames through
``replay.face_columns_sr`` (Real-ESRGAN x4 on the Neural Engine and the GPU) and keeps the chosen
short edge, with the movie's own audio copied, so the export stays at the target resolution
instead of being stretched to it (user, 2026-11-22). Parts are made here and on the backends
``replay.remote_orchestra`` finds ready (my-win's Radeon, a Colab runtime), so every machine
shares the range.

    python -m replay.export_upscale build CONFIG.json
    python -m replay.export_upscale verify RECEIPT.json
    python -m replay.export_upscale status FOLDER

    {"version": 1, "input": IN.mp4, "output": OUT.mp4, "shortEdge": 1080, "parts": 300}

``parts`` is the frames of one SR run (each process pays its program's load); ``shortEdge`` is
1080 or 720; ``ranges`` splits the movie into the clip ranges the export was made from, so one
range's frames are made on one backend; ``backends`` is the machine order to prefer. The receipt
beside the output names each part's backend and the written movie's own size, so ``verify`` proves
the upscale ran rather than passed the input through.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import subprocess
import sys
import threading
import time
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass
from fractions import Fraction
from pathlib import Path

import numpy as np

from replay import face_columns_remote as remote
from replay import gpu_lease, remote_orchestra, worker_budget
from replay.core import ReplayError, write_private_text
from replay.recordings import record

VERSION = 1
KEYS = frozenset(
    {"version", "input", "output", "shortEdge", "parts", "backends", "ranges", "parentPid"}
)
OPTIONAL = frozenset({"backends", "ranges", "parentPid"})
TARGETS = (2160, 1080, 720)
# The edge the pass renders at: above every delivered source, so a 1080 movie is really upscaled
# (a target at or below the source was written as it was, adding no detail).
RENDER_EDGE = 2160
# A movie already larger than the target is written as it is: upscaling it would only grow it.
ALREADY_AT_TARGET = "the movie is already at the target size"
SCALE = 4  # Real-ESRGAN realesr-animevideov3's factor
SR_PYTHON = Path("edits/.venv-face-sr/bin/python")
SR_MODEL = Path("edits/models/realesr-animevideov3/realesr-animevideov3.pth")
LEASE_STEP = "export-upscale"
LOCAL = "mac"
# The source columns both windows hold, so each side of the seam has real context: the model's
# columns are then joined across the same ramp the face-columns clip uses (user, 2026-12-15).
COLUMN_OVERLAP = 64
# A job nobody has written to for this long is not progressing, and ``status`` says so.
STALL_SECONDS = 900
# The build's progress beside its output: stage, part and frame, so the Viewer's bar names the
# step and the work left (user, 2026-12-16).
PROGRESS_SUFFIX = ".upscale-progress.json"
PROGRESS_EVERY = 0.5
PARENT_POLL_SECONDS = 5
# A claim older than this is a host that died: its part is offered again instead of never made.
CLAIM_STALE_SECONDS = 900
# libx264 is the one encoder this Mac, a Windows host and a Colab runtime all run, so every
# part joins the next without re-encoding (user, 2026-11-22).
ENCODER = [
    "-c:v", "libx264", "-preset", "veryfast", "-crf", "18", "-level", "5.2",
    "-tag:v", "avc1", "-pix_fmt", "yuv420p",
]  # fmt: skip
STREAM = {"codec_name": "h264", "pix_fmt": "yuv420p"}
# Sharpness equalisation: a clip range whose content is softer than the movie's own median (a soft
# source shot, a cut into a blurrier one) comes out of the super-resolution pass softer than its
# neighbours, so the delivered picture changes sharpness from one range to the next (user,
# 2026-12-16). Each part's own sharpness is measured and the soft ones are sharpened back up to the
# movie's median, so the gain comes from the measurement instead of a per-movie setting.
SHARP_WIDTH = 360
SHARP_SAMPLES = 5
SHARP_TOLERANCE = 0.92
SHARP_GAIN = 0.1
SHARP_MAX_AMOUNT = 5.0
SHARP_PASSES = 3
SHARP_STEP = 0.3
SHARP_RADIUS = 5
SHARP_MAX_RADIUS = 13


def encoder_args(threads: int | None = None) -> list[str]:
    """The encoder, on ``threads`` of the machine (``None`` keeps ffmpeg's own count).

    A host's own count is what its load leaves (``worker_budget.plan``); a remote part keeps
    ffmpeg's default, because this machine's free cores say nothing about that host's.
    """
    return list(ENCODER) if threads is None else [*ENCODER, "-threads", str(threads)]


@dataclass(frozen=True)
class Movie:
    """A movie's own frame: its size, its frames and its rate."""

    path: Path
    width: int
    height: int
    frames: int
    rate: Fraction


@dataclass(frozen=True)
class Part:
    """One SR run's frames: its job, its movie and the marker a host claimed it with."""

    index: int
    first: int
    frames: int
    job: Path
    movie: Path
    claim: Path


def number(value: object, name: str) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
        raise ReplayError(f"{name} is a whole number above zero")
    return value


def probed(stream: Mapping[str, object], path: Path) -> Movie:
    """The frame a probe read, refusing a movie without one."""
    rate_text = str(stream.get("r_frame_rate", "0/1"))
    try:
        rate = Fraction(rate_text)
    except (ValueError, ZeroDivisionError):
        raise ReplayError(f"The movie's rate is not a fraction: {rate_text}") from None
    width = number(stream.get("width"), "The movie's width")
    height = number(stream.get("height"), "The movie's height")
    frames = stream.get("nb_frames")
    if isinstance(frames, str) and frames.isdigit():
        count = int(frames)
    else:
        seconds = float(str(stream.get("duration", "0")))
        count = round(seconds * float(rate))
    return Movie(path, width, height, number(count, "The movie's frames"), rate)


def probe(path: Path, *, ffprobe: str = "ffprobe") -> Movie:
    """``path``'s own frame, read by ``ffprobe``."""
    run = subprocess.run(
        [ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries",
         "stream=width,height,nb_frames,r_frame_rate,duration", "-of", "json", str(path)],
        capture_output=True, text=True, check=False,
    )  # fmt: skip
    if run.returncode:
        raise ReplayError(f"{path.name} cannot be read: {run.stderr.strip()}")
    streams = record(json.loads(run.stdout)).get("streams")
    if not isinstance(streams, list) or not streams:
        raise ReplayError(f"{path.name} holds no picture")
    return probed(record(streams[0]), path)


def even(value: int) -> int:
    return value if value % 2 == 0 else value + 1


def target_size(movie: Movie, short_edge: int) -> tuple[int, int]:
    """The size ``movie`` is written at: its own frame, its short edge ``short_edge``."""
    if short_edge not in TARGETS:
        raise ReplayError(f"shortEdge is one of {', '.join(str(t) for t in TARGETS)}")
    if movie.width <= movie.height:
        return even(short_edge), even(round(short_edge * movie.height / movie.width))
    return even(round(short_edge * movie.width / movie.height)), even(short_edge)


def parts_of(folder: Path, frames: int, size: int,
             ranges: Sequence[int] = ()) -> list[Part]:  # fmt: skip
    """One part per SR run: ``ranges`` when they add up to ``frames`` (a part per clip range,
    so each range's frames are made on one backend), equal ``size``-frame parts otherwise."""
    counts = [max(1, count) for count in ranges] if sum(ranges) == frames else []
    if not counts:
        counts = [min(size, frames - first) for first in range(0, frames, size)]
    parts: list[Part] = []
    first = 0
    for index, count in enumerate(counts):
        parts.append(
            Part(
                index,
                first,
                count,
                folder / f"part-{index:04}.sr-job.json",
                folder / f"part-{index:04}.mp4",
                folder / f"part-{index:04}.claim",
            )
        )
        first += count
    return parts


def geometry(movie: Movie) -> tuple[int, tuple[int, int], tuple[int, int]]:
    """One window's source columns, its x4 panel and the canvas both panels make.

    The whole frame was given to both windows, which made the model do the same picture twice
    for a canvas one panel wide (user, 2026-12-15). Two columns that overlap by
    ``COLUMN_OVERLAP`` cover the frame once, so the network runs on half the pixels and the
    join blends two real neighbourhoods instead of a window with itself.

    The canvas is the frame at x4, not one panel: the upscaler writes the joined canvas, so
    the encoder's input size is the canvas (telling it the panel's size mis-framed the raw
    stream into 57 frames of 30, user 2026-12-15).
    """
    column = min(movie.width, movie.width // 2 + COLUMN_OVERLAP // 2)
    return (column, (column * SCALE, movie.height * SCALE),
            (movie.width * SCALE, movie.height * SCALE))  # fmt: skip


def job_for(movie: Movie, part: Part, model: Path) -> dict[str, object]:
    """What ``replay.face_columns_sr`` upscales for one part: the frame as two overlapping
    columns, the right one fading in across their overlap."""
    column, panel, canvas = geometry(movie)
    return {
        "source": str(movie.path),
        "segments": [[part.first / float(movie.rate), part.frames]],
        "sourceSize": [movie.width, movie.height], "column": column,
        "panel": list(panel), "canvasWidth": canvas[0], "model": str(model),
        "windows": {"left": [0] * part.frames,
                    "right": [movie.width - column] * part.frames},
    }  # fmt: skip


def scaled(size: tuple[int, int], rate: Fraction, threads: int | None = None) -> list[str]:
    """The encoder's arguments: the panel resampled to ``size`` at the movie's own rate."""
    return [
        "-vf", f"scale={size[0]}:{size[1]}:flags=lanczos",
        "-r", f"{rate.numerator}/{rate.denominator}",
        *encoder_args(threads),
    ]  # fmt: skip


def part_command(frames: int, canvas: tuple[int, int], size: tuple[int, int], rate: Fraction,
                 output: Path) -> list[str]:  # fmt: skip
    """A host's whole ffmpeg line: the upscaler's raw frames on stdin into its part.

    ``face_columns_remote.command`` keeps ``[1:-1]`` of this list, so the input, the filter and
    the codec all travel and the last element is the host's own path.
    """
    return [
        "ffmpeg", "-nostdin", "-v", "error", "-n", "-f", "rawvideo", "-pix_fmt", "rgb24",
        "-s", f"{canvas[0]}x{canvas[1]}", "-framerate", f"{rate.numerator}/{rate.denominator}",
        "-i", "pipe:0",
        "-frames:v", str(frames), *scaled(size, rate), str(output),
    ]  # fmt: skip


def part_progress(part: Part) -> Path:
    """Where a running part writes its frame count."""
    return part.movie.with_suffix(".progress.json")


def make_local(movie: Movie, part: Part, *, model: Path, size: tuple[int, int],
               checkout: Path,
               report: Callable[[Part, int], None] | None = None) -> str:  # fmt: skip
    """One part here, the Neural Engine and the GPU together, straight into its encoder."""
    part.job.write_text(json.dumps(job_for(movie, part, model)) + "\n", encoding="utf-8")
    environment = {**os.environ, "PYTHONPATH": str(checkout / "src")}
    watch = part_progress(part)
    watch.unlink(missing_ok=True)
    upscale = [str(checkout / SR_PYTHON), "-B", "-m", "replay.face_columns_sr", str(part.job),
               "--progress", str(watch)]  # fmt: skip
    canvas = geometry(movie)[2]
    encode = [
        "ffmpeg", "-y", "-v", "error", "-f", "rawvideo", "-pix_fmt", "rgb24",
        "-s", f"{canvas[0]}x{canvas[1]}",
        "-framerate", f"{movie.rate.numerator}/{movie.rate.denominator}",
        "-i", "-", *scaled(size, movie.rate, worker_budget.threads()), str(part.movie),
    ]  # fmt: skip
    with subprocess.Popen(upscale, stdout=subprocess.PIPE, env=environment,
                          stdin=subprocess.DEVNULL) as upscaler:  # fmt: skip
        encoder = subprocess.run(encode, stdin=upscaler.stdout, check=False)
        while report is not None and upscaler.poll() is None:
            report(part, frame_progress(watch))
            time.sleep(PROGRESS_EVERY)
    watch.unlink(missing_ok=True)
    if upscaler.returncode or encoder.returncode:
        raise ReplayError(f"Upscaling ({upscaler.returncode}) or encoding "
                          f"({encoder.returncode}) failed for {part.movie.name}")  # fmt: skip
    remote.verify(part.movie, part.frames, size, STREAM)
    return LOCAL


def frame_progress(path: Path) -> int:
    """The frames a part has written, or 0 when it has not said yet."""
    try:
        found = record(json.loads(path.read_text(encoding="utf-8"))).get("done")
    except (OSError, ValueError):
        return 0
    return found if isinstance(found, int) and found > 0 else 0


def make_remote(part: Part, host: str, *, movie: Movie, model: Path, size: tuple[int, int],
                checkout: Path) -> str:  # fmt: skip
    """One claimed part on ``host``; the claim goes when it is done or fails."""
    download = part.movie.with_name(f"remote-{part.movie.name}")
    try:
        part.job.write_text(json.dumps(job_for(movie, part, model)) + "\n", encoding="utf-8")
        download.unlink(missing_ok=True)
        sender = [str(checkout / SR_PYTHON), "-B", "-m", "replay.face_columns_sr",
                  str(part.job), "--send-windows"]  # fmt: skip
        canvas = geometry(movie)[2]
        remote.make(host, name=part.movie.stem, job=part.job, sender=sender,
                    encoder=part_command(part.frames, canvas, size, movie.rate, part.movie),
                    frames=part.frames, size=size, download=download, stream=STREAM)  # fmt: skip
        if not part.movie.exists():  # this machine may have got there first
            download.replace(part.movie)
        remote.log(f"{part.movie.name} made on {host}")
        return host
    finally:
        download.unlink(missing_ok=True)
        part.claim.unlink(missing_ok=True)


def claimed(part: Part) -> bool:
    """Whether this part is the host's: its claim written now, or one left by a dead host."""
    try:
        part.claim.touch(exist_ok=False)
        return True
    except FileExistsError:
        age = time.time() - part.claim.stat().st_mtime
        if age < CLAIM_STALE_SECONDS:
            return False
        part.claim.unlink(missing_ok=True)
        return False


def next_remote(parts: Sequence[Part], front: int) -> Part | None:
    """The last part nobody has, behind this machine's front (it goes forward)."""
    free = [part for part in parts[front + 1:] if not part.movie.exists()
            and not part.claim.exists()]  # fmt: skip
    return free[-1] if free else None


def push_tensors(parts: Sequence[Part], host: str, *, movie: Movie, model: Path,
                 checkout: Path) -> None:  # fmt: skip
    """This geometry's weights and resizes onto ``host`` before any part of it is made.

    Every part shares the movie's geometry, so one job's tensors serve them all; a host left with
    another job's tensors multiplies the wrong shapes.
    """
    sample = parts[0]
    sample.job.write_text(json.dumps(job_for(movie, sample, model)) + "\n", encoding="utf-8")
    tensors = sample.job.with_name("tensors.npz")
    environment = {**os.environ, "PYTHONPATH": str(checkout / "src")}
    made = subprocess.run(
        [str(checkout / SR_PYTHON), "-B", "-m", "replay.face_columns_sr",
         str(sample.job), "--tensors", str(tensors)],
        env=environment, check=False,
    )  # fmt: skip
    if made.returncode:
        raise ReplayError("The host's tensors could not be built")
    remote.push(host, checkout, tensors)


def remote_parts(parts: Sequence[Part], host: str, *, movie: Movie, model: Path,
                 size: tuple[int, int], checkout: Path, made: dict[int, str],
                 front_of: Callable[[], int],
                 progress: BuildProgress | None = None) -> None:  # fmt: skip
    """Parts from the back on ``host`` while this machine goes forward; a failure leaves its
    part here."""
    lock = threading.Lock()

    def take() -> Part | None:
        with lock:
            part = next_remote(parts, front_of())
            if part is None or not claimed(part):
                return None
            return part

    try:
        descriptor = remote.lease(
            host,
            LEASE_STEP,
            step=LEASE_STEP,
            wanted=lambda: next_remote(parts, front_of()) is not None,
        )
        if descriptor is None:
            return
        try:
            push_tensors(parts, host, movie=movie, model=model, checkout=checkout)
            while (part := take()) is not None:
                started = time.monotonic()
                try:
                    made[part.index] = make_remote(part, host, movie=movie, model=model,
                                                   size=size, checkout=checkout)  # fmt: skip
                    if progress is not None:
                        progress.finish(part.index, host, time.monotonic() - started)
                except (ReplayError, subprocess.CalledProcessError, OSError) as error:
                    remote.log(f"stopped, {part.movie.name} is made here: {error}")
                    part.claim.unlink(missing_ok=True)
                    return
        finally:
            gpu_lease.release(descriptor)
    except (ReplayError, OSError) as error:
        remote.log(f"stopped, the rest is made here: {error}")


def host_of(order: Sequence[str]) -> str | None:
    """The first backend in ``order`` that answers and is set up, if it is not this machine."""
    found = remote_orchestra.first_ready_remote(",".join(order))
    return found if found != LOCAL else None


def sharpness(path: Path, *, ffmpeg: str = "ffmpeg") -> float:
    """``path``'s picture sharpness: the median mean gradient of a few grey frames."""
    run = subprocess.run(
        [ffmpeg, "-nostdin", "-v", "error", "-i", str(path),
         "-vf", f"fps=5,scale={SHARP_WIDTH}:-2,format=gray", "-frames:v", str(SHARP_SAMPLES),
         "-f", "rawvideo", "-pix_fmt", "gray", "-"],
        capture_output=True, check=False,
    )  # fmt: skip
    if run.returncode:
        raise ReplayError(f"{path.name} cannot be measured: {run.stderr.decode().strip()}")
    pixels = np.frombuffer(run.stdout, np.uint8)
    width = SHARP_WIDTH
    height = len(pixels) // (SHARP_SAMPLES * width) or 0
    frames = pixels[: len(pixels) - len(pixels) % (width * height)].reshape(-1, height, width)
    if not len(frames) or height < 8:
        raise ReplayError(f"{path.name} gave no frame to measure")
    band = frames[:, int(height * 0.30) : int(height * 0.86), int(width * 0.15) : int(width * 0.85)]
    gray = band.astype(np.float32)
    grade = (
        np.abs(np.diff(gray, axis=2)).mean(axis=(1, 2))
        + np.abs(np.diff(gray, axis=1)).mean(axis=(1, 2))
    ) / 2
    return float(np.median(grade))


def unsharp_radius(width: int) -> int:
    """The luma unsharp matrix that sharpens ``width`` as a 720-wide picture is sharpened."""
    scaled = round(SHARP_RADIUS * width / 720)
    odd = scaled if scaled % 2 else scaled + 1
    return max(3, min(SHARP_MAX_RADIUS, odd))


def sharpen_part(part: Part, radius: int, amount: float, *, ffmpeg: str = "ffmpeg") -> None:
    """Writes ``part`` again with its luma unsharpened by ``amount``, same frames and rate."""
    staged = part.movie.with_name(f".{part.movie.stem}-sharp{part.movie.suffix}")
    run = subprocess.run(
        [ffmpeg, "-nostdin", "-y", "-v", "error", "-i", str(part.movie),
         "-vf", f"unsharp={radius}:{radius}:{amount:.2f}:{radius}:{radius}:0.0",
         "-an", *encoder_args(), str(staged)],
        capture_output=True, text=True, check=False,
    )  # fmt: skip
    if run.returncode or probe(staged).frames != part.frames:
        staged.unlink(missing_ok=True)
        raise ReplayError(f"Sharpening {part.movie.name} failed: {run.stderr.strip()}")
    staged.replace(part.movie)


def equalize(parts: Sequence[Part], *, ffmpeg: str = "ffmpeg") -> dict[int, float]:
    """Sharpens each part whose picture is softer than the movie's median up to that median.

    Returns each part's sharpness after the pass. A movie with one part has no median to compare
    with, so it is left as it is.
    """
    measured = {part.index: sharpness(part.movie, ffmpeg=ffmpeg) for part in parts}
    if len(measured) < 2:
        return measured
    target = float(np.median(list(measured.values())))
    for part in parts:
        value = measured[part.index]
        if value <= 0 or value >= target * SHARP_TOLERANCE:
            continue
        radius = unsharp_radius(probe(part.movie).width)
        slope = 0.0
        for _ in range(SHARP_PASSES):
            if value >= target * SHARP_TOLERANCE:
                break
            if slope > 0:
                amount = (target - value) / slope
            else:
                amount = (target / value - 1) / SHARP_GAIN
            amount = min(SHARP_MAX_AMOUNT, max(SHARP_STEP, amount))
            before = value
            sharpen_part(part, radius, amount, ffmpeg=ffmpeg)
            value = sharpness(part.movie, ffmpeg=ffmpeg)
            measured[part.index] = value
            slope = (value - before) / amount
    return measured


def fresh(part: Part, movie: Movie) -> bool:
    """Whether the part on disk holds exactly its frames.

    A run killed while the group movie was still being written leaves a short part, and a join
    of those is not the movie: the reuse skips only a part that is its own frames.
    """
    if not part.movie.exists():
        return False
    try:
        return probe(part.movie).frames == part.frames
    except ReplayError:
        return False


def run_parts(parts: Sequence[Part], movie: Movie, *, model: Path, size: tuple[int, int],
              checkout: Path, order: Sequence[str],
              progress: BuildProgress | None = None) -> dict[int, str]:  # fmt: skip
    """Every part made once: the host from the back, this machine forward."""
    made: dict[int, str] = {}
    front = 0

    def front_of() -> int:
        return front

    host = host_of(order) if len(parts) > 1 else None
    thread: threading.Thread | None = None
    if host is not None:
        thread = threading.Thread(
            target=remote_parts, daemon=True,
            args=(parts, host),
            kwargs={"movie": movie, "model": model, "size": size, "checkout": checkout,
                    "made": made, "front_of": front_of, "progress": progress})  # fmt: skip
        thread.start()
    lease = gpu_lease.root()
    for part in parts:
        while not fresh(part, movie):
            if host is not None and thread is not None and part.claim.exists():
                thread.join(timeout=gpu_lease.POLL_SECONDS)
                if not thread.is_alive():
                    thread = None
                continue
            front = part.index
            with gpu_lease.lease(lease, f"export-{movie.path.stem}", step=LEASE_STEP,
                                 job="face-columns"):  # fmt: skip
                if fresh(part, movie):
                    break
                started = time.monotonic()
                report = None if progress is None else (
                    lambda given, done: progress.update(given.index, done))  # fmt: skip
                made[part.index] = make_local(movie, part, model=model, size=size,
                                              checkout=checkout, report=report)  # fmt: skip
                if progress is not None:
                    progress.finish(part.index, LOCAL, time.monotonic() - started)
                if not fresh(part, movie):
                    raise ReplayError(f"{part.movie.name} is not its {part.frames} frames")
        if progress is not None and part.index not in made:
            progress.finish(part.index, LOCAL, 0.0)
    if thread is not None:
        thread.join()
    return made


def joined(parts: Sequence[Part], movie: Movie, output: Path, *, folder: Path,
           ffmpeg: str = "ffmpeg") -> None:  # fmt: skip
    """The parts in order with the movie's own audio, so picture and sound keep its clock."""
    frames = sum(probe(part.movie).frames for part in parts)
    if frames != movie.frames:
        raise ReplayError(f"The parts hold {frames} frames, not the movie's {movie.frames}")
    listing = folder / "parts.txt"
    listing.write_text(
        "".join(f"file '{part.movie.resolve().as_posix()}'\n" for part in parts),
        encoding="utf-8",
    )
    silent = folder / "picture.mp4"
    for arguments in (
        [ffmpeg, "-nostdin", "-y", "-v", "error", "-f", "concat", "-safe", "0", "-i",
         str(listing), "-c", "copy", str(silent)],
        [ffmpeg, "-nostdin", "-y", "-v", "error", "-i", str(silent), "-i", str(movie.path),
         "-map", "0:v:0", "-map", "1:a?", "-c", "copy", "-movflags", "+faststart",
         str(output)],
    ):  # fmt: skip
        run = subprocess.run(arguments, capture_output=True, text=True, check=False)
        if run.returncode:
            raise ReplayError(f"Joining the parts failed: {run.stderr.strip()}")


def receipt_of(config: Mapping[str, object], movie: Movie, output: Path,
               made: Mapping[int, str], size: tuple[int, int],
               timings: Mapping[int, float] | None = None) -> dict[str, object]:  # fmt: skip
    """What ``verify`` reads: the target, the written size and each part's backend."""
    written = probe(output)
    rows: list[dict[str, object]] = []
    for index, frames in enumerate(counts(config, movie)):
        row: dict[str, object] = {
            "index": index,
            "frames": frames,
            "backend": made.get(index, LOCAL),
        }
        seconds = (timings or {}).get(index)
        if seconds is not None and seconds > 0:
            row["seconds"] = round(seconds, 3)
            row["msPerFrame"] = round(seconds * 1000 / frames, 1)
        rows.append(row)
    return {
        "version": VERSION, "input": str(movie.path), "output": str(output),
        "shortEdge": number(config.get("shortEdge"), "shortEdge"),
        "inputSize": [movie.width, movie.height],
        "outputSize": [written.width, written.height],
        "outputFrames": written.frames, "inputFrames": movie.frames,
        "upscaled": bool(made),
        "resampled": min(written.width, written.height) == min(movie.width, movie.height),
        "parts": rows,
    }  # fmt: skip


class BuildProgress:
    """The build's progress file beside its output: stage, parts and frames done.

    The Viewer polls it while the pass runs, so the bar names the step and the work left
    (user, 2026-12-16). Each part's seconds are kept for the receipt.
    """

    def __init__(self, output: Path, parts: Sequence[Part]):
        self.path = output.with_name(output.name + PROGRESS_SUFFIX)
        self.parts = parts
        self.started = time.monotonic()
        self.done = [0] * len(parts)
        self.timings: dict[int, float] = {}
        self.stage = "parts"
        self.lock = threading.Lock()
        self.written = 0.0

    def frames(self) -> int:
        return sum(self.done)

    def report(self, stage: str | None = None, force: bool = False) -> None:
        now = time.monotonic()
        if stage is not None:
            self.stage = stage
        if not force and now - self.written < PROGRESS_EVERY:
            return
        self.written = now
        elapsed = now - self.started
        total = sum(part.frames for part in self.parts)
        finished = self.frames()
        remaining = (elapsed * (total - finished) / finished) if finished > 0 else None
        payload: dict[str, object] = {
            "stage": self.stage,
            "parts": len(self.parts),
            "frames": total,
            "done": finished,
            "elapsedSeconds": round(elapsed, 2),
            "remainingSeconds": round(remaining, 1) if remaining is not None else None,
            "part": [
                {
                    "index": part.index,
                    "frames": part.frames,
                    "done": self.done[part.index],
                    "seconds": round(self.timings[part.index], 3)
                    if part.index in self.timings
                    else None,
                }
                for part in self.parts
            ],
        }
        # A progress file the Viewer cannot read must not fail the pass.
        with contextlib.suppress(OSError):
            write_private_text(self.path, json.dumps(payload) + "\n")

    def update(self, index: int, done: int) -> None:
        with self.lock:
            if 0 <= index < len(self.done):
                self.done[index] = min(max(done, 0), self.parts[index].frames)
            self.report()

    def finish(self, index: int, backend: str, seconds: float) -> None:
        with self.lock:
            if 0 <= index < len(self.done):
                self.done[index] = self.parts[index].frames
                if seconds > 0:
                    self.timings[index] = seconds
            self.report(force=True)

    def remove(self) -> None:
        self.path.unlink(missing_ok=True)


def counts(config: Mapping[str, object], movie: Movie) -> list[int]:
    """Each part's frames, in order: the config's own ranges when they add up, else ``parts``."""
    size = number(config.get("parts"), "parts")
    listed = config.get("ranges")
    if isinstance(listed, list) and listed:
        ranges = [number(item, "ranges") for item in listed]
        if sum(ranges) == movie.frames:
            return ranges
    return [min(size, movie.frames - first) for first in range(0, movie.frames, size)]


def config_of(path: Path) -> dict[str, object]:
    raw = record(json.loads(path.read_text(encoding="utf-8")))
    if not set(raw) <= KEYS or not {"version", "input", "output", "shortEdge", "parts"} <= set(raw):
        raise ReplayError(f"A upscale config has {', '.join(sorted(KEYS - OPTIONAL))}")
    if raw["version"] != VERSION:
        raise ReplayError(f"A upscale config is version {VERSION}")
    return raw


def checkout_of() -> Path:
    return Path.cwd().resolve()


def watch_parent(pid: int) -> None:
    """Stop when the app that asked for this upscale is gone.

    A Viewer quit mid-upscale used to leave this process running on its own, with nothing on
    screen and no way to see it (user, 2026-11-23): it now ends itself instead.
    """
    while True:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            print(json.dumps({"stopped": "the asking app is gone"}), file=sys.stderr)
            sys.stderr.flush()
            os._exit(3)
        except PermissionError:
            pass
        time.sleep(PARENT_POLL_SECONDS)


def build(config_path: Path, *, order: Sequence[str] | None = None) -> int:
    """Upscale the config's movie and write the receipt ``verify`` reads."""
    config = config_of(config_path)
    parent = config.get("parentPid")
    if isinstance(parent, int) and parent > 1:
        threading.Thread(target=watch_parent, args=(parent,), daemon=True).start()
    movie = probe(Path(str(config["input"])))
    output = Path(str(config["output"]))
    short_edge = number(config.get("shortEdge"), "shortEdge")
    size = target_size(movie, short_edge)
    if min(movie.width, movie.height) > short_edge:
        write_private_text(
            output.with_name(f"{output.name}.upscale.json"),
            json.dumps({"version": VERSION, "input": str(movie.path), "output": str(output),
                        "shortEdge": config["shortEdge"], "inputSize": [movie.width, movie.height],
                        "upscaled": False, "reason": ALREADY_AT_TARGET,
                        "parts": []}) + "\n")  # fmt: skip
        return 0
    folder = output.with_name(f"{output.stem}-upscale")
    folder.mkdir(parents=True, exist_ok=True)
    parts = parts_of(folder, movie.frames, number(config.get("parts"), "parts"),
                     counts(config, movie))  # fmt: skip
    progress = BuildProgress(output, parts)
    try:
        progress.report("parts", force=True)
        order_now = list(order if order is not None else default_order(config))
        made = run_parts(parts, movie, model=checkout_of() / SR_MODEL, size=size,
                         checkout=checkout_of(), progress=progress, order=order_now)  # fmt: skip
        equalize(parts)
        progress.report("join", force=True)
        joined(parts, movie, output, folder=folder)
        receipt = receipt_of(config, movie, output, made, size, progress.timings)
        write_private_text(output.with_name(f"{output.name}.upscale.json"),
                           json.dumps(receipt, indent=1) + "\n")  # fmt: skip
    finally:
        progress.remove()
    print(json.dumps(receipt["outputSize"]))
    return 0


def default_order(config: Mapping[str, object]) -> tuple[str, ...]:
    listed = config.get("backends")
    if isinstance(listed, list) and listed and all(isinstance(item, str) for item in listed):
        return remote_orchestra.validated_order([str(item) for item in listed])
    return remote_orchestra.load_order()


def verify(receipt_path: Path) -> int:
    """Whether the receipt proves the write reached the target: 1080p or 720p, every part made."""
    raw = record(json.loads(receipt_path.read_text(encoding="utf-8")))
    problems: list[str] = []
    already = raw.get("reason") == ALREADY_AT_TARGET
    if raw.get("upscaled") is not True and not already:
        problems.append("the movie was not upscaled")
    parts = raw.get("parts")
    if already:
        pass
    elif not isinstance(parts, list) or not parts:
        problems.append("the receipt names no part")
    else:
        for item in parts:
            row = record(item)
            if not isinstance(row.get("backend"), str) or not row["backend"]:
                problems.append(f"part {row.get('index')} names no backend")
    size = raw.get("outputSize")
    short_edge = raw.get("shortEdge")
    if isinstance(size, list) and len(size) == 2 and isinstance(short_edge, int):
        if min(int(size[0]), int(size[1])) != short_edge:
            problems.append(f"the movie is {size}, not its {short_edge} short edge")
    else:
        problems.append("the receipt names no size")
    if raw.get("outputFrames") != raw.get("inputFrames"):
        problems.append("the movie's frames changed")
    print(json.dumps({"verified": not problems, "problems": problems}))
    return 0 if not problems else 1


def status(folder: Path) -> int:
    """What an interrupted upscale left in ``folder``, and whether one is still writing.

    A run that ended without its app leaves a config, a parts folder or a receipt behind and
    nobody notices; this names them and says how long ago the newest one was written, so the
    Viewer's self-check and a person can both see it (user, 2026-11-23).
    """
    leftovers = sorted(
        [*folder.glob("*.upscale-config.json"), *folder.glob("*.upscaled-upscale"),
         *folder.glob("*.upscale.json"), *folder.glob(f"*{PROGRESS_SUFFIX}")])  # fmt: skip
    newest = max((path.stat().st_mtime for path in leftovers), default=0.0)
    idle = time.time() - newest if leftovers else 0.0
    report = {
        "leftovers": [path.name for path in leftovers],
        "idleSeconds": round(idle, 1),
        "stalled": bool(leftovers) and idle > STALL_SECONDS,
    }
    print(json.dumps(report))
    return 1 if report["stalled"] else 0


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m replay.export_upscale")
    commands = parser.add_subparsers(dest="command", required=True)
    build_command = commands.add_parser("build", help="upscale a written movie")
    build_command.add_argument("config", type=Path)
    verify_command = commands.add_parser("verify", help="check that an upscale ran")
    verify_command.add_argument("receipt", type=Path)
    status_command = commands.add_parser("status", help="report an interrupted upscale")
    status_command.add_argument("folder", type=Path)
    arguments = parser.parse_args(argv)
    if arguments.command == "build":
        return build(arguments.config)
    if arguments.command == "status":
        return status(arguments.folder)
    return verify(arguments.receipt)


if __name__ == "__main__":
    sys.exit(main())
