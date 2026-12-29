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
SHARP_TOLERANCE = 0.92
SHARP_GAIN = 0.1
SHARP_MAX_AMOUNT = 5.0
SHARP_PASSES = 3
SHARP_STEP = 0.3
SHARP_RADIUS = 5
SHARP_MAX_RADIUS = 13
# Temporal denoisers (tmix, atadenoise) ghost fast motion: moving hair and faces came out as
# several overlapping copies (user, 2026-12-24). hqdn3d with zero temporal strengths removes
# noise inside each frame only, so every moving edge stays its own frame.
SMOOTH_FILTER = "hqdn3d=1.5:1.5:0:0"
FLICKER_RATIO = 2.5
# How much a window may shimmer above the same window of the input before the pass is blamed:
# footage that already flickers (fast motion, grain) is the source's, not the pass's.
FLICKER_GROWTH = 1.5
FLICKER_FLOOR = 0.5
# Motion-ghosting detector: on pixels that move between input frames, a clean output sits closer
# to its own input frame than to the previous one (own/previous < ~0.15). A temporal filter that
# blends frames makes the output closer to the previous frame (ratio above GHOST_FLOOR).
GHOST_MOTION_THRESHOLD = 8.0
GHOST_MIN_PIXELS = 100
GHOST_FLOOR = 0.5
# A moving window whose sharpness falls below this fraction of the same window in the input has
# been blurred by the pass (temporal smoothing ghosts moving edges and loses detail).
BLUR_RATIO = 0.95
MOTION_FLOOR = 2.0
SCAN_WINDOW = 30
SCAN_FRAMES = 1800
# Mechanical block-noise detection: compare gradients across the 8-pixel coding grid with
# gradients inside blocks on the native luma. A window above the threshold (or well above the
# movie median) is a block-noise defect; the weak deblock filter is the quality improvement.
BLOCK_NOISE_FPS = 2
BLOCK_NOISE_THRESHOLD = 1.10
BLOCK_NOISE_GROWTH = 1.02
DEBLOCK_FILTER = "deblock=filter=weak"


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


def grey_frames(
    path: Path, *, fps: int = 30, limit: int = SCAN_FRAMES, ffmpeg: str = "ffmpeg"
) -> np.ndarray:
    """``path``'s frames as grey pixels at the measured width, at most ``limit`` of them."""
    movie = probe(path)
    height = round(SHARP_WIDTH * movie.height / movie.width / 2) * 2
    if height < 8:
        raise ReplayError(f"{path.name} gave no frame to measure")
    run = subprocess.run(
        [ffmpeg, "-nostdin", "-v", "error", "-i", str(path),
         "-vf", f"fps={fps},scale={SHARP_WIDTH}:{height},format=gray", "-frames:v", str(limit),
         "-f", "rawvideo", "-pix_fmt", "gray", "-"],
        capture_output=True, check=False,
    )  # fmt: skip
    if run.returncode:
        raise ReplayError(f"{path.name} cannot be measured: {run.stderr.decode().strip()}")
    pixels = np.frombuffer(run.stdout, np.uint8)
    width = SHARP_WIDTH
    frames = pixels[: len(pixels) - len(pixels) % (width * height)].reshape(-1, height, width)
    if not len(frames):
        raise ReplayError(f"{path.name} gave no frame to measure")
    return frames


def sharpness_of(frames: np.ndarray) -> np.ndarray:
    """Each grey frame's mean gradient over the measured band."""
    height, width = frames.shape[1], frames.shape[2]
    band = frames[:, int(height * 0.30) : int(height * 0.86), int(width * 0.15) : int(width * 0.85)]
    gray = band.astype(np.float32)
    return (
        np.abs(np.diff(gray, axis=2)).mean(axis=(1, 2))
        + np.abs(np.diff(gray, axis=1)).mean(axis=(1, 2))
    ) / 2


