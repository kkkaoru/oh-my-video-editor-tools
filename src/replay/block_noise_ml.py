"""Dedicated compression-artifact model for block-noise reduction.

Uses the MIT-licensed Remaster DRUNet student ONNX (seantempesta/remaster-drunet)
through the isolated inference environment ``edits/.venv-block-noise``.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import subprocess
import urllib.request
from pathlib import Path

import numpy as np
import numpy.typing as npt

MODEL_URL = (
    "https://huggingface.co/seantempesta/remaster-drunet/resolve/main/drunet_student.onnx"
)
MODEL_SHA256 = "b366ac68ed8e30a5d5a4db7776219ea3bd72929a81a53ef3b6f7e8fd0703206a"
MODEL_PATH = Path("edits/models/remaster-drunet-student/drunet_student.onnx")
PYTHON_PATH = Path("edits/.venv-block-noise/bin/python")


def digest(path: Path) -> str:
    hasher = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def acquire(destination: Path = MODEL_PATH, url: str = MODEL_URL) -> Path:
    """Download, verify and atomically install the pinned ONNX model."""
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.is_file() and digest(destination) == MODEL_SHA256:
        return destination
    partial = destination.with_suffix(destination.suffix + ".partial")
    partial.unlink(missing_ok=True)
    try:
        with urllib.request.urlopen(url, timeout=120) as response:
            with partial.open("wb") as handle:
                shutil.copyfileobj(response, handle)
        found = digest(partial)
        if found != MODEL_SHA256:
            raise RuntimeError(f"model SHA-256 mismatch: {found}")
        partial.replace(destination)
    finally:
        partial.unlink(missing_ok=True)
    return destination


def probe(path: Path, ffmpeg: str = "ffmpeg") -> tuple[int, int, str]:
    ffprobe = str(Path(ffmpeg).with_name("ffprobe"))
    run = subprocess.run(
        [ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries",
         "stream=width,height,r_frame_rate", "-of", "json", str(path)],
        capture_output=True, text=True, check=True,
    )
    stream = json.loads(run.stdout)["streams"][0]
    return int(stream["width"]), int(stream["height"]), str(stream["r_frame_rate"])


def enhance(input_path: Path, output_path: Path, *, model: Path = MODEL_PATH,
            ffmpeg: str = "ffmpeg") -> dict[str, object]:
    """Run DRUNet on every RGB frame, padding to a multiple of 8 for the U-Net."""
    if digest(model) != MODEL_SHA256:
        raise RuntimeError(f"{model} does not match the pinned model")
    import onnxruntime as ort

    width, height, fps = probe(input_path, ffmpeg)
    pad_w, pad_h = (-width) % 8, (-height) % 8
    session = ort.InferenceSession(str(model), providers=["CPUExecutionProvider"])
    model_input = session.get_inputs()[0]
    input_name = model_input.name
    input_dtype = np.float16 if "float16" in model_input.type else np.float32
    output_path.parent.mkdir(parents=True, exist_ok=True)
    decoder = subprocess.Popen(
        [ffmpeg, "-nostdin", "-v", "error", "-i", str(input_path),
         "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    assert decoder.stdout is not None
    encoder = subprocess.Popen(
        [ffmpeg, "-nostdin", "-y", "-v", "error", "-f", "rawvideo",
         "-pix_fmt", "rgb24", "-s", f"{width}x{height}", "-r", fps, "-i", "-",
         "-an", "-c:v", "libx264", "-preset", "veryfast", "-crf", "16",
         "-pix_fmt", "yuv420p", "-movflags", "+faststart", str(output_path)],
        stdin=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    assert encoder.stdin is not None
    frame_bytes = width * height * 3
    frames = 0
    try:
        while True:
            raw = decoder.stdout.read(frame_bytes)
            if len(raw) < frame_bytes:
                break
            frame = np.frombuffer(raw, np.uint8).reshape(height, width, 3)
            padded = np.pad(frame, ((0, pad_h), (0, pad_w), (0, 0)), mode="edge")
            tensor = (
                padded.astype(input_dtype) / input_dtype(255.0)
            ).transpose(2, 0, 1)[None, ...]
            restored = session.run(None, {input_name: tensor})[0]
            result = np.clip(restored[0].astype(np.float32).transpose(1, 2, 0), 0.0, 1.0)
            pixels = np.floor(result * 255.0 + 0.5).astype(np.uint8)[:height, :width]
            encoder.stdin.write(pixels.tobytes())
            frames += 1
    finally:
        decoder.stdout.close()
        decoder.wait(timeout=30)
        encoder.stdin.close()
        error = encoder.stderr.read().decode() if encoder.stderr is not None else ""
        if encoder.stderr is not None:
            encoder.stderr.close()
        code = encoder.wait(timeout=120)
    if frames == 0 or code != 0:
        output_path.unlink(missing_ok=True)
        raise RuntimeError(f"DRUNet encode failed: {error.strip()}")
    return {"output": str(output_path), "frames": frames, "width": width,
            "height": height, "modelSha256": MODEL_SHA256}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m replay.block_noise_ml")
    commands = parser.add_subparsers(dest="command", required=True)
    acquire_command = commands.add_parser("acquire")
    acquire_command.add_argument("--destination", type=Path, default=MODEL_PATH)
    enhance_command = commands.add_parser("enhance")
    enhance_command.add_argument("input", type=Path)
    enhance_command.add_argument("output", type=Path)
    enhance_command.add_argument("--model", type=Path, default=MODEL_PATH)
    arguments = parser.parse_args(argv)
    if arguments.command == "acquire":
        print(acquire(arguments.destination))
        return 0
    print(json.dumps(enhance(arguments.input, arguments.output, model=arguments.model)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
