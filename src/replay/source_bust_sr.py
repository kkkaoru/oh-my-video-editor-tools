"""Character-only AI super-resolution for game-screen bust layouts on Apple Silicon (ANE + GPU).

Applied before compositing in ``replay.source_bust`` (user, 2026-12-14: enhance only the bust
character region to high quality first, then compose the game layout). Upscaling only the
character's bounding crop rather than the whole 1080x1920 canvas keeps compute proportional to
the character's pixels while sharpening line art, eyes, and hair edges cleanly for half-screen
presentation.

Uses the pinned Real-ESRGAN ``realesr-animevideov3`` (``SRVGGNetCompact``, x4) weights via two
local Apple Silicon engines running in parallel (no Colab dependency):

- Core ML on the Apple Neural Engine (``ane``) in a spawned worker process exchanging frames over
  ``SharedMemory`` so Core ML's GIL hold never stalls the GPU or FFmpeg pipes.
- PyTorch on Apple Silicon Metal (``gpu``) in channels-last float16 with the fused Metal
  ``TAIL_SHADER`` from ``replay.face_columns_sr`` (pixel-shuffle, residual add, clamp, and
  antialiased bicubic downsampling straight to uint8 without materializing the x4 tensor).

Consecutive byte-identical character frames reuse the previous enhanced output at zero inference
cost without skipping or shifting any frame.
"""

from __future__ import annotations

import argparse
import importlib
import json
import math
import multiprocessing
import os
import queue
import subprocess
import sys
import threading
import time
from collections.abc import Callable, Iterable, Iterator, Sequence
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass
from fractions import Fraction
from multiprocessing.connection import Connection, wait
from multiprocessing.shared_memory import SharedMemory
from pathlib import Path
from types import ModuleType

import numpy as np
import numpy.typing as npt

from replay import face_columns_sr as fcs
from replay.core import ReplayError
from replay.recordings import record
from replay.source_lead_in import COLOUR, sha256

Pixels = npt.NDArray[np.uint8]
Matrix = npt.NDArray[np.float32]
Engine = Callable[[Pixels], Pixels]  # (1, H, W, 3) crop -> (1, PH, PW, 3) enhanced

MODEL_PATH = Path("edits/models/realesr-animevideov3/realesr-animevideov3.pth")
PYTHON_PATH = Path("edits/.venv-face-sr/bin/python")
BUILD = 1
IN_FLIGHT = 16
LOCAL_ENGINES = "ane,gpu"
ENGINES = ("ane", "gpu")
MOVIE = "character-sr.mp4"
RECORD = "character-sr.json"
CRF = "14"
PRESET = "veryfast"
PROGRESS_INTERVAL = 5.0
JOB_KEYS = frozenset({
    "source", "output", "crop", "size", "fps", "timeBase", "frames", "model", "ffmpeg", "colour",
})  # fmt: skip


@dataclass(frozen=True, slots=True)
class RowTile:
    """One horizontal tile of a character crop and the output rows it produces."""

    start: int  # first input row
    height: int  # input rows fed to the model
    out_start: int  # first output row produced
    out_rows: int  # output rows produced


@dataclass(frozen=True, slots=True)
class Job:
    """Validated parameters for enhancing one character crop stream."""

    source: Path
    output: Path
    crop: tuple[int, int, int, int]  # x, y, width, height in source pixels
    size: tuple[int, int]  # target width, height on the portrait canvas
    fps: str
    time_base: str
    frames: int
    model: Path
    ffmpeg: str
    colour: tuple[str, ...]

    @property
    def in_shape(self) -> tuple[int, int, int, int]:
        return (1, self.crop[3], self.crop[2], 3)

    @property
    def out_shape(self) -> tuple[int, int, int, int]:
        return (1, self.size[1], self.size[0], 3)


def positive_int(value: object, name: str) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or value < 1:
        raise ReplayError(f"{name} must be a positive integer")
    return value


def non_negative_int(value: object, name: str) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        raise ReplayError(f"{name} must be a non-negative integer")
    return value


