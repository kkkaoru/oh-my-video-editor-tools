"""Mecari's analyzer is optional: a missing build or model must leave timing unchanged."""

from __future__ import annotations

import io
import json
import shutil
import subprocess
from pathlib import Path

import pytest

from replay import mecari


def test_an_unbuilt_analyzer_is_unavailable_rather_than_an_error() -> None:
    """A checkout without the .wasm still runs the pipeline; the dictionary reading is used."""
    # The build lives in edits/work, which a fresh clone does not have.
    assert isinstance(mecari.available(), bool)


def test_an_unavailable_analyzer_yields_no_reading() -> None:
    """Callers get ``None``/empty, so they fall back instead of crashing or guessing."""
    if mecari.available():
        pytest.skip("mecari is built here; the fallback is covered where it is absent")
    assert mecari.mora_count("明日") is None
    assert mecari.phrase_starts("明日") == ()


def test_blank_text_needs_no_analysis() -> None:
    assert mecari.tokens("") == ()
    assert mecari.tokens("   ") == ()


def test_mora_beats_prefers_mecari_and_falls_back_to_the_dictionary() -> None:
    """明日 is あした: three morae either way, so the fallback never changes the beat count."""
    from replay.asr_dtw_timing import mora_beats

    assert mora_beats("明日") == 3
    assert mora_beats("東京") == 4


class _FakeProcess:
    """A stand-in for the Node process: canned stdout, recorded stdin, optional hung wait."""

    def __init__(self, lines: list[str], *, hung: bool = False) -> None:
        self.stdin = io.StringIO()
        self.stdout = io.StringIO("".join(line + "\n" for line in lines))
        self.hung = hung
        self.killed = False

    def wait(self, timeout: float | None = None) -> int:
        if self.hung:
            raise subprocess.TimeoutExpired("node", timeout or 0.0)
        return 0

    def kill(self) -> None:
        self.killed = True


