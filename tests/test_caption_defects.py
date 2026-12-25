import json
from pathlib import Path
from typing import Any

import pytest

from replay.caption_defects import (
    Finding,
    applied,
    audited,
    beside,
    broken,
    flattened,
    holes,
    late,
    main,
    overlaps,
    reveal,
    rewrapped,
    stale,
)


def titles_of(*titles: tuple[int, int, str]) -> list[dict[str, Any]]:
    return [{"startFrame": start, "endFrame": end, "text": text} for start, end, text in titles]


def plan_of(*titles: tuple[int, int, str]) -> dict[str, Any]:
    return {"rate": 30, "frames": 300, "titles": titles_of(*titles)}


def edits_of(
    removed: list[tuple[int, str]] | None = None, added: list[tuple[int, int, str]] | None = None
) -> dict[str, Any]:
    return {
        "titles": [
            {"startFrame": start, "text": text, "removed": True} for start, text in removed or []
        ],
        "added": [{"startFrame": s, "endFrame": e, "text": t} for s, e, t in added or []],
    }


def test_a_merged_piece_that_stops_early_leaves_the_rest_uncaptioned() -> None:
    plan = plan_of((10, 20, "見て"), (20, 40, "可愛い!"), (60, 70, "あ"))
    edits = edits_of(removed=[(10, "見て"), (20, "可愛い!")], added=[(10, 20, "見て！かわいい！")])
    found = holes(plan, edits)
    assert [(one.kind, one.start, one.end) for one in found] == [("edit-hole", 20, 40)]
    assert "frame 20 has no caption" in found[0].detail


def test_a_piece_that_covers_what_it_replaced_leaves_no_hole() -> None:
    plan = plan_of((10, 20, "見て"), (20, 40, "可愛い!"))
    edits = edits_of(removed=[(10, "見て"), (20, "可愛い!")], added=[(10, 40, "見て！かわいい！")])
    assert holes(plan, edits) == []
    assert [title["text"] for title in applied(plan, edits)] == ["見て！かわいい！"]


def test_an_edit_for_other_words_at_the_same_start_frame_is_not_applied() -> None:
    plan = plan_of((10, 20, "エンジンをかけようと"), (20, 30, "していたところを"))
    edits = {
        "titles": [
            {
                "startFrame": 10,
                "text": "エンジンを\nかけようとして",
                "parts": [
                    {"text": "エンジンを", "startFrame": 10, "endFrame": 15},
                    {"text": "かけようとして", "startFrame": 15, "endFrame": 21},
                ],
            }
        ]
    }
    assert [one["text"] for one in applied(plan, edits)] == [
        "エンジンをかけようと",
        "していたところを",
    ]


def test_two_captions_on_screen_at_once_are_named() -> None:
    found = overlaps(titles_of((10, 30, "あ"), (20, 40, "い")))
    assert [(one.kind, one.start, one.end) for one in found] == [("overlap", 20, 30)]
    assert "あ / い" in found[0].text


def test_a_cue_the_edits_no_longer_say_is_stale() -> None:
    cues = [{"start": 0.33, "end": 0.66, "text": "見て"}, {"start": 0.7, "end": 1.3, "text": "あ"}]
    found = stale(cues, titles_of((10, 20, "見て！かわいい！"), (60, 70, "あ")), 30)
    assert [(one.kind, one.text) for one in found] == [("stale-srt", "見て")]
    assert "cue at 0.330 s" in found[0].detail


def test_a_line_that_breaks_on_the_wrong_side_is_named() -> None:
    found = broken(
        titles_of((0, 10, "あ\n、そこは"), (10, 20, "まだ（"), (20, 30, "一\n二\n三\n四"))
    )
    assert [one.start for one in found] == [0, 20]
    # A line closing on `、` is right; one opening on it, and a fourth line, are not.
    assert found[1].detail == "too many lines"
    assert broken(titles_of((0, 10, "、あ")))[0].start == 0
    # Three lines is what the style pages into, so it is not a break defect.
    assert broken(titles_of((0, 10, "一\n二\n三"))) == []


def test_a_line_the_plan_cannot_draw_at_its_own_face_is_named() -> None:
    # The Viewer draws the preset at the plan's own face, so a line the plan wrapped wider than the
    # safe zone cannot be drawn as planned: the renderer splits it where the plan never chose
    # (youtube-Admr9GwV4ks, 12:03.431: `ね` was pushed onto a line of its own this way).
    plan = plan_of(
        (0, 30, "ポストカードね\nもともとは"),
        (30, 60, "あ" * 14),
    )
    plan.update(
        {
            "width": 1080,
            "safeLeft": 54,
            "safeRight": 54,
            "style": {"fontSize": 82.95580110497238},
        }
    )
    named = rewrapped(plan)
    # `ポストカードね` is 7 characters = 581 px, so it keeps the plan's break and is no defect.
    assert [finding.text for finding in named] == ["あ" * 14]
    assert named[0].kind == "overflow"
    assert "1161" in named[0].detail and "972" in named[0].detail