def rect4(value: object, name: str) -> tuple[int, int, int, int]:
    if not isinstance(value, list) or len(value) != 4:
        raise ReplayError(f"{name} must be [x, y, width, height]")
    return (
        non_negative_int(value[0], f"{name}[0]"),
        non_negative_int(value[1], f"{name}[1]"),
        positive_int(value[2], f"{name}[2]"),
        positive_int(value[3], f"{name}[3]"),
    )


def pair2(value: object, name: str) -> tuple[int, int]:
    if not isinstance(value, list) or len(value) != 2:
        raise ReplayError(f"{name} must be [width, height]")
    return (positive_int(value[0], f"{name}[0]"), positive_int(value[1], f"{name}[1]"))


def load_job(path: Path) -> Job:
    """Read and validate a character SR job JSON."""
    raw = record(json.loads(path.read_text(encoding="utf-8")))
    if set(raw) != JOB_KEYS:
        raise ReplayError(f"A bust SR job requires exactly {', '.join(sorted(JOB_KEYS))}")
    colour_raw = raw["colour"]
    if not isinstance(colour_raw, list) or not all(isinstance(item, str) for item in colour_raw):
        raise ReplayError("colour must be a list of FFmpeg option strings")
    return Job(
        source=Path(str(raw["source"])),
        output=Path(str(raw["output"])),
        crop=rect4(raw["crop"], "crop"),
        size=pair2(raw["size"], "size"),
        fps=str(raw["fps"]),
        time_base=str(raw["timeBase"]),
        frames=positive_int(raw["frames"], "frames"),
        model=Path(str(raw["model"])),
        ffmpeg=str(raw["ffmpeg"]),
        colour=tuple(colour_raw),
    )


def available(checkout: Path) -> tuple[Path, Path] | None:
    """Return ``(python, model)`` when the local face-SR runtime and pinned weights are ready."""
    python = checkout / PYTHON_PATH
    model = checkout / MODEL_PATH
    if not python.is_file() or not model.is_file():
        return None
    return python, model