def sharpness(path: Path, *, ffmpeg: str = "ffmpeg") -> float:
    """``path``'s picture sharpness: the median mean gradient over its whole length.

    Sampling only the first second made a part that starts soft (a fade-in) look soft as a
    whole, so the unsharp pass oversharpened its later, already sharp seconds (user, 2026-12-20).
    """
    frames = grey_frames(path, fps=5, ffmpeg=ffmpeg)
    return float(np.median(sharpness_of(frames)))


def flicker(path: Path, *, ffmpeg: str = "ffmpeg") -> float:
    """``path``'s shimmer: how far each frame sits from the mean of its neighbours."""
    frames = grey_frames(path, ffmpeg=ffmpeg).astype(np.float32)
    if len(frames) < 3:
        return 0.0
    return float(np.abs(frames[1:-1] - (frames[:-2] + frames[2:]) / 2).mean())


def shimmer_windows(frames: np.ndarray) -> list[float]:
    """Each one-second window's mean shimmer: how far its frames sit from their neighbours' mean."""
    pixels = frames.astype(np.float32)
    shimmer = (
        np.abs(pixels[1:-1] - (pixels[:-2] + pixels[2:]) / 2).mean(axis=(1, 2))
        if len(frames) > 2
        else np.zeros(len(frames), dtype=np.float32)
    )
    values: list[float] = []
    for start in range(0, len(frames), SCAN_WINDOW):
        stop = min(start + SCAN_WINDOW, len(frames))
        lo = max(start - 1, 0)
        hi = max(min(stop - 1, len(shimmer)), lo)
        values.append(float(shimmer[lo:hi].mean()) if hi > lo else 0.0)
    return values


