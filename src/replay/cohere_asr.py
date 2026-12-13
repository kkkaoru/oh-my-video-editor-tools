"""Cohere transcribe 2.0: Japanese speech to words that carry their own clocks.

Runs under its own environment (``edits/.venv-cohere``, ``mlx-audio>=0.6.10``): the main
environment pins ``mlx-audio`` 0.4.3 for roformer, which has no ``cohere_asr_v2``. Every word
comes back with a measured span, so caption timing is read rather than inferred — the SRT cues
this module writes feed the existing ``replay.caption_plan_srt`` mechanism unchanged.

The model's own chunking (35 s) overflows its CTC alignment head on dense speech
("Not enough audio frames for the transcript's CTC labels"), so audio is fed in shorter windows
cut at the quietest point near each boundary. A window that still overflows is reported, never
silently skipped.
"""

from __future__ import annotations

import argparse
import dataclasses
import importlib
import json
import sys
import time
import wave
from array import array
from collections.abc import Sequence
from pathlib import Path
from typing import Final

import numpy as np
import numpy.typing as npt

from replay import caption_linguistics
from replay.core import ReplayError

REPOSITORY: Final = "CohereLabs/cohere-transcribe-2.0"
MODEL: Final = Path("edits/models/cohere-transcribe-2.0")
RATE: Final = 16000
WINDOW: Final = 20.0
SEARCH: Final = 4.0
GAP: Final = 0.35  # a cue closes at a real pause
CHARS: Final = 16
SECONDS: Final = 2.5
STEP: Final = 0.1  # quietness is measured in tenths of a second
MIN_RETRY_WINDOW: Final = 6.0  # overflowing windows longer than this halve before failing


def words_of(payload: object) -> list[dict[str, object]]:
    """The ``words`` of a transcription payload, validated."""
    if not isinstance(payload, dict):
        raise ReplayError("transcription payload must be an object")
    words = payload.get("words")
    if not isinstance(words, list):
        raise ReplayError("transcription payload has no words")
    checked: list[dict[str, object]] = []
    for word in words:
        if not isinstance(word, dict):
            raise ReplayError("a word must be an object")
        text, start, end = word.get("word"), word.get("start"), word.get("end")
        if not isinstance(text, str) or not isinstance(start, (int, float)):
            raise ReplayError(f"a word is malformed: {word!r}")
        if not isinstance(end, (int, float)) or end < start:
            raise ReplayError(f"a word's span is malformed: {word!r}")
        checked.append({"word": text, "start": float(start), "end": float(end)})
    return checked


def cues(words: Sequence[dict[str, object]]) -> list[tuple[float, float, str]]:
    """Words grouped into (start, end, text) cues: at a pause, at ``CHARS``, or at ``SECONDS``."""
    built: list[tuple[float, float, str]] = []
    start: float | None = None
    end = 0.0
    text = ""
    for word in words:
        piece = str(word["word"])
        begin = float(str(word["start"]))
        finish = float(str(word["end"]))
        if start is None:
            start, end, text = begin, finish, piece
        elif begin - end >= GAP or len(text) + len(piece) > CHARS or finish - start > SECONDS:
            built.append((start, end, text))
            start, end, text = begin, finish, piece
        else:
            text += piece
            end = finish
    if start is not None:
        built.append((start, end, text))
    return whole(built)


def whole(built: Sequence[tuple[float, float, str]]) -> list[tuple[float, float, str]]:
    """Cues joined until every boundary is a phrase end.

    A cue closes at a pause or a length, never at a word: the model chunks audio, not language, so
    its boundaries fall inside words (``インキャップペー`` | ``カシスミルク``). The pager cannot put
    a word back together that a cue boundary already cut, and the plan shows one title per cue, so
    the cut survives into the delivery as a page break with no pause in it.
    """
    joined: list[tuple[float, float, str]] = []
    for begin, stop, text in built:
        if joined and len(joined[-1][2]) + len(text) <= CHARS and stop - joined[-1][0] <= SECONDS:
            before = joined[-1][2]
            if len(before) not in caption_linguistics.boundaries(before + text)[0]:
                joined[-1] = (joined[-1][0], stop, before + text)
                continue
        joined.append((begin, stop, text))
    return joined


def stamp(seconds: float) -> str:
    millis = round(seconds * 1000)
    hours, rest = divmod(millis, 3_600_000)
    minutes, rest = divmod(rest, 60_000)
    whole, rest = divmod(rest, 1000)
    return f"{hours:02d}:{minutes:02d}:{whole:02d},{rest:03d}"


def srt_text(built: Sequence[tuple[float, float, str]]) -> str:
    return "".join(
        f"{index}\n{stamp(begin)} --> {stamp(end)}\n{text}\n\n"
        for index, (begin, end, text) in enumerate(built, start=1)
    )


def punctuated(segment_text: str, words: Sequence[str]) -> list[str]:
    """``words`` with the punctuation ``segment_text`` puts after each of them.

    The model's word spans carry no punctuation, while the caption pager splits a page at a phrase
    end: without it a page reads across a silence and a sentence end stays inside a page.
    """
    marks = list(words)
    position = 0
    for index, word in enumerate(words):
        found = segment_text.find(word, position)
        if found < 0:
            continue
        stop = found + len(word)
        following = (
            segment_text.find(words[index + 1], stop)
            if index + 1 < len(words)
            else len(segment_text)
        )
        if following < 0:
            following = len(segment_text)
        marks[index] = word + "".join(segment_text[stop:following].split())
        position = following
    return marks