def tile_plan(
    height: int,
    out_height: int,
    rows: Matrix,
    *,
    max_tile: int = fcs.MAX_TILE,
) -> list[RowTile]:
    """Partition ``height`` -> ``out_height`` into row tiles fitting ``max_tile`` with ``REACH``.

    When ``height <= max_tile``, a single tile covers the entire crop with zero seam overhead.
    Otherwise splits ``out_height`` into the fewest contiguous bands whose required source rows
    plus ``REACH`` convolution margin on each side fit within ``max_tile``.
    """
    if height < 2 or out_height < 2:
        raise ReplayError(f"Invalid tile heights {height} -> {out_height}")
    if rows.shape != (out_height, fcs.SCALE * height):
        raise ReplayError(
            f"Resize matrix shape {rows.shape} does not match ({out_height}, {fcs.SCALE * height})"
        )
    if height <= max_tile:
        return [RowTile(start=0, height=height, out_start=0, out_rows=out_height)]
    for count in range(2, out_height + 1):
        base, extra = divmod(out_height, count)
        tiles: list[RowTile] = []
        cursor = 0
        fits = True
        for index in range(count):
            out_rows = base + (1 if index < extra else 0)
            band = rows[cursor : cursor + out_rows]
            used = np.flatnonzero(np.any(band != 0, axis=0))
            if used.size == 0:
                fits = False
                break
            first_src = max(0, int(used[0]) // fcs.SCALE - fcs.REACH)
            last_src = min(height, int(used[-1]) // fcs.SCALE + 1 + fcs.REACH)
            tile_h = last_src - first_src
            if tile_h > max_tile:
                fits = False
                break
            tiles.append(
                RowTile(start=first_src, height=tile_h, out_start=cursor, out_rows=out_rows)
            )
            cursor += out_rows
        if fits:
            return tiles
    raise ReplayError(f"No row tiles fit {height} -> {out_height} within {max_tile} rows")


def bands(rows: Matrix, tiles: Sequence[RowTile]) -> list[Matrix]:
    """Slice each tile's exact row-resize submatrix and verify zero weight leak."""
    found: list[Matrix] = []
    for index, tile in enumerate(tiles):
        wanted = rows[tile.out_start : tile.out_start + tile.out_rows]
        band = wanted[:, fcs.SCALE * tile.start : fcs.SCALE * (tile.start + tile.height)]
        if float(np.abs(wanted).sum() - np.abs(band).sum()) > fcs.BAND_LEAK:
            raise ReplayError(f"Tile {index}'s resize reaches outside the tile")
        found.append(np.ascontiguousarray(band, np.float32))
    return found


def weights(torch: ModuleType, model: Path) -> dict[str, npt.NDArray[np.float32]]:
    """Verify the pinned SHA-256 and load ``SRVGGNetCompact`` weights onto CPU."""
    if fcs.digest(model) != fcs.MODEL_SHA256:
        raise ReplayError(f"{model} does not match its pinned SHA-256")
    loaded = torch.load(str(model), map_location="cpu", weights_only=True)
    params = record(record(loaded)["params"])
    found = {
        str(key): np.asarray(torch.Tensor.numpy(value), np.float32) for key, value in params.items()
    }
    if set(found) != fcs.TENSORS:
        raise ReplayError("The model is not SRVGGNetCompact with 18 convolutions")
    return found


def tensors_of(torch: ModuleType, job: Job) -> dict[str, npt.NDArray[np.float32]]:
    """Load model weights plus exact antialiased bicubic row/column resize matrices."""
    tensors = weights(torch, job.model)
    tensors["rows"] = fcs.resize_matrix(torch, fcs.SCALE * job.crop[3], job.size[1])
    tensors["cols"] = fcs.resize_matrix(torch, fcs.SCALE * job.crop[2], job.size[0])
    return tensors


def gpu_engine(
    torch: ModuleType, tensors: dict[str, npt.NDArray[np.float32]], job: Job
) -> Engine:  # pragma: no cover - requires MPS Metal runtime
    """Run x4 SRVGGNetCompact in channels-last float16 on MPS with fused Metal tail resize."""
    where = torch.device("mps")
    last = torch.channels_last
    kernels = torch.mps.compile_shader(fcs.TAIL_SHADER)

    def as_half(values: Matrix) -> object:
        tensor = torch.from_numpy(np.ascontiguousarray(values)).to(where).half()
        return tensor.contiguous(memory_format=last) if values.ndim == 4 else tensor

    def on_gpu(values: npt.NDArray[np.float32] | npt.NDArray[np.int32]) -> object:
        return torch.from_numpy(values).to(where)

    params = {key: as_half(tensors[key]) for key in fcs.TENSORS}
    col_taps, row_taps = fcs.taps(tensors["cols"]), fcs.taps(tensors["rows"])
    in_w, in_h = job.crop[2], job.crop[3]
    out_w, out_h = job.size
    dims = on_gpu(
        np.array([in_h, in_w, out_w, col_taps[0].shape[1], out_h, row_taps[0].shape[1]], np.int32)
    )
    col_weights, col_firsts = on_gpu(col_taps[0]), on_gpu(col_taps[1])
    row_weights, row_firsts = on_gpu(row_taps[0]), on_gpu(row_taps[1])
    col_grid = (out_w, fcs.SCALE * in_h, 3)
    row_grid = (out_w, out_h, 3)
    functional = torch.nn.functional

    def run(crop: Pixels) -> Pixels:
        with torch.inference_mode():
            bytes_in = torch.from_numpy(np.ascontiguousarray(crop)).to(where)
            x = bytes_in.permute(0, 3, 1, 2).half().contiguous(memory_format=last) / 255
            out = x
            for layer in range(0, fcs.LAYERS, 2):
                out = functional.conv2d(
                    out,
                    params[f"body.{layer}.weight"],
                    params[f"body.{layer}.bias"],
                    padding=1,
                )
                if layer < fcs.LAYERS - 1:
                    out = functional.prelu(out, params[f"body.{layer + 1}.weight"])
            out = out.contiguous(memory_format=last)
            narrow = torch.empty((1, 3, fcs.SCALE * in_h, out_w), dtype=torch.float16, device=where)
            kernels.columns(
                out,
                bytes_in,
                col_weights,
                col_firsts,
                narrow,
                dims,
                threads=col_grid,
                group_size=fcs.GROUP,
            )
            pixels = torch.empty(job.out_shape, dtype=torch.uint8, device=where)
            kernels.rows(
                narrow,
                row_weights,
                row_firsts,
                pixels,
                dims,
                threads=row_grid,
                group_size=fcs.GROUP,
            )
            return np.asarray(pixels.cpu().numpy(), np.uint8)

    return run


def program(
    mb: ModuleType,
    fp16: object,
    tensors: dict[str, npt.NDArray[np.float32]],
    job: Job,
    target: object,
) -> object:  # pragma: no cover - requires coremltools MIL builder
    """Build Core ML MIL program mapping (1, H, W, 3) 0..255 -> (1, PH, PW, 3) + 0.5."""
    in_w, in_h = job.crop[2], job.crop[3]
    out_w, out_h = job.size
    tiles = tile_plan(in_h, out_h, tensors["rows"])
    tile_bands = bands(tensors["rows"], tiles)
    cols = np.ascontiguousarray(tensors["cols"].T).astype(np.float16)
    half = np.float16

    def weight(layer: int) -> npt.NDArray[np.float16]:
        return (tensors[f"body.{layer}.weight"] * fcs.LAYER_SCALE.get(layer, 1.0)).astype(half)

    def bias(layer: int) -> npt.NDArray[np.float16]:
        scale = fcs.LAYER_SCALE[layer] if layer == fcs.LAYERS - 1 else 1.0
        return (tensors[f"body.{layer}.bias"] * scale).astype(half)

    spec = mb.TensorSpec(shape=job.in_shape, dtype=fp16)

    def run_net(tensor: object) -> object:
        out = tensor
        for layer in range(0, fcs.LAYERS, 2):
            out = mb.conv(
                x=out,
                weight=weight(layer),
                bias=bias(layer),
                pad_type="custom",
                pad=[1, 1, 1, 1],
            )
            if layer < fcs.LAYERS - 1:
                out = mb.prelu(x=out, alpha=tensors[f"body.{layer + 1}.weight"].astype(half))
        out = mb.pixel_shuffle(x=out, upscale_factor=fcs.SCALE)
        base = mb.upsample_nearest_neighbor(
            x=tensor, scale_factor_height=fcs.SCALE, scale_factor_width=fcs.SCALE
        )
        return mb.clip(x=mb.add(x=out, y=base), alpha=half(0), beta=half(255))

    def body(x: object) -> object:
        x = mb.transpose(x=x, perm=[0, 3, 1, 2])
        if len(tiles) == 1:
            big = run_net(x)
            narrow = mb.matmul(x=big, y=cols)
            turned = mb.transpose(x=narrow, perm=[0, 1, 3, 2])
            band = np.ascontiguousarray(tile_bands[0].T).astype(half)
            small = mb.transpose(x=mb.matmul(x=turned, y=band), perm=[0, 3, 2, 1])
        else:
            outputs = []
            for k, tile in enumerate(tiles):
                part = mb.slice_by_index(
                    x=x,
                    begin=[0, 0, tile.start, 0],
                    end=[1, 3, tile.start + tile.height, in_w],
                )
                big = run_net(part)
                narrow = mb.matmul(x=big, y=cols)
                turned = mb.transpose(x=narrow, perm=[0, 1, 3, 2])
                band = np.ascontiguousarray(tile_bands[k].T).astype(half)
                outputs.append(mb.matmul(x=turned, y=band))
            small = mb.transpose(x=mb.concat(values=outputs, axis=3), perm=[0, 3, 2, 1])
        clipped = mb.clip(x=small, alpha=half(0), beta=half(255))
        return mb.add(x=clipped, y=half(0.5), name="frame")

    return mb.program(input_specs=[spec], opset_version=target)(body)


def ane_engine(
    job: Job, tensors: dict[str, npt.NDArray[np.float32]]
) -> Engine:  # pragma: no cover - requires Core ML ANE runtime
    """Compile once and load the cached Core ML ANE program for ``job``'s crop -> target shape."""
    ct = importlib.import_module("coremltools")
    in_w, in_h = job.crop[2], job.crop[3]
    out_w, out_h = job.size
    name = f"bust-v{BUILD}-{in_h}x{in_w}-to-{out_h}x{out_w}-{fcs.MODEL_SHA256[:12]}.mlpackage"
    package = job.model.with_name(name)
    if not package.exists():
        mil = importlib.import_module("coremltools.converters.mil")
        types = importlib.import_module("coremltools.converters.mil.mil.types")
        built = program(mil.Builder, types.fp16, tensors, job, ct.target.macOS15)
        model = ct.convert(
            built,
            convert_to="mlprogram",
            compute_precision=ct.precision.FLOAT16,
            minimum_deployment_target=ct.target.macOS15,
            outputs=[ct.TensorType(name="frame", dtype=np.float16)],
        )
        partial = package.with_name(f"partial-{os.getpid()}-{name}")
        model.save(str(partial))
        try:
            partial.replace(package)
        except OSError:
            if not package.exists():
                raise
    loaded = ct.models.MLModel(str(package), compute_units=ct.ComputeUnit.CPU_AND_NE)

    def run(crop: Pixels) -> Pixels:
        found = loaded.predict({"x": crop.astype(np.float16)})["frame"]
        return np.asarray(found, np.float16).astype(np.uint8)

    return run


def view(memory: SharedMemory, shape: tuple[int, ...]) -> Pixels:
    return np.ndarray(shape, np.uint8, memory.buf)


def serve(
    job: Job, names: Sequence[str], channel: Connection
) -> None:  # pragma: no cover - spawned worker process
    """Core ML ANE loop in its own process so predict() never blocks the parent's GIL."""
    inputs, outputs = (SharedMemory(name=name) for name in names)
    try:
        engine = ane_engine(job, tensors_of(importlib.import_module("torch"), job))
        channel.send(True)
        while True:
            channel.recv()
            view(outputs, job.out_shape)[:] = engine(view(inputs, job.in_shape))
            channel.send(True)
    except (EOFError, BrokenPipeError):
        return
    except Exception as error:
        try:
            channel.send(f"{type(error).__name__}: {error}")
        except (EOFError, BrokenPipeError):
            return


def answer(channel: Connection, sentinel: int) -> None:
    if channel not in wait([channel, sentinel]):
        raise ReplayError("The Neural Engine process ended")
    try:
        reply = channel.recv()
    except EOFError as error:
        raise ReplayError("The Neural Engine process ended") from error
    if reply is not True:
        raise ReplayError(f"The Neural Engine failed: {reply}")


@contextmanager
def ane_process(job: Job) -> Iterator[Engine]:  # pragma: no cover - spawned Core ML worker
    """Run ``ane_engine`` in a spawned process communicating via shared memory."""
    context = multiprocessing.get_context("spawn")
    shapes = job.in_shape, job.out_shape
    memories = [SharedMemory(create=True, size=math.prod(shape)) for shape in shapes]
    parent, child = context.Pipe()
    worker = context.Process(
        target=serve,
        daemon=True,
        args=(job, [memory.name for memory in memories], child),
    )
    try:
        worker.start()
        child.close()
        answer(parent, worker.sentinel)

        def run(crop: Pixels) -> Pixels:
            view(memories[0], shapes[0])[:] = crop
            parent.send(True)
            answer(parent, worker.sentinel)
            return view(memories[1], shapes[1]).copy()

        yield run
    finally:
        parent.close()
        if worker.pid is not None:
            worker.join()
        for memory in memories:
            memory.close()
            memory.unlink()


@contextmanager
def engines(job: Job, names: Sequence[str]) -> Iterator[list[Engine]]:  # pragma: no cover
    with ExitStack() as stack:
        built: list[Engine] = []
        torch_mod: ModuleType | None = None
        tensors: dict[str, npt.NDArray[np.float32]] | None = None
        for name in names:
            if name == "ane":
                built.append(stack.enter_context(ane_process(job)))
            elif name == "gpu":
                if torch_mod is None:
                    torch_mod = importlib.import_module("torch")
                    tensors = tensors_of(torch_mod, job)
                assert tensors is not None
                built.append(gpu_engine(torch_mod, tensors, job))
            else:
                raise ReplayError(f"Unknown bust SR engine {name!r}")
        yield built


def decode_command(job: Job) -> list[str]:
    """FFmpeg command streaming cropped RGB24 character frames in exact source frame order."""
    crop_x, crop_y, crop_w, crop_h = job.crop
    return [
        job.ffmpeg,
        "-v",
        "error",
        "-nostdin",
        "-i",
        str(job.source),
        "-vf",
        f"crop={crop_w}:{crop_h}:{crop_x}:{crop_y}",
        "-fps_mode",
        "passthrough",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "rgb24",
        "-",
    ]


def encode_command(job: Job, target: Path) -> list[str]:
    """FFmpeg command encoding enhanced RGB24 frames into a near-lossless H.264 intermediate."""
    out_w, out_h = job.size
    return [
        job.ffmpeg,
        "-v",
        "error",
        "-nostdin",
        "-y",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "rgb24",
        "-s",
        f"{out_w}x{out_h}",
        "-r",
        job.fps,
        "-i",
        "-",
        "-enc_time_base",
        str(Fraction(job.time_base)),
        "-c:v",
        "libx264",
        "-crf",
        CRF,
        "-preset",
        PRESET,
        "-pix_fmt",
        "yuv420p",
        *job.colour,
        str(target),
    ]


def iter_crops(job: Job) -> Iterator[Pixels]:
    """Stream cropped ``(1, H, W, 3)`` RGB24 frames from ``job.source``."""
    frame_bytes = math.prod(job.in_shape)
    process = subprocess.Popen(
        decode_command(job),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        stdin=subprocess.DEVNULL,
    )
    assert process.stdout is not None
    try:
        while True:
            buf = process.stdout.read(frame_bytes)
            if len(buf) < frame_bytes:
                break
            yield np.frombuffer(buf, dtype=np.uint8).reshape(job.in_shape).copy()
    finally:
        process.stdout.close()
        stderr = process.stderr.read().decode("utf-8", errors="replace") if process.stderr else ""
        if process.stderr is not None:
            process.stderr.close()
        code = process.wait(timeout=60)
        if code != 0:
            raise ReplayError(f"Character SR decode failed ({code}): {stderr.strip()}")


def upscale_frames(
    frames: Iterable[Pixels],
    expected_frames: int,
    engine_list: Sequence[Engine],
    write: Callable[[bytes], object],
    *,
    progress: Callable[[int, int, int, float], None] | None = None,
) -> tuple[int, int]:
    """Enhance every frame across ``engine_list`` in order; reuse exact consecutive duplicates.

    Returns ``(total_written, reused_exact)``.
    """
    if not engine_list:
        raise ReplayError("At least one SR engine is required")
    todo: queue.Queue[tuple[int, Pixels] | None] = queue.Queue()
    done: dict[int, Pixels] = {}
    reused_from: dict[int, int] = {}
    failures: list[BaseException] = []
    ready = threading.Condition()
    slots = threading.Semaphore(IN_FLIGHT)
    reused_count = 0

    def fail(error: BaseException) -> None:
        with ready:
            failures.append(error)
            ready.notify_all()

    def work(engine: Engine) -> None:
        while (item := todo.get()) is not None:
            index, crop = item
            try:
                enhanced = engine(crop)
            except Exception as error:
                fail(error)
                return
            with ready:
                done[index] = enhanced
                ready.notify_all()

    def feed() -> None:
        nonlocal reused_count
        count = 0
        previous_bytes: bytes | None = None
        previous_index = -1
        try:
            for index, crop in enumerate(frames):
                count = index + 1
                slots.acquire()
                raw = crop.tobytes()
                if previous_bytes is not None and raw == previous_bytes:
                    reused_count += 1
                    with ready:
                        reused_from[index] = previous_index
                        ready.notify_all()
                else:
                    previous_bytes = raw
                    previous_index = index
                    todo.put((index, crop))
        except Exception as error:
            fail(error)
        if count != expected_frames:
            fail(ReplayError(f"Character SR decoded {count} of {expected_frames} frames"))
        for _ in engine_list:
            todo.put(None)

    threads = [threading.Thread(target=work, args=(eng,), daemon=True) for eng in engine_list]
    threads.append(threading.Thread(target=feed, daemon=True))
    for thread in threads:
        thread.start()

    last_written: Pixels | None = None
    started = time.monotonic()
    last_log = started

    def arrived(idx: int) -> Callable[[], bool]:
        return lambda: idx in done or idx in reused_from or bool(failures)

    for index in range(expected_frames):
        with ready:
            ready.wait_for(arrived(index))
            if failures:
                raise ReplayError("Character SR upscaling failed") from failures[0]
            if index in done:
                frame = done.pop(index)
                last_written = frame
            else:
                reused_from.pop(index)
                if last_written is None:
                    raise ReplayError(f"Missing reference frame for duplicate frame {index}")
                frame = last_written
        write(frame.tobytes())
        slots.release()
        now = time.monotonic()
        if progress is not None and (
            now - last_log >= PROGRESS_INTERVAL or index + 1 == expected_frames
        ):
            progress(index + 1, expected_frames, reused_count, now - started)
            last_log = now

    for thread in threads:
        thread.join(timeout=30)
    return expected_frames, reused_count


def run_job(job: Job, engine_names: Sequence[str]) -> tuple[int, int]:  # pragma: no cover
    """Decode, enhance via ``engine_names``, and atomically write ``job.output``."""
    job.output.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    partial = job.output.with_name(f"partial-{job.output.name}")
    partial.unlink(missing_ok=True)
    encoder = subprocess.Popen(
        encode_command(job, partial),
        stdin=subprocess.PIPE,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )
    assert encoder.stdin is not None

    def report(done_frames: int, total_frames: int, reused: int, elapsed: float) -> None:
        fps = done_frames / max(elapsed, 1e-6)
        eta = (total_frames - done_frames) / max(fps, 1e-6)
        pct = 100.0 * done_frames / total_frames
        print(
            f"[character-sr] {done_frames}/{total_frames} ({pct:.1f}%)"
            f" {fps:.1f} fps, reused={reused}, eta={eta / 60:.1f}m",
            file=sys.stderr,
            flush=True,
        )

    try:
        with engines(job, engine_names) as built:
            written, reused = upscale_frames(
                iter_crops(job),
                job.frames,
                built,
                encoder.stdin.write,
                progress=report,
            )
    except BaseException as exc:
        encoder.stdin.close()
        encoder.kill()
        stderr = encoder.stderr.read().decode("utf-8", errors="replace") if encoder.stderr else ""
        if encoder.stderr is not None:
            encoder.stderr.close()
        encoder.wait(timeout=30)
        partial.unlink(missing_ok=True)
        if stderr.strip() and isinstance(exc, BrokenPipeError):
            raise ReplayError(f"Character SR encode pipe broke: {stderr.strip()}") from exc
        raise
    encoder.stdin.close()
    stderr = encoder.stderr.read().decode("utf-8", errors="replace") if encoder.stderr else ""
    if encoder.stderr is not None:
        encoder.stderr.close()
    code = encoder.wait(timeout=300)
    if code != 0:
        partial.unlink(missing_ok=True)
        raise ReplayError(f"Character SR encode failed ({code}): {stderr.strip()}")
    partial.replace(job.output)
    return written, reused


def colour_arguments(stream: dict[str, object]) -> list[str]:
    return [
        argument
        for key, option in COLOUR
        if isinstance(stream.get(key), str) and stream[key] != "unknown"
        for argument in (option, str(stream[key]))
    ]


def receipt_matches(
    receipt_path: Path,
    output: Path,
    *,
    source: Path,
    crop: tuple[int, int, int, int],
    size: tuple[int, int],
    frames: int,
    model_sha256: str,
) -> bool:
    """Whether an already-rendered ``character-sr.mp4`` matches every input and hash."""
    if not receipt_path.is_file() or not output.is_file():
        return False
    recorded = record(json.loads(receipt_path.read_text(encoding="utf-8")))
    return (
        recorded.get("source") == str(source)
        and recorded.get("sourceSize") == source.stat().st_size
        and recorded.get("crop") == list(crop)
        and recorded.get("size") == list(size)
        and recorded.get("frames") == frames
        and recorded.get("modelSha256") == model_sha256
        and recorded.get("outputSHA256") == sha256(output)
    )


def enhance_character(
    source: Path,
    directory: Path,
    crop: tuple[int, int, int, int],
    size: tuple[int, int],
    stream: dict[str, object],
    *,
    frames: int,
    ffmpeg: str,
    python: Path,
    model: Path,
    checkout: Path,
    engine_names: str = LOCAL_ENGINES,
) -> Path:
    """Produce (or reuse) ``directory/character-sr.mp4`` using ``edits/.venv-face-sr``."""
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    output = directory / MOVIE
    receipt = directory / RECORD
    if receipt_matches(
        receipt,
        output,
        source=source,
        crop=crop,
        size=size,
        frames=frames,
        model_sha256=fcs.MODEL_SHA256,
    ):
        return output
    job_path = directory / "character-sr-job.json"
    job_data = {
        "source": str(source),
        "output": str(output),
        "crop": list(crop),
        "size": list(size),
        "fps": str(stream["r_frame_rate"]),
        "timeBase": str(Fraction(str(stream["time_base"]))),
        "frames": frames,
        "model": str(model),
        "ffmpeg": ffmpeg,
        "colour": colour_arguments(stream),
    }
    job_path.write_text(json.dumps(job_data, indent=2) + "\n", encoding="utf-8")
    env = {**os.environ, "PYTHONPATH": str(checkout / "src")}
    try:
        subprocess.run(
            [
                str(python),
                "-B",
                "-m",
                "replay.source_bust_sr",
                str(job_path),
                "--engines",
                engine_names,
            ],
            check=True,
            env=env,
            stdin=subprocess.DEVNULL,
        )
    finally:
        job_path.unlink(missing_ok=True)
    receipt.write_text(
        json.dumps(
            {
                "source": str(source),
                "sourceSize": source.stat().st_size,
                "crop": list(crop),
                "size": list(size),
                "frames": frames,
                "model": str(model),
                "modelSha256": fcs.MODEL_SHA256,
                "engines": engine_names,
                "outputSHA256": sha256(output),
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )
    return output


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m replay.source_bust_sr")
    parser.add_argument("job", type=Path)
    parser.add_argument("--engines", default=LOCAL_ENGINES)
    arguments = parser.parse_args(argv)
    names = [name.strip() for name in arguments.engines.split(",") if name.strip()]
    if not names or not set(names) <= set(ENGINES):
        raise ReplayError(f"--engines takes a comma-separated subset of {', '.join(ENGINES)}")
    job = load_job(arguments.job)
    run_job(job, names)
    return 0


if __name__ == "__main__":  # pragma: no cover
    raise SystemExit(main())
