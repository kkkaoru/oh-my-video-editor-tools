from __future__ import annotations

import dataclasses
import importlib
import json
import types
import wave
from array import array
from pathlib import Path

import pytest

from replay import cohere_asr
from replay.core import ReplayError


def word(text: str, start: float, end: float) -> dict[str, object]:
    return {"word": text, "start": start, "end": end}


def test_cues_close_at_a_real_pause() -> None:
    heard = [word("どうも", 5.36, 6.08), word("一般部屋", 6.80, 7.28)]
    assert cohere_asr.cues(heard) == [(5.36, 6.08, "どうも"), (6.80, 7.28, "一般部屋")]


def test_punctuated_keeps_the_segment_punctuation_on_its_word() -> None:
    assert cohere_asr.punctuated("どうも。カシスです。", ["どうも", "カシス", "です"]) == [
        "どうも。",
        "カシス",
        "です。",
    ]


def test_punctuated_leaves_a_word_it_cannot_place_alone() -> None:
    assert cohere_asr.punctuated("あ。", ["い"]) == ["い"]


def test_cues_close_at_the_character_limit() -> None:
    heard = [word("あ", 0.0, 0.1)] * 20
    assert [len(text) for _, _, text in cohere_asr.cues(heard)] == [16, 4]


def test_cues_close_at_the_duration_limit() -> None:
    heard = [word("あ", 0.0, 1.0), word("い", 1.0, 2.0), word("う", 2.0, 3.0)]
    assert cohere_asr.cues(heard) == [(0.0, 2.0, "あい"), (2.0, 3.0, "う")]


def test_srt_text_stamps_each_cue() -> None:
    text = cohere_asr.srt_text([(0.0, 0.39, "よいしょ"), (3723.5, 3724.0, "また")])
    assert text == (
        "1\n00:00:00,000 --> 00:00:00,390\nよいしょ\n\n2\n01:02:03,500 --> 01:02:04,000\nまた\n\n"
    )


def test_words_of_rejects_a_malformed_span() -> None:
    with pytest.raises(ReplayError):
        cohere_asr.words_of({"words": [{"word": "あ", "start": 2.0, "end": 1.0}]})


def test_words_of_keeps_measured_spans() -> None:
    assert cohere_asr.words_of({"words": [{"word": "あ", "start": 1, "end": 2}]}) == [
        {"word": "あ", "start": 1.0, "end": 2.0}
    ]


def test_cuts_move_a_boundary_to_the_quietest_frame() -> None:
    from array import array

    rate, seconds = 100, 40.0
    samples = array("h", [9000] * int(seconds * rate))
    quiet = int(18.0 * rate)
    for index in range(quiet, quiet + 10):
        samples[index] = 0
    spans = cohere_asr.cuts(samples, rate, seconds, window=20.0)
    assert spans[0][1] == pytest.approx(18.0, abs=0.15)
    assert spans[0][1] == spans[1][0]
    assert spans[-1][1] == pytest.approx(seconds)
    assert all(end > begin for begin, end in spans)


def _wav(path: Path, samples: list[int], rate: int = cohere_asr.RATE, channels: int = 1) -> Path:
    """A real wave file: ``read`` checks its header, so a fake would test nothing."""
    with wave.open(str(path), "wb") as target:
        target.setnchannels(channels)
        target.setsampwidth(2)
        target.setframerate(rate)
        target.writeframes(array("h", samples).tobytes())
    return path


@dataclasses.dataclass
class _Word:
    word: str
    start: float
    end: float


@dataclasses.dataclass
class _Heard:
    start: float
    end: float
    text: str
    words: list[_Word]


@dataclasses.dataclass
class _Out:
    segments: list[_Heard]


class _Model:
    """The loaded model: ``transcribe`` only calls ``generate`` and reads ``segments``."""

    def __init__(self, segments: list[_Heard] | Exception) -> None:
        self.segments = segments
        self.calls: list[tuple[str, dict[str, object]]] = []

    def generate(self, path: str, **options: object) -> _Out:
        self.calls.append((path, options))
        if isinstance(self.segments, Exception):
            raise self.segments
        return _Out(self.segments)


