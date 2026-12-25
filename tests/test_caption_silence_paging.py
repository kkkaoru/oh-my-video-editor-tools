"""A page never reads across a measured silence, and page/line edges land on phrase ends."""

import pytest

from replay import caption_revision as cr

STYLE: dict[str, object] = {"fontSize": 83.0}
RATE = 30
# 0.7 s: above SILENCE_BREAK_SECONDS (0.6), so the split must fire. Frames at 30 fps.
QUIET = [(0.4, 1.1)]
QUIET_FRAME, VOICE_FRAME = 12, 33


def title(text: str, start: int, end: int, onsets: list[int]) -> dict[str, object]:
    return {
        "text": text,
        "startFrame": start,
        "endFrame": end,
        "x": 0,
        "y": 100.0,
        "graphemeFrames": onsets,
    }


def said(text: str, start: int, step: int = 4) -> dict[str, object]:
    """One onset per grapheme, newlines included: ``page_onsets`` zips them before dropping them."""
    count = len(cr.graphemes(text))
    return title(
        text, start, start + count * step, [start + index * step for index in range(count)]
    )


# "そうですね、" ends a phrase after "、", so the page may end there; "首輪です" follows the pause.
SPANNING = said("そうですね、首輪です", 0)


def findings(pages: list[dict[str, object]]) -> list[tuple[int, str, str]]:
    return cr.silence_findings({"rate": RATE, "titles": pages}, QUIET)


def costs_at(expensive: int) -> object:
    """``break_costs`` that calls only ``expensive`` unnatural, so a repair has a cheap move."""

    def costs(marks: list[str], _words: str, _terms: object = ()) -> list[float]:
        return [6.0 if index == expensive else 0.0 for index in range(len(marks))]

    return costs


def test_a_page_reading_across_a_silence_ends_where_the_voice_stops() -> None:
    parts = cr.split_at_silences([SPANNING], QUIET, RATE)
    assert [part["text"] for part in parts] == ["そうですね、", "首輪です"]
    assert findings(parts) == []


def test_the_split_keeps_the_spoken_text() -> None:
    parts = cr.split_at_silences([SPANNING], QUIET, RATE)
    assert "".join(str(part["text"]) for part in parts) == str(SPANNING["text"])


def test_a_pause_shorter_than_the_break_is_left_alone() -> None:
    assert cr.split_at_silences([SPANNING], [(0.4, 0.5)], RATE) == [SPANNING]


def test_a_pause_the_page_does_not_reach_is_left_alone() -> None:
    assert cr.split_at_silences([SPANNING], [(5.0, 5.8)], RATE) == [SPANNING]