def _built(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> tuple[Path, ...]:
    """Pretend the build, model and driver are installed, so the driver can be exercised."""
    wasm_dir = tmp_path / "out"
    wasm_dir.mkdir()
    model = tmp_path / "model.bin"
    driver = tmp_path / "driver.mjs"
    aligner = tmp_path / "aligner.bin"
    for path in (model, driver, aligner):
        path.write_bytes(b"")
    paths = (wasm_dir, model, driver, aligner)
    monkeypatch.setattr(mecari, "_paths", lambda: paths)
    monkeypatch.setattr(shutil, "which", lambda _name: "/node")
    return paths


def _reading(**overrides: object) -> str:
    response: dict[str, object] = {
        "tokens": [
            {
                "surface": "明日",
                "moras": 3,
                "pronParts": [
                    {
                        "pronunciation": "アシタ",
                        "moras": 3,
                        "phraseStart": True,
                        "hasAccent": True,
                    }
                ],
            }
        ]
    }
    response.update(overrides)
    return json.dumps(response, ensure_ascii=False)


def test_a_morpheme_starts_a_phrase_when_any_part_does() -> None:
    part = mecari.PronPart(pronunciation="ア", moras=1, phrase_start=False, has_accent=False)
    start = mecari.PronPart(pronunciation="シ", moras=1, phrase_start=True, has_accent=True)
    assert mecari.Token(surface="あ", moras=1, parts=(part,)).starts_phrase is False
    assert mecari.Token(surface="あ", moras=2, parts=(part, start)).starts_phrase is True


def test_a_checkout_without_the_build_has_no_paths(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """The real lookup reads the checkout: no wrapper, model or driver means no analyzer."""
    monkeypatch.setattr(mecari, "repository_root", lambda: tmp_path)
    assert mecari._paths() is None
    assert mecari.available() is False


def test_the_driver_asks_the_node_process_and_reads_its_tokens(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """One JSON line per caption, one model load per process, and the aligner when it exists."""
    _built(monkeypatch, tmp_path)
    process = _FakeProcess([_reading()])
    commands: list[list[str]] = []

    def popen(command: list[str], **_kwargs: object) -> _FakeProcess:
        commands.append(command)
        return process

    monkeypatch.setattr(subprocess, "Popen", popen)
    driver = mecari._Driver()
    analyzed = driver.analyze("明日")

    assert commands[0][:4] == [
        "/node",
        str(tmp_path / "driver.mjs"),
        str(tmp_path / "out"),
        mecari.MODEL_ID,
    ]
    assert commands[0][-1] == str(tmp_path / "aligner.bin")
    assert json.loads(process.stdin.getvalue()) == {"id": 1, "text": "明日"}
    assert analyzed == (
        mecari.Token(
            surface="明日",
            moras=3,
            parts=(mecari.PronPart("アシタ", 3, phrase_start=True, has_accent=True),),
        ),
    )


def test_the_driver_refuses_without_a_build_or_without_node(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    monkeypatch.setattr(mecari, "_paths", lambda: None)
    with pytest.raises(RuntimeError, match="build or model is missing"):
        mecari._Driver()
    _built(monkeypatch, tmp_path)
    monkeypatch.setattr(shutil, "which", lambda _name: None)
    with pytest.raises(RuntimeError, match="node is not on PATH"):
        mecari._Driver()


def test_a_closed_silent_or_complaining_driver_is_an_error(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """A dead pipe, an exit and a reported error all raise, so ``tokens`` can fall back."""
    _built(monkeypatch, tmp_path)
    closed = _FakeProcess([])
    closed.stdin = None  # type: ignore[assignment]
    monkeypatch.setattr(subprocess, "Popen", lambda *_a, **_k: closed)
    with pytest.raises(RuntimeError, match="driver is closed"):
        mecari._Driver().analyze("明日")

    monkeypatch.setattr(subprocess, "Popen", lambda *_a, **_k: _FakeProcess([]))
    with pytest.raises(RuntimeError, match="driver exited"):
        mecari._Driver().analyze("明日")

    monkeypatch.setattr(
        subprocess, "Popen", lambda *_a, **_k: _FakeProcess([_reading(error="no model")])
    )
    with pytest.raises(RuntimeError, match="no model"):
        mecari._Driver().analyze("明日")


def test_closing_the_driver_shuts_stdin_and_kills_a_hung_process(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    _built(monkeypatch, tmp_path)
    process = _FakeProcess([], hung=True)
    monkeypatch.setattr(subprocess, "Popen", lambda *_a, **_k: process)
    mecari._Driver().close()
    assert process.stdin.closed
    assert process.killed


def test_a_failing_driver_yields_no_reading(monkeypatch: pytest.MonkeyPatch) -> None:
    """``tokens`` swallows the driver's failure so timing falls back instead of crashing."""

    def explode() -> mecari._Driver:
        raise RuntimeError("boom")

    monkeypatch.setattr(mecari, "available", lambda: True)
    monkeypatch.setattr(mecari, "_driver", explode)
    mecari.tokens.cache_clear()
    assert mecari.tokens("明日") == ()
    assert mecari.mora_count("明日") is None


def test_a_reading_without_morphemes_has_no_mora_count(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(mecari, "tokens", lambda _text: ())
    assert mecari.mora_count("明日") is None
    assert mecari.phrase_starts("明日") == ()


def test_phrase_offsets_are_the_byte_offset_of_each_phrase_start(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Offsets index the original text, so a multi-byte surface advances by its UTF-8 length."""
    part = mecari.PronPart(pronunciation="ア", moras=1, phrase_start=False, has_accent=False)
    start = mecari.PronPart(pronunciation="シ", moras=1, phrase_start=True, has_accent=True)
    reading = (
        mecari.Token(surface="明日", moras=2, parts=(part,)),
        mecari.Token(surface="は", moras=1, parts=(start,)),
    )
    monkeypatch.setattr(mecari, "tokens", lambda _text: reading)
    assert mecari.phrase_starts("明日は") == (6,)
    assert mecari.mora_count("明日は") == 3