def lag_windows(frames: np.ndarray, reference: np.ndarray) -> list[float]:
    """Each one-second window's motion lag: on pixels that move in ``reference``, how much
    closer the output frame is to the previous reference frame than to its own.

    A clean frame keeps its own motion (ratio ~0.1 from resampling/encoding); temporal ghosting
    pulls it toward the previous frame (ratio above ``GHOST_FLOOR``).
    """
    out = frames.astype(np.float32)
    ref = reference.astype(np.float32)
    windows = len(range(0, len(frames), SCAN_WINDOW))
    buckets: list[list[float]] = [[] for _ in range(windows)]
    count = min(len(out), len(ref))
    for t in range(1, count):
        diff = np.abs(ref[t] - ref[t - 1])
        mask = diff > GHOST_MOTION_THRESHOLD
        if int(mask.sum()) < GHOST_MIN_PIXELS:
            continue
        own = float(np.abs(out[t] - ref[t])[mask].mean())
        previous = float(np.abs(out[t] - ref[t - 1])[mask].mean())
        buckets[(t - 1) // SCAN_WINDOW].append(own / max(previous, 1e-6))
    return [float(np.mean(bucket)) if bucket else 0.0 for bucket in buckets]


def blockiness_of(frame: np.ndarray) -> float:
    """Boundary/interior luma-gradient ratio at the 8-pixel coding grid (native luma)."""
    gray = frame.astype(np.float32)
    dx = np.abs(np.diff(gray, axis=1))
    dy = np.abs(np.diff(gray, axis=0))
    bx = float(dx[:, 7::8].mean())
    ix = float(np.delete(dx, np.s_[7::8], axis=1).mean())
    by = float(dy[7::8, :].mean())
    iy = float(np.delete(dy, np.s_[7::8], axis=0).mean())
    return (bx / max(ix, 1e-6) + by / max(iy, 1e-6)) / 2


def block_noise(
    path: Path, *, start: float = 0.0, end: float | None = None,
    ffmpeg: str = "ffmpeg", reference: Path | None = None,
) -> dict[str, object]:
    """Measure block noise across the whole movie (or ``start``..``end``) at 2 fps.

    With ``reference``, a window is flagged only when the output is worse than the same
    window of the input: blockiness the source already had is not blamed on the upscale.
    """
    movie = probe(path)
    if start < 0 or (end is not None and end <= start):
        raise ReplayError("Block-noise scan needs 0 <= start < end")
    command = [ffmpeg, "-nostdin", "-v", "error", "-ss", str(start)]
    if end is not None:
        command += ["-t", str(end - start)]
    command += ["-i", str(path), "-vf", f"fps={BLOCK_NOISE_FPS},format=gray",
                "-f", "rawvideo", "-pix_fmt", "gray", "-"]
    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert process.stdout is not None
    frame_bytes = movie.width * movie.height
    buckets: dict[int, list[float]] = {}
    index = 0
    while True:
        raw = process.stdout.read(frame_bytes)
        if len(raw) < frame_bytes:
            break
        frame = np.frombuffer(raw, np.uint8).reshape(movie.height, movie.width)
        buckets.setdefault(index // BLOCK_NOISE_FPS, []).append(blockiness_of(frame))
        index += 1
    error = process.stderr.read().decode() if process.stderr is not None else ""
    if process.wait() or not buckets:
        raise ReplayError(f"{path.name} cannot be scanned for block noise: {error.strip()}")
    values = {key: float(np.mean(items)) for key, items in sorted(buckets.items())}
    median = float(np.median(list(values.values())))
    threshold = (
        BLOCK_NOISE_THRESHOLD if (start or end is not None)
        else max(BLOCK_NOISE_THRESHOLD, median * BLOCK_NOISE_GROWTH)
    )
    windows = [
        {"start": round(start + key / BLOCK_NOISE_FPS, 3),
         "end": round(start + (key + 1) / BLOCK_NOISE_FPS, 3),
         "blockiness": round(value, 4)}
        for key, value in values.items()
    ]
    reference_values: dict[int, float] | None = None
    reference_median: float | None = None
    if reference is not None:
        before = block_noise(reference, start=start, end=end, ffmpeg=ffmpeg)
        reference_median = float(str(before["median"]))
        reference_values = {
            round((float(str(row["start"])) - start) * BLOCK_NOISE_FPS): float(
                str(row["blockiness"]))
            for row in before["windows"]
        }
    flagged: list[dict[str, object]] = []
    for key, value in values.items():
        if value <= threshold:
            continue
        if reference_values is not None:
            base = reference_values.get(key)
            if base is not None and value <= base * BLOCK_NOISE_GROWTH:
                continue
        flagged.append(
            {"start": round(start + key / BLOCK_NOISE_FPS, 3),
             "end": round(start + (key + 1) / BLOCK_NOISE_FPS, 3),
             "blockiness": round(value, 4), "reason": "block noise"})
    report: dict[str, object] = {
        "fps": BLOCK_NOISE_FPS, "median": round(median, 4),
        "threshold": round(threshold, 4), "flagged": flagged, "windows": windows,
    }
    if reference_median is not None:
        report["referenceMedian"] = round(reference_median, 4)
    return report


def block_noise_change(
    before: Path, after: Path, *, start: float = 0.0,
    end: float | None = None, ffmpeg: str = "ffmpeg",
) -> dict[str, object]:
    """Mechanically compare block noise and sharpness before and after."""
    measured = {}
    for label, path in (("before", before), ("after", after)):
        scan_result = block_noise(path, start=start, end=end, ffmpeg=ffmpeg)
        windows = scan_result["windows"]
        assert isinstance(windows, list)
        maximum = max(float(row["blockiness"]) for row in windows)
        measured[label] = {
            "median": scan_result["median"],
            "max": round(maximum, 4),
            "sharpness": round(sharpness(path, ffmpeg=ffmpeg), 3),
        }
    before_max = float(measured["before"]["max"])
    after_max = float(measured["after"]["max"])
    before_sharp = float(measured["before"]["sharpness"])
    after_sharp = float(measured["after"]["sharpness"])
    reduction = ((before_max - after_max) / before_max * 100.0) if before_max else 0.0
    sharp_ratio = (after_sharp / before_sharp) if before_sharp else 1.0
    return {
        **measured,
        "improvement": {
            "blockinessReductionPercent": round(reduction, 2),
            "sharpnessRatio": round(sharp_ratio, 4),
        },
    }


def deblock(input_path: Path, output: Path, *, start: float = 0.0,
            end: float | None = None, ffmpeg: str = "ffmpeg") -> dict[str, object]:  # fmt: skip
    """Quality improvement: write a deblocked clip (weak deblock, high-quality encode)."""
    output.parent.mkdir(parents=True, exist_ok=True)
    command = [ffmpeg, "-nostdin", "-y", "-v", "error", "-ss", str(start)]
    if end is not None:
        command += ["-t", str(end - start)]
    command += ["-i", str(input_path), "-vf", DEBLOCK_FILTER,
                "-map", "0:v:0", "-map", "0:a:0?",
                "-c:v", "libx264", "-preset", "veryfast", "-crf", "16",
                "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k",
                "-movflags", "+faststart", str(output)]
    run = subprocess.run(command, capture_output=True, text=True, check=False)
    if run.returncode:
        raise ReplayError(f"Deblocking {input_path.name} failed: {run.stderr.strip()}")
    return {"output": str(output), "filter": DEBLOCK_FILTER}


def scan(path: Path, *, input: Path | None = None,
         ffmpeg: str = "ffmpeg") -> dict[str, object]:  # fmt: skip
    """Scans ``path``'s one-second windows and flags shimmer or motion ghosting.

    With ``input``, a window that shimmers no more than ``FLICKER_GROWTH`` times its own
    window in the input is left alone: the pass cannot add flicker the footage already has.
    Motion ghosting is measured on the input's moving pixels, so a moving character that was
    smeared across frames is reported by position.
    """
    frames = grey_frames(path, ffmpeg=ffmpeg)
    grade = sharpness_of(frames)
    values = shimmer_windows(frames)
    input_frames = grey_frames(input, ffmpeg=ffmpeg) if input is not None else None
    before = shimmer_windows(input_frames) if input_frames is not None else None
    lags = lag_windows(frames, input_frames) if input_frames is not None else None
    input_grade = sharpness_of(input_frames) if input_frames is not None else None
    motions = None
    if input_frames is not None and len(input_frames) > 1:
        ref = input_frames.astype(np.float32)
        motion = np.zeros(len(ref), dtype=np.float32)
        motion[1:] = np.abs(ref[1:] - ref[:-1]).mean(axis=(1, 2))
        motions = [
            float(motion[start : min(start + SCAN_WINDOW, len(ref))].mean())
            for start in range(0, len(ref), SCAN_WINDOW)
        ]
    windows: list[dict[str, object]] = []
    for index, start in enumerate(range(0, len(frames), SCAN_WINDOW)):
        stop = min(start + SCAN_WINDOW, len(frames))
        row: dict[str, object] = {
            "start": round(start / 30.0, 3),
            "end": round(stop / 30.0, 3),
            "sharpness": round(float(np.median(grade[start:stop])), 3),
            "flicker": round(values[index], 3),
        }  # fmt: skip
        if before is not None:
            row["inputFlicker"] = round(before[index] if index < len(before) else 0.0, 3)
        if lags is not None:
            row["ghost"] = round(lags[index] if index < len(lags) else 0.0, 3)
        if input_grade is not None and len(input_grade):
            base = float(np.median(input_grade[start : min(stop, len(input_grade))]))
            row["inputSharpness"] = round(base, 3)
            ratio = float(str(row["sharpness"])) / base if base > 0 else 1.0
            row["sharpnessRatio"] = round(ratio, 3)
        if motions is not None:
            row["motion"] = round(motions[index] if index < len(motions) else 0.0, 3)
        windows.append(row)
    median = float(np.median([float(str(row["flicker"])) for row in windows])) if windows else 0.0
    floor = max(median * FLICKER_RATIO, FLICKER_FLOOR)
    flagged: list[dict[str, object]] = []
    for row in windows:
        flicker = float(str(row["flicker"]))
        input_flicker = float(str(row.get("inputFlicker", 0.0)))
        # Sharpening raises the frame-to-frame pixel difference together with the edge
        # gradient; compare flicker per unit sharpness so a sharper picture is not blamed
        # for temporal shimmer it does not have.
        sharpness = max(float(str(row["sharpness"])), 1e-6)
        input_sharpness = max(float(str(row.get("inputSharpness", 1.0))), 1e-6)
        shimmer = flicker > floor and (
            before is None
            or flicker / sharpness > (input_flicker / input_sharpness) * FLICKER_GROWTH
        )
        # Motion ghosting means the output frame is closer to the previous input frame than
        # to its own frame (ratio above 1). Sharpening alone raises both errors and can push
        # the ratio above 0.5 while the frame still matches its own picture, which is not
        # temporal ghosting.
        ghost = float(str(row.get("ghost", 0.0))) > max(GHOST_FLOOR, 1.0)
        blur = (
            float(str(row.get("sharpnessRatio", 1.0))) < BLUR_RATIO
            and float(str(row.get("motion", 0.0))) > MOTION_FLOOR
        )
        if shimmer or ghost or blur:
            reasons = [
                name
                for name, hit in (("shimmer", shimmer), ("ghosting", ghost), ("motion blur", blur))
                if hit
            ]
            row["reason"] = "+".join(reasons)
            flagged.append(row)
    # Block noise is reported for diagnosis, not a gate: the user asked to prioritize
    # face/detail quality over block-noise workarounds (2026-12-30).
    block = block_noise(path, ffmpeg=ffmpeg, reference=input)
    return {
        "frames": len(frames),
        "medianFlicker": round(median, 3),
        "blockNoise": block,
        "flagged": flagged,
        "windows": windows,
    }  # fmt: skip


def unsharp_radius(width: int) -> int:
    """The luma unsharp matrix that sharpens ``width`` as a 720-wide picture is sharpened."""
    scaled = round(SHARP_RADIUS * width / 720)
    odd = scaled if scaled % 2 else scaled + 1
    return max(3, min(SHARP_MAX_RADIUS, odd))


def sharpen_part(part: Part, radius: int, amount: float, *, ffmpeg: str = "ffmpeg",
                 denoise: bool = False) -> None:  # fmt: skip
    """Writes ``part`` again with its luma unsharpened by ``amount``, same frames and rate.

    The spatial denoise rides the first pass in one SIMD ffmpeg filter graph, so a soft part
    pays one encode fewer; it has no temporal component, so motion never ghosts.
    """
    staged = part.movie.with_name(f".{part.movie.stem}-sharp{part.movie.suffix}")
    graph = f"unsharp={radius}:{radius}:{amount:.2f}:{radius}:{radius}:0.0"
    if denoise:
        graph = f"{SMOOTH_FILTER},{graph}"
    run = subprocess.run(
        [ffmpeg, "-nostdin", "-y", "-v", "error", "-i", str(part.movie),
         "-vf", graph, "-an", *encoder_args(), str(staged)],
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
        for pass_index in range(SHARP_PASSES):
            if value >= target * SHARP_TOLERANCE:
                break
            amount = (target - value) / slope if slope > 0 else (target / value - 1) / SHARP_GAIN
            amount = min(SHARP_MAX_AMOUNT, max(SHARP_STEP, amount))
            before = value
            sharpen_part(part, radius, amount, ffmpeg=ffmpeg, denoise=pass_index == 0)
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
        # The host takes parts from the back while this Mac goes forward, so both machines
        # run in parallel and meet in the middle (user, 2026-12-30).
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
    # Concat, sharpen and encode in one pass: no intermediate picture.mp4 to write and
    # read back, so integration is faster without changing the picture (user, 2026-12-30).
    arguments = [
        ffmpeg, "-nostdin", "-y", "-v", "error", "-f", "concat", "-safe", "0",
        "-i", str(listing), "-i", str(movie.path),
        "-map", "0:v:0", "-map", "1:a?", "-vf", "unsharp=5:5:0.35:5:5:0.0",
        "-c:v", "libx264", "-preset", "medium", "-crf", "14", "-level", "5.2",
        "-pix_fmt", "yuv420p", "-fps_mode", "passthrough", "-c:a", "copy",
        "-movflags", "+faststart", str(output),
    ]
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
        "upscaled": bool(rows),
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
        receipt["scan"] = scan(output, input=movie.path)
        receipt["determination"] = determine(output, input=movie.path)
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


def parse_crop(value: str) -> tuple[int, int]:
    """A source crop window written as ``WxH``."""
    parts = value.lower().split("x")
    if len(parts) != 2 or not all(part.isdigit() for part in parts):
        raise ReplayError("crop must be WxH, for example 720x1280")
    width, height = int(parts[0]), int(parts[1])
    if width <= 0 or height <= 0:
        raise ReplayError("crop must be WxH above zero")
    return width, height


def determine(output: Path, *, source: Path | None = None, input: Path | None = None,
              crop: tuple[int, int] | None = None, zoom: float | None = None,
              ffmpeg: str = "ffmpeg") -> dict[str, object]:  # fmt: skip
    """Judge whether a delivered picture improved resolution and name the cause when it did not.

    The cut-out path crops the source before the super-resolution pass. When the crop window is
    the same size as the delivered picture (for example a 1.5x crop of a 1080x1920 source is
    720x1280 and the output is 720x1280), downscaling a 2160x3840 model result back to 720 adds
    no character pixels; a sharpening/downscale pass can still lose detail unless it is applied
    after the model. This reports the sizes, the pre-pass/output sharpness and the concrete cause.
    """
    written = probe(output)
    original = probe(source) if source is not None else None
    before = probe(input) if input is not None else None
    crop_size: tuple[int, int] | None = crop
    if crop_size is None and original is not None and zoom and zoom > 0:
        base = max(1, min(original.width // 18, original.height // 32))
        units = max(1, min(base, int(round(base / zoom))))
        crop_size = (min(original.width, units * 18), min(original.height, units * 32))
    output_short = min(written.width, written.height)
    crop_short = min(crop_size) if crop_size is not None else None
    sharp_out = sharpness(output, ffmpeg=ffmpeg)
    sharp_before = sharpness(input, ffmpeg=ffmpeg) if input is not None else None
    ratio = sharp_out / sharp_before if sharp_before else None
    causes: list[str] = []
    if crop_size is not None and crop_short is not None and output_short <= crop_short:
        causes.append(
            f"the delivered {written.width}x{written.height} picture has no more short-edge "
            f"pixels than the {crop_size[0]}x{crop_size[1]} source crop window"
        )
    if ratio is not None and ratio < 0.98:
        causes.append(
            f"output sharpness {sharp_out:.3f} is below the pre-pass {sharp_before:.3f} "
            f"(ratio {ratio:.3f}); the model/downscale path softened the picture"
        )
    if not causes:
        causes.append("the delivered picture has more short-edge pixels and no sharpness loss")
    return {
        "output": str(output),
        "outputSize": [written.width, written.height],
        "outputFrames": written.frames,
        "source": str(source) if source is not None else None,
        "sourceSize": [original.width, original.height] if original is not None else None,
        "sourceCropSize": list(crop_size) if crop_size is not None else None,
        "inputSize": [before.width, before.height] if before is not None else None,
        "resolutionUnchanged": bool(
            crop_size is not None and crop_short is not None and output_short <= crop_short),
        "sharpnessOutput": round(sharp_out, 4),
        "sharpnessInput": round(sharp_before, 4) if sharp_before is not None else None,
        "sharpnessRatio": round(ratio, 4) if ratio is not None else None,
        "causes": causes,
        "cause": "; ".join(causes),
    }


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
    report = raw.get("scan")
    flagged = report.get("flagged") if isinstance(report, dict) else None
    if isinstance(flagged, list) and flagged:
        first = record(flagged[0])
        problems.append(
            f"the movie has a temporal defect ({first.get('reason', 'shimmer')}) at"
            f" {first.get('start')}s..{first.get('end')}s ({len(flagged)} window(s))"
        )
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
    block_command = commands.add_parser(
        "block-noise", help="detect block noise and optionally deblock")
    block_command.add_argument("movie", type=Path)
    block_command.add_argument("--start", type=float, default=0.0)
    block_command.add_argument("--end", type=float)
    block_command.add_argument("--before", type=Path)
    block_command.add_argument("--after", type=Path)
    scan_command = commands.add_parser("scan", help="scan a movie for shimmer")
    scan_command.add_argument("movie", type=Path)
    scan_command.add_argument("--input", type=Path, help="the movie before the pass")
    determine_command = commands.add_parser(
        "determine", help="judge whether output resolution improved and name the cause")
    determine_command.add_argument("output", type=Path)
    determine_command.add_argument("--source", type=Path)
    determine_command.add_argument("--input", type=Path, help="the movie before the pass")
    determine_command.add_argument("--crop", help="source crop window WxH")
    determine_command.add_argument("--zoom", type=float)
    determine_command.add_argument("--json", type=Path)
    arguments = parser.parse_args(argv)
    if arguments.command == "build":
        return build(arguments.config)
    if arguments.command == "status":
        return status(arguments.folder)
    if arguments.command == "block-noise":
        report = block_noise(arguments.movie, start=arguments.start, end=arguments.end)
        print(json.dumps(report))
        if report["flagged"]:
            if arguments.after is not None:
                deblock(arguments.movie, arguments.after, start=arguments.start,
                        end=arguments.end)
            if arguments.before is not None:
                arguments.before.parent.mkdir(parents=True, exist_ok=True)
                subprocess.run(["ffmpeg", "-nostdin", "-y", "-v", "error", "-ss",
                                str(arguments.start), *(["-t", str(arguments.end - arguments.start)]
                                if arguments.end is not None else []), "-i", str(arguments.movie),
                                "-map", "0:v:0", "-map", "0:a:0?", "-c:v", "libx264",
                                "-preset", "veryfast", "-crf", "16",
                                "-x264-params", "no-deblock=1",
                                "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k",
                                "-movflags", "+faststart", str(arguments.before)], check=True)
            if arguments.before is not None and arguments.after is not None:
                change = block_noise_change(arguments.before, arguments.after,
                                            start=0.0, end=arguments.end - arguments.start
                                            if arguments.end is not None else None)
                print(json.dumps(change))
                arguments.after.with_suffix(".compare.json").write_text(
                    json.dumps(change, indent=2) + "\n", encoding="utf-8")
        return 1 if report["flagged"] else 0
    if arguments.command == "scan":
        report = scan(arguments.movie, input=arguments.input)
        print(json.dumps(report))
        return 1 if report["flagged"] else 0
    if arguments.command == "determine":
        crop = parse_crop(arguments.crop) if arguments.crop else None
        report = determine(arguments.output, source=arguments.source, input=arguments.input,
                           crop=crop, zoom=arguments.zoom)  # fmt: skip
        print(json.dumps(report))
        if arguments.json is not None:
            write_private_text(arguments.json, json.dumps(report, indent=1) + "\n")
        return 0
    return verify(arguments.receipt)


if __name__ == "__main__":
    sys.exit(main())