def test_plain_renders_dataclasses_and_containers() -> None:
    assert cohere_asr.plain(_Word("あ", 0.0, 1.0)) == {"word": "あ", "start": 0.0, "end": 1.0}
    assert cohere_asr.plain({"parts": (_Word("あ", 0.0, 1.0),)}) == {
        "parts": [{"word": "あ", "start": 0.0, "end": 1.0}]
    }
    assert cohere_asr.plain(3) == 3


def test_read_returns_the_samples_and_rate(tmp_path: Path) -> None:
    samples, rate = cohere_asr.read(_wav(tmp_path / "mono.wav", [1, -2, 3]))
    assert list(samples) == [1, -2, 3]
    assert rate == cohere_asr.RATE


def test_read_rejects_audio_that_is_not_16_bit_mono(tmp_path: Path) -> None:
    with pytest.raises(ReplayError, match="16-bit mono"):
        cohere_asr.read(_wav(tmp_path / "stereo.wav", [0, 0], channels=2))


def test_load_reports_a_model_it_does_not_have(tmp_path: Path) -> None:
    with pytest.raises(ReplayError, match="no local model"):
        cohere_asr.load(tmp_path / "absent")


def test_load_reports_the_missing_side_environment(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    model = tmp_path / "model"
    model.mkdir()

    def missing(name: str) -> object:
        raise ImportError(name)

    monkeypatch.setattr(importlib, "import_module", missing)
    with pytest.raises(ReplayError, match=r"edits/\.venv-cohere"):
        cohere_asr.load(model)


def test_load_uses_the_side_environments_loader(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    model = tmp_path / "model"
    model.mkdir()
    module = types.SimpleNamespace(load_model=lambda path: ("loaded", path))
    monkeypatch.setattr(importlib, "import_module", lambda name: module)
    assert cohere_asr.load(model) == ("loaded", str(model))


def test_transcribe_needs_16_khz(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    source = _wav(tmp_path / "audio.wav", [0] * 100, rate=8000)
    monkeypatch.setattr(cohere_asr, "load", lambda model: pytest.fail("the model must not load"))
    with pytest.raises(ReplayError, match="16000 Hz"):
        cohere_asr.transcribe(source, model=tmp_path)


def test_transcribe_returns_measured_word_spans_with_their_punctuation(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    source = _wav(tmp_path / "audio.wav", [0] * cohere_asr.RATE)
    model = _Model([_Heard(0.0, 1.0, "あ。", [_Word("あ", 0.0, 1.0)])])
    monkeypatch.setattr(cohere_asr, "load", lambda path: model)
    scratch = tmp_path / "scratch"
    payload = cohere_asr.transcribe(source, model=tmp_path, scratch=scratch)
    assert payload["words"] == [{"word": "あ。", "start": 0.0, "end": 1.0}]
    assert payload["segments"] == [{"start": 0.0, "end": 1.0, "text": "あ。"}]
    assert payload["failures"] == []
    assert model.calls[0][1] == {
        "language": "ja",
        "word_timestamps": True,
        "transcript_mode": "verbatim",
    }
    assert not list(scratch.glob("*chunk*")), "a transcribed chunk is removed"


def test_transcribe_reports_a_window_that_overflows_the_alignment_head(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    source = _wav(tmp_path / "audio.wav", [0] * cohere_asr.RATE)
    model = _Model(ValueError("Not enough audio frames for the transcript's CTC labels"))
    monkeypatch.setattr(cohere_asr, "load", lambda path: model)
    payload = cohere_asr.transcribe(source, model=tmp_path, scratch=tmp_path / "scratch")
    failures = payload["failures"]
    assert isinstance(failures, list) and len(failures) == 1
    assert "Not enough audio frames" in str(failures[0]["error"])
    assert not list((tmp_path / "scratch").glob("*chunk*")), "a failed chunk is removed too"


def test_transcribe_ignores_a_segment_that_is_not_an_object(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    source = _wav(tmp_path / "audio.wav", [0] * cohere_asr.RATE)
    model = _Model([3, _Heard(0.0, 1.0, "あ", [_Word("あ", 0.0, 1.0)])])  # type: ignore[list-item]
    monkeypatch.setattr(cohere_asr, "load", lambda path: model)
    payload = cohere_asr.transcribe(source, model=tmp_path, scratch=tmp_path / "scratch")
    assert payload["words"] == [{"word": "あ", "start": 0.0, "end": 1.0}]


def test_transcribe_rejects_segments_that_are_not_a_list(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    source = _wav(tmp_path / "audio.wav", [0] * cohere_asr.RATE)
    monkeypatch.setattr(cohere_asr, "load", lambda path: _Model([]))
    monkeypatch.setattr(cohere_asr, "plain", lambda value: "segments")
    with pytest.raises(ReplayError, match="unexpected segments"):
        cohere_asr.transcribe(source, model=tmp_path, scratch=tmp_path / "scratch")


def test_main_writes_the_srt_and_reports_overflowing_windows(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    source = _wav(tmp_path / "audio.wav", [0] * 1600)
    payload: dict[str, object] = {
        "words": [{"word": "あ", "start": 0.0, "end": 0.5}],
        "failures": [{"start": 0.0, "end": 1.0, "error": "overflow"}],
    }
    monkeypatch.setattr(cohere_asr, "transcribe", lambda source, *, model, window: payload)
    output, spans = tmp_path / "out.srt", tmp_path / "words.json"
    assert cohere_asr.main([str(source), str(output), "--json", str(spans)]) == 0
    assert output.read_text(encoding="utf-8") == "1\n00:00:00,000 --> 00:00:00,500\nあ\n\n"
    kept = json.loads(spans.read_text(encoding="utf-8"))
    assert kept["words"] == [{"word": "あ", "start": 0.0, "end": 0.5}]
    captured = capsys.readouterr()
    assert "1 cues" in captured.out
    assert "1 windows overflowed the alignment head" in captured.err


def test_main_writes_only_the_srt_when_nothing_overflowed(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    source = _wav(tmp_path / "audio.wav", [0] * 1600)
    monkeypatch.setattr(
        cohere_asr,
        "transcribe",
        lambda source, *, model, window: {"words": [], "failures": []},
    )
    output = tmp_path / "out.srt"
    assert cohere_asr.main([str(source), str(output)]) == 0
    assert output.read_text(encoding="utf-8") == ""
    captured = capsys.readouterr()
    assert "0 cues" in captured.out
    assert captured.err == ""


def test_a_cue_boundary_never_cuts_a_word() -> None:
    """A boundary the model put inside a word joins the next cue, so the plan cannot page there."""
    words = [
        {"word": "インキャップペー", "start": 0.0, "end": 0.6},
        {"word": "ミルクです。", "start": 1.0, "end": 1.7},
    ]
    built = cohere_asr.cues(words)
    assert [text for _, _, text in built] == ["インキャップペーミルクです。"]


def test_transcribe_halves_a_long_overflowing_window_before_failing(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    source = _wav(tmp_path / "long.wav", [100] * (cohere_asr.RATE * 8))
    calls: list[float] = []

    class _SplittingModel:
        def generate(self, path: str, **_options: object) -> _Out:
            samples, rate = cohere_asr.read(Path(path))
            dur = len(samples) / rate
            calls.append(dur)
            if dur >= cohere_asr.MIN_RETRY_WINDOW:
                raise ValueError("Not enough audio frames for the transcript's CTC labels")
            return _Out([_Heard(0.0, dur, "はい。", [_Word("はい", 0.0, dur)])])

    monkeypatch.setattr(cohere_asr, "load", lambda _path: _SplittingModel())
    payload = cohere_asr.transcribe(source, model=tmp_path, scratch=tmp_path / "scratch")
    assert payload["failures"] == []
    assert len(calls) == 3  # 8s overflows, then two 4s halves succeed
    assert payload["words"] == [
        {"word": "はい。", "start": 0.0, "end": 4.0},
        {"word": "はい。", "start": 4.0, "end": 8.0},
    ]
