"""Bounded, fingerprint-bound local word recognition for any prepared recording.

Produces unreviewed evidence, not an edited delivery. Recognition clocks describe
continuous input PCM; project them through source frame clocks separately.
"""

import argparse
import json
import os
import subprocess
import sys
import wave
from hashlib import file_digest
from pathlib import Path

import numpy as np
from numpy.typing import NDArray

from replay.asr_runtime import ASRDevice, WhisperRuntime, validate_cpu_paths
from replay.caption_io import mlx_groups
from replay.core import ReplayError

MAX_SAMPLES = 60 * 16000
# User-selected full large-v3 MLX model; never substitute turbo or Core ML assets.
DEFAULT_MODEL = Path("edits/models/mlx-whisper-large-v3/49e6aa286ad60c14352c404340ded53710378a11")
DEFAULT_WEIGHTS_SHA256 = "05ff791ce3630fae47e7c51004e9666204d786246ec07cac6110af768099b40d"
DEFAULT_CONFIG_SHA256 = "34982ce6ae286095000f82ae9583b3431639e8b092bf60c961f203745e6500e3"

# Cohere transcribe 2.0 is the default: it hears dialogue better than large-v3 on this material
# (measured 2026-12-10/11). It needs mlx-audio>=0.6.10, so it runs in its own environment and the
# main one keeps its locked mlx-audio. Parakeet and the MLX Whisper models stay selectable.
COHERE = "cohere"
PARAKEET = "parakeet"
WHISPER = "whisper"
ENGINES = (COHERE, PARAKEET, WHISPER)
COHERE_MODEL = Path("edits/models/cohere-transcribe-2.0")
COHERE_PYTHON = Path("edits/.venv-cohere/bin/python")
PARAKEET_MODEL = Path("edits/models/parakeet-ja-dialogue/parakeet-ja-dialogue-q8_0.gguf")
SIDE_TIMEOUT_SECONDS = 3600


def default_model(engine: str = COHERE) -> Path:
    """The pinned local model a newly added engine runs; an explicit ``model`` overrides it."""
    return {COHERE: COHERE_MODEL, PARAKEET: PARAKEET_MODEL, WHISPER: DEFAULT_MODEL}[engine]


def fingerprint(path: Path) -> str:
    if path.is_symlink() or not path.is_file():
        raise ReplayError("Expected a regular local input file")
    with path.open("rb") as stream:
        return file_digest(stream, "sha256").hexdigest()


def pcm_audio(path: Path) -> NDArray[np.float32]:
    """Read exact mono PCM16/16kHz samples without a decoder or timeline adjustment."""
    with wave.open(str(path), "rb") as stream:
        count = stream.getnframes()
        if (
            stream.getnchannels() != 1
            or stream.getsampwidth() != 2
            or stream.getframerate() != 16000
            or stream.getcomptype() != "NONE"
            or not 0 < count <= MAX_SAMPLES
        ):
            raise ReplayError("Expected at most 60 seconds of mono PCM16/16kHz WAV")
        payload = stream.readframes(count)
    if len(payload) != count * 2:
        raise ReplayError("Truncated recognition PCM")
    return np.frombuffer(payload, dtype="<i2").astype(np.float32) / np.float32(32768)


def transcribe_file(
    source: Path,
    *,
    model: Path,
    weights_sha256: str,
    config_sha256: str,
    output: Path,
    device: ASRDevice = ASRDevice.AUTO,
) -> Path:
    """Create a new evidence directory; never download a model or overwrite a run.

    Failed recognition/validation retains inputs and any raw prediction. Empty ASR
    is not evidence of silence. The caller supplies reviewed local model hashes.
    """
    runtime = WhisperRuntime(device)
    validate_cpu_paths(runtime.device, source, model, output)
    if not model.is_dir() or model.is_symlink():
        raise ReplayError("Expected an explicit local model directory")
    weights = [
        path for path in (model / "weights.npz", model / "weights.safetensors") if path.exists()
    ]
    if len(weights) != 1:
        raise ReplayError("Expected exactly one local model weights file")
    paths = (source, model / "config.json", weights[0])
    before = tuple(fingerprint(path) for path in paths)
    if before[1:] != (config_sha256, weights_sha256):
        raise ReplayError("Local recognition model fingerprint mismatch")
    samples = pcm_audio(source)
    output.mkdir(mode=0o700, parents=False)
    provenance = {
        "version": 1,
        "source": str(source.resolve()),
        "model": str(model.resolve()),
        "source_sha256": before[0],
        "config_sha256": config_sha256,
        "weights_sha256": weights_sha256,
        "sample_rate": 16000,
        "samples": len(samples),
        "clock": "continuous-input-pcm",
        "human_reviewed": False,
    }
    if device == ASRDevice.CPU:
        provenance["device"] = "cpu"
        provenance["dtype_contract"] = "provider-default-fp16-unchanged"
        provenance["runtime_sha256"] = fingerprint(Path(__file__).with_name("asr_runtime.py"))
    with (output / "inputs.json").open("x", encoding="utf-8") as stream:
        json.dump(provenance, stream, indent=2)
    result = runtime.predict(samples, model, evidence=output / "cpu-runtime")
    raw = output / "raw-transcript.json"
    with raw.open("x", encoding="utf-8") as stream:
        json.dump(result, stream, ensure_ascii=False, allow_nan=False)
    if tuple(fingerprint(path) for path in paths) != before:
        raise ReplayError("Recognition input changed during inference")
    groups = mlx_groups(result, duration=len(samples) / 16000)
    if not groups:
        raise ReplayError("Empty recognition does not prove absent speech")
    with (output / "validation.json").open("x", encoding="utf-8") as stream:
        json.dump(
            {
                "word_groups": len(groups),
                "unresolved_points": sum(group.start == group.end for group in groups),
                "human_reviewed": False,
                "source_clock_projected": False,
            },
            stream,
        )
    return raw