def read(path: Path) -> tuple[array[int], int]:
    with wave.open(str(path), "rb") as source:
        if source.getnchannels() != 1 or source.getsampwidth() != 2:
            raise ReplayError(f"{path}: needs 16-bit mono audio")
        rate = source.getframerate()
        samples = array("h")
        samples.frombytes(source.readframes(source.getnframes()))
    return samples, rate


def cuts(
    samples: array[int], rate: int, total: float, window: float = WINDOW
) -> list[tuple[float, float]]:
    """Windows of about ``window`` seconds, each boundary moved to the quietest nearby frame."""
    signal: npt.NDArray[np.float32] = np.frombuffer(samples.tobytes(), dtype=np.int16).astype(
        np.float32
    )
    step = max(int(STEP * rate), 1)
    spans: list[tuple[float, float]] = []
    start = 0.0
    while start < total:
        end = min(start + window, total)
        if end < total:
            low = int(max(end - SEARCH, start + 1.0) * rate)
            high = int(min(end + SEARCH, total - 0.5) * rate)
            if high - low > step * 2:
                blocks = [
                    float(np.mean(np.abs(signal[index : index + step])))
                    for index in range(low, high - step, step)
                ]
                end = (low + int(np.argmin(blocks)) * step) / rate
        if end <= start:
            break
        spans.append((start, end))
        start = end
    return spans


def plain(value: object) -> object:
    if dataclasses.is_dataclass(value) and not isinstance(value, type):
        return {
            field.name: plain(getattr(value, field.name)) for field in dataclasses.fields(value)
        }
    if isinstance(value, dict):
        return {key: plain(item) for key, item in value.items()}
    if isinstance(value, (list, tuple)):
        return [plain(item) for item in value]
    return value


def load(model: Path) -> object:
    """The loaded model, through the side environment's ``mlx_audio``."""
    if not model.is_dir():
        raise ReplayError(f"{model}: no local model; fetch {REPOSITORY} into it")
    try:
        utils = importlib.import_module("mlx_audio.stt.utils")
    except ImportError as error:  # pragma: no cover - the side environment provides it
        raise ReplayError(
            "mlx_audio is missing: run this under edits/.venv-cohere (mlx-audio>=0.6.10)"
        ) from error
    return getattr(utils, "load_model")(str(model))  # noqa: B009 - typed through the module


def transcribe(
    source: Path,
    *,
    model: Path = MODEL,
    window: float = WINDOW,
    scratch: Path | None = None,
) -> dict[str, object]:
    """Word spans for ``source``; windows that overflow the alignment head are reported."""
    samples, rate = read(source)
    if rate != RATE:
        raise ReplayError(f"{source}: needs {RATE} Hz audio, found {rate}")
    total = len(samples) / rate
    started = time.perf_counter()
    loaded = load(model)
    generate = getattr(loaded, "generate")  # noqa: B009 - typed through the runtime object
    room = scratch or source.parent
    room.mkdir(parents=True, exist_ok=True)
    words: list[dict[str, object]] = []
    segments: list[dict[str, object]] = []
    failures: list[dict[str, object]] = []
    pending: list[tuple[float, float]] = list(cuts(samples, rate, total, window))
    index = 0
    while index < len(pending):
        begin, end = pending[index]
        index += 1
        chunk = room / f"{source.stem}-chunk-{begin:07.2f}-{end:07.2f}.wav"
        with wave.open(str(chunk), "wb") as target:
            target.setnchannels(1)
            target.setsampwidth(2)
            target.setframerate(rate)
            target.writeframes(samples[int(begin * rate) : int(end * rate)].tobytes())
        try:
            out = generate(
                str(chunk), language="ja", word_timestamps=True, transcript_mode="verbatim"
            )
        except ValueError as error:
            chunk.unlink()
            if end - begin >= MIN_RETRY_WINDOW:
                mid = (begin + end) / 2.0
                pending[index:index] = [(begin, mid), (mid, end)]
            else:
                failures.append({"start": begin, "end": end, "error": str(error)})
            continue
        chunk.unlink()
        heard = plain(getattr(out, "segments", None)) or []
        if not isinstance(heard, list):
            raise ReplayError(f"{source}: unexpected segments from the model")
        for segment in heard:
            if not isinstance(segment, dict):
                continue
            heard_words = [item for item in segment.get("words") or [] if isinstance(item, dict)]
            marks = punctuated(
                str(segment.get("text") or ""), [str(item["word"]) for item in heard_words]
            )
            segments.append(
                {
                    "start": round(begin + float(str(segment["start"])), 3),
                    "end": round(begin + float(str(segment["end"])), 3),
                    "text": segment["text"],
                }
            )
            for word, mark in zip(heard_words, marks, strict=True):
                words.append(
                    {
                        "word": mark,
                        "start": round(begin + float(str(word["start"])), 3),
                        "end": round(begin + float(str(word["end"])), 3),
                    }
                )
    return {
        "audio": source.name,
        "seconds": round(time.perf_counter() - started, 1),
        "words": words,
        "segments": segments,
        "failures": failures,
    }


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--model", type=Path, default=MODEL)
    parser.add_argument("--window", type=float, default=WINDOW)
    parser.add_argument("--json", type=Path, help="also keep the word spans here")
    args = parser.parse_args(argv)
    payload = transcribe(args.source, model=args.model, window=args.window)
    built = cues(words_of(payload))
    args.output.write_text(srt_text(built), encoding="utf-8")
    if args.json:
        args.json.write_text(json.dumps(payload, ensure_ascii=False, indent=1), encoding="utf-8")
    failures = payload["failures"]
    print(f"{args.output}: {len(built)} cues", flush=True)
    if isinstance(failures, list) and failures:
        print(f"{len(failures)} windows overflowed the alignment head", file=sys.stderr, flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
