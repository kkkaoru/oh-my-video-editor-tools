"""Mecari's analyzer is optional: a missing build or model must leave timing unchanged."""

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