def side_transcribe(
    source: Path,
    *,
    engine: str = COHERE,
    model: Path | None = None,
    output: Path,
) -> Path:
    """Recognise ``source`` with an engine that owns its own environment and keep its words.

    Cohere and parakeet already carry word clocks, so the raw payload is kept as it came: no
    onset is interpolated here and no clock is projected. An empty recognition is not evidence
    of silence. Never downloads a model or overwrites a run.
    """
    if engine not in (COHERE, PARAKEET):
        raise ReplayError(f"Unknown side engine: {engine}")
    resolved = model or default_model(engine)
    if not resolved.is_dir() or resolved.is_symlink():
        raise ReplayError("Expected an explicit local model directory")
    samples = pcm_audio(source)
    output.mkdir(mode=0o700, parents=False)
    provenance = {
        "version": 1,
        "engine": engine,
        "source": str(source.resolve()),
        "model": str(resolved.resolve()),
        "source_sha256": fingerprint(source),
        "sample_rate": 16000,
        "samples": len(samples),
        "clock": "continuous-input-pcm",
        "human_reviewed": False,
        "source_clock_projected": False,
    }
    if engine == COHERE:
        provenance["environment"] = str(COHERE_PYTHON)
    with (output / "inputs.json").open("x", encoding="utf-8") as stream:
        json.dump(provenance, stream, indent=2)
    raw = output / "raw-transcript.json"
    if engine == COHERE:
        words = output / "cohere.words.json"
        _child(
            (
                str(COHERE_PYTHON),
                "-B",
                "-m",
                "replay.cohere_asr",
                str(source),
                str(output / "cohere.srt"),
                "--model",
                str(resolved),
                "--json",
                str(words),
            ),
            output / "cohere.log",
        )
        payload = json.loads(words.read_text(encoding="utf-8"))
        if not isinstance(payload, dict):
            raise ReplayError("Expected a cohere word payload")
        heard = payload.get("words")
        if not isinstance(heard, list) or not heard:
            raise ReplayError("Empty recognition does not prove absent speech")
        raw.write_text(json.dumps(payload, ensure_ascii=False, allow_nan=False), encoding="utf-8")
        groups = len(heard)
    else:
        _child(
            (
                sys.executable,
                "-B",
                "-m",
                "replay.parakeet_asr",
                str(source),
                str(raw),
                "--model",
                str(resolved),
            ),
            output / "parakeet.log",
        )
        result = json.loads(raw.read_text(encoding="utf-8"))
        groups = len(mlx_groups(result, duration=len(samples) / 16000))
        if not groups:
            raise ReplayError("Empty recognition does not prove absent speech")
    with (output / "validation.json").open("x", encoding="utf-8") as stream:
        json.dump(
            {
                "word_groups": groups,
                "human_reviewed": False,
                "source_clock_projected": False,
            },
            stream,
        )
    return raw


def _child(command: tuple[str, ...], log: Path) -> None:
    """Run one engine child; its own log is the only place its output goes.

    The side environment has no ``replay`` install, so this checkout's ``src`` is put on its
    path rather than copying modules into it."""
    env = {**os.environ, "PYTHONPATH": str(Path(__file__).resolve().parents[2] / "src")}
    with log.open("xb") as stream:
        finished = subprocess.run(
            command,
            stdin=subprocess.DEVNULL,
            stdout=stream,
            stderr=subprocess.STDOUT,
            timeout=SIDE_TIMEOUT_SECONDS,
            env=env,
            check=False,
        )
    if finished.returncode != 0:
        module = command[command.index("-m") + 1] if "-m" in command else command[0]
        raise ReplayError(f"{module} failed: see {log}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--engine", choices=list(ENGINES), default=COHERE)
    parser.add_argument(
        "--model",
        type=Path,
        help="Local model directory (default: the engine's pinned model)",
    )
    parser.add_argument("--weights-sha256", default=DEFAULT_WEIGHTS_SHA256)
    parser.add_argument("--config-sha256", default=DEFAULT_CONFIG_SHA256)
    parser.add_argument("--device", type=ASRDevice, choices=list(ASRDevice), default=ASRDevice.AUTO)
    args = parser.parse_args(argv)
    if args.engine != WHISPER:
        side_transcribe(args.source, engine=args.engine, model=args.model, output=args.output)
        return 0
    transcribe_file(
        args.source,
        model=args.model or default_model(WHISPER),
        weights_sha256=args.weights_sha256,
        config_sha256=args.config_sha256,
        output=args.output,
        device=args.device,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