def test_a_page_without_a_phrase_end_splits_at_the_silence(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(cr, "phrase_end", lambda _text, _index: False)
    page = title("そうですね、首輪です", 0, 60, [0, 2, 4, 6, 8, 10, 36, 39, 42, 45])
    assert [kind for _, kind, _ in findings([page])] == ["silence inside"]
    parts = cr.split_at_silences([page], QUIET, RATE)
    assert [part["text"] for part in parts] == ["そうですね、", "首輪です"]
    assert findings(parts) == []


def test_a_pause_that_already_ends_the_page_splits_nothing(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(cr, "phrase_end", lambda _text, _index: False)
    ended = title("そうですね、首輪です", 0, QUIET_FRAME, [QUIET_FRAME] * 10)
    assert cr.split_at_silences([ended], QUIET, RATE) == [ended]


def test_a_boundary_inside_a_silence_is_pinned_and_held_before_the_next_voice() -> None:
    left = title("そうですね、", 0, 18, [0, 3, 6, 9, QUIET_FRAME, QUIET_FRAME])
    right = title("首輪", VOICE_FRAME, 45, [VOICE_FRAME, 36])
    pinned = cr.pin_silences([left, right], QUIET, RATE)
    # Held into the silence to the minimum display, ending MIN_GAP_FRAMES before the next voice.
    assert int(str(pinned[0]["endFrame"])) == VOICE_FRAME - 2
    assert int(str(pinned[1]["startFrame"])) == VOICE_FRAME


def test_a_trailing_unspoken_mark_is_shown_before_the_silence() -> None:
    """'?' after a pause belongs to the word before it, not held across the silence."""
    page = title("あははん?", 0, 45, [0, 3, 6, 9, 36])
    parts = cr.split_at_silences([page], QUIET, RATE)
    assert len(parts) == 1
    assert parts[0]["text"] == "あははん?"
    assert int(str(parts[0]["endFrame"])) == VOICE_FRAME - 2
    assert max(int(str(f)) for f in parts[0]["graphemeFrames"]) < QUIET_FRAME


def test_a_short_page_before_a_silence_is_held_into_it() -> None:
    page = title("そう、首輪", 0, 60, [0, 3, 6, 36, 39])
    parts = cr.split_at_silences([page], QUIET, RATE)
    assert [p["text"] for p in parts] == ["そう、", "首輪"]
    # The left page ends at the silence start but is held into the gap before the next voice.
    assert int(str(parts[0]["endFrame"])) == VOICE_FRAME - 2
    assert int(str(parts[0]["endFrame"])) > QUIET_FRAME


def test_a_boundary_past_the_voice_is_left_alone() -> None:
    left = title("そうですね、", 0, 36, [0, 3, 6, 9, QUIET_FRAME, QUIET_FRAME])
    right = title("首輪", 39, 45, [39, 42])
    assert cr.pin_silences([left, right], QUIET, RATE) == [left, right]


def test_a_lone_page_has_no_boundary_to_pin() -> None:
    left = title("そうですね、", 0, 18, [0, 3, 6, 9, QUIET_FRAME, QUIET_FRAME])
    assert cr.pin_silences([left], QUIET, RATE) == [left]


def test_a_short_page_keeps_its_line_break() -> None:
    short = title("首輪", 0, 6, [0, 3])
    assert cr.repair_line_breaks([short], STYLE, 972.0) == [short]


def test_a_line_starting_on_a_particle_moves_to_a_phrase_end(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(cr, "break_costs", costs_at(5))
    page = said("そうですね\n首輪", 0)
    repaired = cr.repair_line_breaks([page], STYLE, 972.0)
    text = str(repaired[0]["text"])
    assert text.replace("\n", "") == "そうですね首輪"
    assert text.count("\n") == 1
    assert cr.line_starts(text) != [5]  # it moved off the position that reads mid-phrase


def test_a_page_that_cannot_be_three_lines_keeps_its_break(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(cr, "break_costs", lambda marks, _words, _terms=(): [0.0] * len(marks))
    page = said("そうですね\n首輪", 0)
    assert cr.repair_line_breaks([page], STYLE, 1.0) == [page]


def test_line_starts_reads_where_each_line_after_the_first_opens() -> None:
    assert cr.line_starts("そう\nですね\n首輪") == [2, 5]
    assert cr.line_starts("そうですね") == []


def test_a_page_cut_in_two_keeps_both_halves_and_their_frames() -> None:
    page = said("そうですね首輪", 0)
    head, tail = cr.page_at(page, 3) or (None, None)
    assert head is not None and tail is not None
    assert str(head["text"]) == "そうで"
    assert str(tail["text"]) == "すね首輪"


def test_a_cut_that_would_leave_a_half_empty_is_refused() -> None:
    page = title("そう", 0, 6, [0, 3])
    assert cr.page_at(page, 0) is None
    assert cr.page_at(page, 2) is None


def test_a_cut_after_a_newline_leaves_no_newline_at_either_edge() -> None:
    head, head_frames, rest, rest_frames = cr.take_front("そう\nですね", [0, 3, 6, 9, 12, 15], 2)
    assert (head, rest) == ("そう", "ですね")
    assert (head_frames, rest_frames) == ([0, 3], [9, 12, 15])


def test_a_cut_past_the_end_keeps_the_whole_text() -> None:
    assert cr.take_front("そう", [0, 3], 9) == ("そう", [0, 3], "", [])


def test_a_line_break_that_would_leave_an_empty_line_is_refused() -> None:
    assert cr.split_lines("そう", [0], [0, 3]) is None
    assert cr.split_lines("そう", [9], [0, 3]) is None


def test_three_lines_are_chosen_at_cheap_positions(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(cr, "break_costs", lambda marks, _words, _terms=(): [0.0] * len(marks))
    monkeypatch.setattr(cr, "lines_fit", lambda _marks, _size, _width: True)
    grown = cr.wrap_three("そうですね首輪", [0, 4, 8, 12, 16, 20, 24], 83.0, 972.0)
    assert grown is not None
    assert str(grown[0]).count("\n") == 2


def test_a_page_that_cannot_be_three_lines_is_refused() -> None:
    assert cr.wrap_three("", [], 83.0, 972.0) is None
    assert cr.wrap_three("そう", [0, 3], 83.0, 972.0) is None


def test_a_page_edge_inside_a_phrase_moves_to_a_natural_break(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(cr, "break_costs", costs_at(6))
    left = title("そうですね、", 0, 30, [0, 6, 12, 18, 24, 30])
    right = title("首輪です", 30, 46, [30, 34, 38, 42])
    repaired = cr.repair_page_breaks([left, right], STYLE, 972.0, RATE)
    assert "".join(str(page["text"]) for page in repaired) == "そうですね、首輪です"


def test_a_page_edge_whose_graphemes_sit_in_a_silence_is_refused(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(cr, "break_costs", costs_at(6))
    left = title("そうですね、", 0, 30, [0, 6, 12, 18, 24, 30])
    right = title("首輪です", 30, 46, [30, 34, 38, 42])
    assert cr.repair_page_breaks([left, right], STYLE, 972.0, RATE, (), QUIET) == [left, right]


def test_span_pages_covers_each_pages_own_onsets() -> None:
    spanned = cr.span_pages([title("そう", 10, 11, [10, 30])])
    assert int(str(spanned[0]["endFrame"])) >= 31
    assert int(str(spanned[0]["startFrame"])) == 10


def test_span_pages_starts_each_page_where_the_one_before_ends() -> None:
    first = title("そう", 0, 30, [0, 3])
    second = title("です", 5, 12, [9, 12])
    spanned = cr.span_pages([first, second])
    assert int(str(spanned[1]["startFrame"])) == int(str(spanned[0]["endFrame"]))


def test_span_pages_skips_a_page_without_frames() -> None:
    assert cr.span_pages([title("そう", 0, 6, [])]) == []


def test_a_sentence_end_inside_a_page_splits_it(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(cr, "sentence_ends_inside", lambda _run, _start, _end: 1)
    monkeypatch.setattr(cr, "ends_sentence", lambda _run, point: point == 5)
    parts = cr.split_at_sentences([said("そうですね首輪です", 0)], RATE)
    assert [part["text"] for part in parts] == ["そうですね", "首輪です"]


def test_a_sentence_end_at_a_line_break_splits_when_both_sides_stay_readable(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(cr, "sentence_ends_inside", lambda _run, _start, _end: 1)
    monkeypatch.setattr(cr, "ends_sentence", lambda _run, point: point == 5)
    parts = cr.split_at_sentences([said("そうですね\n首輪です", 0)], RATE)
    assert [part["text"] for part in parts] == ["そうですね", "首輪です"]


def test_a_split_that_would_strand_a_short_page_keeps_the_line_break(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(cr, "sentence_ends_inside", lambda _run, _start, _end: 1)
    monkeypatch.setattr(cr, "ends_sentence", lambda _run, point: point == 5)
    page = said("そうですね\n首", 0)  # 0.27 s right of the cut: below MIN_SENTENCE_PAGE_SECONDS
    assert cr.split_at_sentences([page], RATE) == [page]


def test_a_page_with_no_sentence_end_inside_is_left_alone(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(cr, "sentence_ends_inside", lambda _run, _start, _end: 0)
    page = said("そうですね首輪です", 0)
    assert cr.split_at_sentences([page], RATE) == [page]


def test_a_page_reading_across_a_silence_is_reported() -> None:
    assert [kind for _, kind, _ in findings([SPANNING])] == ["silence inside"]


def test_silence_findings_count_drops_to_zero_after_the_split() -> None:
    page = title("そうですね、首輪です", 0, 60, [0, 2, 4, 6, 8, 10, 36, 39, 42, 45])
    assert len(findings([page])) == 1
    parts = cr.split_at_silences([page], QUIET, RATE)
    assert len(findings(parts)) == 0


def test_a_clean_page_reports_nothing() -> None:
    assert findings([said("そうですね", 0)]) == []


def test_a_pause_shorter_than_the_break_is_not_reported() -> None:
    assert cr.silence_findings({"rate": RATE, "titles": [SPANNING]}, [(0.4, 0.5)]) == []


def test_the_delivery_paging_splits_the_silence_and_leaves_the_text() -> None:
    paged = cr.natural_breaks([SPANNING], STYLE, 972.0, RATE, QUIET)
    assert "".join(str(page["text"]) for page in paged).replace("\n", "") == str(
        SPANNING["text"]
    ).replace("\n", "")
    assert findings(paged) == []


def test_the_delivery_paging_keeps_position_per_page() -> None:
    paged = cr.natural_breaks([SPANNING], STYLE, 972.0, RATE, QUIET)
    assert all(float(str(page["y"])) == 100.0 for page in paged)


def test_no_pause_means_no_split_but_the_paging_still_runs() -> None:
    paged = cr.natural_breaks([SPANNING], STYLE, 972.0, RATE)
    assert "".join(str(page["text"]) for page in paged).replace("\n", "") == str(
        SPANNING["text"]
    ).replace("\n", "")


def test_a_page_reading_across_a_voiced_hole_is_split_there() -> None:
    """No silence excuses the gap -- the voice goes on across it -- so the page ends before it
    instead of holding the grapheme after it back (measured 2026-12-10: 34 holes)."""
    elsewhere = [(5.0, 6.0)]
    hole = title("そうですね、首輪です", 0, 120, [0, 4, 8, 12, 16, 20, 40, 44, 48, 52])
    paged = cr.natural_breaks([hole], STYLE, 972.0, RATE, elsewhere)
    assert [page["text"] for page in paged] == ["そうですね、", "首輪です"]
    assert cr.sparse_findings({"rate": RATE, "titles": paged}, elsewhere) == []