def test_a_plan_with_no_canvas_is_not_measured() -> None:
    # A synthetic plan without a canvas has no safe zone to measure against; the detector stays
    # quiet rather than refusing the plan.
    assert rewrapped(plan_of((0, 30, "もうどちらにしろ3枚必要"))) == []


def test_every_detector_runs_on_the_same_files() -> None:
    plan = plan_of((0, 10, "あ\n、い"), (20, 40, "見て"), (40, 60, "可愛い!"))
    edits = edits_of(removed=[(20, "見て"), (40, "可愛い!")], added=[(20, 23, "見て！")])
    cues = [{"start": 0.0, "end": 0.3, "text": "いあ"}]
    kinds = {one.kind for one in audited(plan, edits, cues)}
    assert kinds == {"edit-hole", "stale-srt", "line-break"}


def test_the_files_are_read_beside_the_movie(tmp_path: Path) -> None:
    movie = tmp_path / "clip-review.mp4"
    plan, edits, srt = beside(movie)
    assert (plan.name, edits.name, srt.name) == (
        "clip-review.captions.json",
        "clip-review.caption-edits.json",
        "clip-review.srt",
    )
    plan.write_text(json.dumps(plan_of((10, 20, "見て"), (20, 40, "可愛い!"))))
    edits.write_text(
        json.dumps(edits_of(removed=[(10, "見て"), (20, "可愛い!")], added=[(10, 20, "見て！")]))
    )
    srt.write_text("1\n00:00:00,333 --> 00:00:00,666\nあ\n")
    assert main([str(movie)]) == 1
    assert main([str(movie), "--json"]) == 1
    assert Finding("edit-hole", 20, 40, "可愛い!", "frame 20 has no caption").kind == "edit-hole"
    # The same files without the edit that dropped the line say nothing.
    edits.write_text("{}")
    srt.write_text("1\n00:00:00,333 --> 00:00:00,666\n見て\n")
    assert main([str(movie)]) == 0
    with pytest.raises(SystemExit):
        main([str(movie), "--nope"])


def test_a_page_that_starts_before_its_first_grapheme_draws_blank() -> None:
    """The renderer counts no grapheme as visible before its own onset, so the frames between a
    page's start and its first grapheme are empty: the Viewer showed nothing where the plan said a
    caption was on (measured 2026-12-13: 25 pages of youtube-FDBz5R8uqpk, up to 0.6 s)."""
    titles = [
        {**titles_of((100, 130, "二十"))[0], "graphemeFrames": [125, 128]},
        {**titles_of((200, 230, "あ"))[0], "graphemeFrames": [200]},
    ]
    found = late(titles, rate=30)
    assert [(one.kind, one.start, one.text) for one in found] == [("late-onset", 100, "二十")]
    assert "0.83 s drawn blank" in found[0].detail


def test_a_cue_that_dropped_the_plans_break_is_named() -> None:
    """A break is the plan's own: the Viewer draws the SRT's lines, so a cue written on one line
    shows different lines from the ones paged (user, 2026-12-13: breaks are not prohibited)."""
    titles = titles_of((10, 40, "もうかわいくない\nほんとに"), (50, 60, "あ"))
    cues = [{"start": 0.3, "end": 1.3, "text": "もうかわいくないほんとに"}]
    found = flattened(cues, titles)
    assert [(one.kind, one.start, one.text) for one in found] == [
        ("flattened-break", 10, "もうかわいくない\nほんとに")
    ]
    kept = flattened([{"start": 0.3, "end": 1.3, "text": "もうかわいくない\nほんとに"}], titles)
    assert kept == []


def test_reveal_names_a_stalled_and_a_flash_page() -> None:
    fixture = json.loads(
        (Path(__file__).parent / "fixtures" / "caption-plan-v1.json").read_text(encoding="utf-8")
    )
    base = fixture["titles"][0]
    stalled = {
        **base,
        "text": "コンテンツを",
        "startFrame": 0,
        "endFrame": 30,
        "graphemeFrames": [0, 20, 22, 24, 26, 28],
    }
    assert [
        (one.kind, one.text) for one in reveal({**fixture, "frames": 300, "titles": [stalled]})
    ] == [("stalled-reveal", "コンテンツを")]
    flash = {
        **base,
        "text": "コンテンツを",
        "startFrame": 0,
        "endFrame": 30,
        "graphemeFrames": [0] * 6,
    }
    assert [one.kind for one in reveal({**fixture, "frames": 300, "titles": [flash]})] == [
        "flash-reveal"
    ]


def test_a_caption_the_edits_only_removed_is_a_deletion_not_a_hole() -> None:
    """Removing a caption is the author's edit: only a merge that stops short is a defect
    (2026-12-13: 13 deletions beside one merge were reported as holes)."""
    plan = plan_of((10, 20, "見て"), (20, 40, "可愛い!"), (60, 70, "あ"))
    edits = edits_of(removed=[(10, "見て"), (60, "あ")])
    assert holes(plan, edits) == []
