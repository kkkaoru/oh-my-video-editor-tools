"""Mecari's reading of a caption, from the Emscripten build through a Node process.

Mecari (github.com/google/mecari) predicts each morpheme's pronunciation and where its pitch
accent phrases start. Both matter for subtitle timing: the pronunciation gives the morae a
caption is really said in (明日 is あした, three beats, not the two a character count sees), and
the accent phrase boundaries mark where a speaker pauses inside a sentence.

The analyzer is a WebAssembly build, so it runs here as a long-lived Node process fed JSON Lines
on stdin: one model load per run instead of per caption. The process is started on first use and
shared for the life of the caller; a missing build or model disables it rather than failing the
pipeline (``available()``), because the IPADIC reading in ``caption_linguistics`` remains the
fallback.
"""

from __future__ import annotations

import atexit
import json
import shutil
import subprocess
from collections.abc import Sequence
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path

from replay.repository import root as repository_root

WASM_DIR = Path("edits/work/mecari-linux/out")
MODEL_ID = "mecari_readings_pitch"
MODEL_FILE = Path("edits/models/mecari/mecari_readings_pitch.bin.xz")
ALIGNER_FILE = Path("edits/models/mecari/mecari_pron_aligner.bin")
DRIVER = Path("src/replay/mecari_runtime.mjs")
START_TIMEOUT_SECONDS = 120.0


@dataclass(frozen=True)
class PronPart:
    """One pronunciation span of a morpheme, with its pitch-accent phrase start."""

    pronunciation: str
    moras: int
    phrase_start: bool
    has_accent: bool


@dataclass(frozen=True)
class Token:
    """One morpheme: its surface, the morae it is said in, and its pronunciation spans."""

    surface: str
    moras: int
    parts: tuple[PronPart, ...]

    @property
    def starts_phrase(self) -> bool:
        """Whether the speaker begins a new accent phrase at this morpheme."""
        return any(part.phrase_start for part in self.parts)


def _paths() -> tuple[Path, Path, Path, Path] | None:
    root = repository_root()
    wasm_dir = root / WASM_DIR
    model = root / MODEL_FILE
    driver = root / DRIVER
    wrapper = wasm_dir / "mecari_wasm_wrapper.js"
    if not wrapper.is_file() or not model.is_file() or not driver.is_file():
        return None
    aligner = root / ALIGNER_FILE
    return wasm_dir, model, driver, aligner


def available() -> bool:
    """Whether the built analyzer and its model are both present."""
    return _paths() is not None and shutil.which("node") is not None


class _Driver:
    """The Node process holding the loaded model, one request at a time."""

    def __init__(self) -> None:
        paths = _paths()
        if paths is None:
            raise RuntimeError("mecari build or model is missing")
        wasm_dir, model, driver, aligner = paths
        node = shutil.which("node")
        if node is None:
            raise RuntimeError("node is not on PATH")
        command = [node, str(driver), str(wasm_dir), MODEL_ID, str(model)]
        if aligner.is_file():
            command.append(str(aligner))
        self._process = subprocess.Popen(  # noqa: S603 - fixed argv, no shell
            command,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
        )
        self._next_id = 0

    def analyze(self, text: str) -> Sequence[Token]:
        process = self._process
        if process.stdin is None or process.stdout is None:
            raise RuntimeError("mecari driver is closed")
        self._next_id += 1
        request_id = self._next_id
        process.stdin.write(json.dumps({"id": request_id, "text": text}, ensure_ascii=False) + "\n")
        process.stdin.flush()
        line = process.stdout.readline()
        if not line:
            raise RuntimeError("mecari driver exited")
        response = json.loads(line)
        if response.get("error") is not None:
            raise RuntimeError(str(response["error"]))
        return tuple(
            Token(
                surface=str(token["surface"]),
                moras=int(token["moras"]),
                parts=tuple(
                    PronPart(
                        pronunciation=str(part["pronunciation"]),
                        moras=int(part["moras"]),
                        phrase_start=bool(part["phraseStart"]),
                        has_accent=bool(part["hasAccent"]),
                    )
                    for part in token["pronParts"]
                ),
            )
            for token in response["tokens"]
        )

    def close(self) -> None:
        process = self._process
        if process.stdin is not None and not process.stdin.closed:
            process.stdin.close()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()


@lru_cache(maxsize=1)
def _driver() -> _Driver:
    driver = _Driver()
    atexit.register(driver.close)
    return driver


@lru_cache(maxsize=4096)
def tokens(text: str) -> tuple[Token, ...]:
    """Mecari's morphemes for ``text``, or an empty tuple when the analyzer is unavailable."""
    if not text.strip() or not available():
        return ()
    try:
        return tuple(_driver().analyze(text))
    except (RuntimeError, OSError, ValueError):
        return ()


def mora_count(text: str) -> int | None:
    """The morae ``text`` is said in per Mecari, or ``None`` when it cannot be analyzed."""
    analyzed = tokens(text)
    if not analyzed:
        return None
    total = sum(token.moras for token in analyzed)
    return total or None


def phrase_starts(text: str) -> tuple[int, ...]:
    """Byte offsets in ``text`` where an accent phrase begins (0 is always a phrase start)."""
    analyzed = tokens(text)
    if not analyzed:
        return ()
    offsets: list[int] = []
    position = 0
    for token in analyzed:
        if token.starts_phrase:
            offsets.append(position)
        position += len(token.surface.encode("utf-8"))
    return tuple(offsets)
