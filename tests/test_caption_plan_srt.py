"""A plan is made from a delivery's SRT and audio when no caption parts remain."""

import json
from pathlib import Path

import pytest

from replay import caption_plan, caption_plan_srt, caption_revision
from replay.core import ReplayError
from replay.recordings import record

FIXTURE = Path(__file__).parent / "fixtures" / "caption-plan-v1.json"


def reference() -> dict[str, object]:
    return record(json.loads(FIXTURE.read_text(encoding="utf-8")))


@pytest.fixture(autouse=True)
def no_decoding(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(
        caption_revision, "voice_map", lambda _ffmpeg, _movie: caption_revision.VoiceMap()
    )
    monkeypatch.setattr(caption_revision, "silent_spans", lambda _ffmpeg, _movie: [])
    monkeypatch.setattr(caption_plan, "probed", lambda _movie, _ffprobe: (1080, 1920, 30, 300))


def test_onsets_are_spaced_over_the_voice_and_skip_a_gap() -> None:
    assert caption_plan_srt.voiced_onsets(0.0, 3.0, 4, [(1.0, 2.0)]) == [0.0, 0.5, 2.0, 2.5]


def test_onsets_in_all_silence_use_the_whole_cue() -> None:
    assert caption_plan_srt.voiced_onsets(1.0, 2.0, 2, [(0.0, 3.0)]) == [1.0, 1.5]


def test_a_title_per_cue_that_never_overlaps_and_an_empty_cue_goes() -> None:
    cues = [
        ("00:00:00,000 --> 00:00:01,000", "あい\nう"),
        ("00:00:00,900 --> 00:00:02,000", "え"),
        ("00:00:02,000 --> 00:00:03,000", " "),
    ]
    assert caption_plan_srt.srt_titles(cues, gaps=[], rate=30, frames=300, y=-5.0) == [
        {
            "text": "あいう",
            "startFrame": 0,
            "endFrame": 30,
            "x": 0,
            "y": -5.0,
            "graphemeFrames": [0, 10, 20],
        },
        {
            "text": "え",
            "startFrame": 30,
            "endFrame": 60,
            "x": 0,
            "y": -5.0,
            "graphemeFrames": [30],
        },
    ]


def test_a_gap_outside_the_cue_is_ignored_and_a_flat_span_keeps_its_end() -> None:
    assert caption_plan_srt.voiced_onsets(0.0, 1.0, 2, [(2.0, 3.0)]) == [0.0, 0.5]
    assert caption_plan_srt.voiced_onsets(1.0, 1.0, 2, []) == [1.0, 1.0]


def test_measured_words_reads_spans_and_refuses_a_file_without_them(tmp_path: Path) -> None:
    good = tmp_path / "good.json"
    good.write_text(
        json.dumps({"words": [{"word": "あい", "start": 1, "end": 1.4}]}), encoding="utf-8"
    )
    assert caption_plan_srt.measured_words(good) == [("あい", 1.0, 1.4)]
    shapeless = tmp_path / "shapeless.json"
    shapeless.write_text(json.dumps({"words": [1]}), encoding="utf-8")
    with pytest.raises(ReplayError, match="a word must be an object"):
        caption_plan_srt.measured_words(shapeless)
    wordless = tmp_path / "wordless.json"
    wordless.write_text(json.dumps({}), encoding="utf-8")
    with pytest.raises(ReplayError, match="no words"):
        caption_plan_srt.measured_words(wordless)


def test_measured_onsets_read_a_cue_at_the_pace_it_was_said() -> None:
    measured = caption_plan_srt.measured_onsets(
        list("あいうえ"), [("あい", 1.0, 1.4), ("うえ", 1.4, 1.8)], 0, []
    )
    assert measured is not None
    assert measured == ([1.0, 1.2, 1.4, 1.6], 2)


def test_a_cue_may_end_inside_a_word_the_transcription_joined() -> None:
    """cohere says 「ゃ嬉」 where the cue says 「ゃ」「嬉」; the cue keeps its measured pace rather
    than its own SRT time, which read 「そ」 1.2s before the voice (measured 2026-12-11)."""
    words = [("そ", 155.26, 155.42), ("り", 155.42, 155.50), ("ゃ嬉", 155.50, 155.58)]
    assert caption_plan_srt.measured_onsets(["そ", "り", "ゃ"], words, 0, []) == (
        [155.26, 155.42, 155.50],
        (2, 1),
    )
    measured = caption_plan_srt.measured_onsets(["嬉"], words, (2, 1), [], 155.50)
    assert measured is not None
    assert measured[0] == [pytest.approx(155.54)]
    assert measured[1] == 3


def test_a_voiced_hole_is_capped_but_a_silent_one_is_kept() -> None:
    """The model leaves holes of up to a second inside continuous speech, so a span the audio does
    not pause in is pulled back; a real pause is where the page may wait."""
    words = [("あ", 1.0, 1.2), ("い", 3.0, 3.2)]
    assert caption_plan_srt.measured_onsets(["あ", "い"], words, 0, []) == ([1.0, 1.35], 2)
    quiet = [(1.2, 3.0)]
    assert caption_plan_srt.measured_onsets(["あ", "い"], words, 0, quiet) == ([1.0, 3.0], 2)


def test_words_that_do_not_line_up_with_the_cue_are_refused() -> None:
    assert caption_plan_srt.measured_onsets(["あ", "い"], [("あう", 1.0, 1.4)], 0, []) is None
    assert caption_plan_srt.measured_onsets(["あ", "い"], [("あ", 1.0, 1.2)], 0, []) is None


def test_an_edited_cue_is_aligned_to_the_words_around_it() -> None:
    """A delivery's SRT is corrected and summarised, so its text is never the transcription's;
    the cue is aligned to the words that touch it and keeps their pace."""
    words = [("あい", 1.0, 1.4), ("うえ", 1.4, 1.8)]
    assert caption_plan_srt.measured_onsets(["あ", "い", "え"], words, 0, []) is None
    assert caption_plan_srt.measured_onsets(["あ", "い", "え"], words, 0, [], 0.0, (1.0, 1.8)) == (
        [1.0, 1.2, pytest.approx(1.55)],
        2,
    )


def test_a_cue_that_was_rewritten_is_not_forced_onto_the_words() -> None:
    assert (
        caption_plan_srt.measured_onsets(
            list("かきくけ"), [("あい", 1.0, 1.4)], 0, [], 0.0, (1.0, 1.4)
        )
        is None
    )


def test_a_grapheme_with_no_word_is_read_across_the_cue() -> None:
    spaced, cursor = caption_plan_srt.aligned_onsets(
        list("あいう"), [("あ", 1.0, 1.2)], (1.0, 3.0), []
    ) or ([], 0)
    assert spaced[0] == 1.0
    assert spaced[1] < spaced[2] < 3.0
    assert cursor == 1


def test_the_aligned_path_keeps_a_pause_the_audio_has() -> None:
    words = [("あい", 1.0, 1.4), ("うえ", 1.4, 1.8)]
    quiet = [(1.2, 1.6)]
    assert caption_plan_srt.measured_onsets(
        ["あ", "い", "え"], words, 0, quiet, 0.0, (1.0, 1.8)
    ) == ([1.0, 1.2, 1.6], 2)


def test_a_page_after_a_long_cue_keeps_its_own_measured_times() -> None:
    """The page before it ended long before this cue, and capping from that onset would drag every
    grapheme back onto the cue's start and collapse it (measured 2026-12-10: 59 holes)."""
    words = [("あい", 1.0, 1.4), ("うえ", 20.0, 20.4)]
    assert caption_plan_srt.aligned_onsets(list("うえ"), words, (20.0, 20.4), [], 1.0) == (
        [20.0, pytest.approx(20.2)],
        2,
    )


def test_a_word_of_no_marks_is_skipped_and_a_break_reads_on_the_grapheme_before() -> None:
    skipped = caption_plan_srt.measured_onsets(["あ"], [(" ", 0.5, 0.6), ("あ", 1.0, 1.2)], 0, [])
    assert skipped == ([1.0], 2)
    assert caption_plan_srt.measured_onsets(["あ", "\n", "い"], [("あい", 1.0, 1.4)], 0, []) == (
        [1.0, 1.0, 1.2],
        1,
    )


def test_a_movie_with_word_spans_reads_its_cue_at_that_pace(tmp_path: Path) -> None:
    movie = tmp_path / "m-review.mp4"
    movie.touch()
    movie.with_suffix(".srt").write_text(
        "1\n00:00:01,000 --> 00:00:02,000\nあい\n\n", encoding="utf-8"
    )
    movie.with_suffix(".words.json").write_text(
        json.dumps({"words": [{"word": "あい", "start": 1.0, "end": 1.6}]}), encoding="utf-8"
    )
    assert caption_plan_srt.main([str(movie), "--style-from", str(FIXTURE)]) == 0
    plan = json.loads(movie.with_suffix(".captions.json").read_text(encoding="utf-8"))
    assert plan["titles"][0]["graphemeFrames"] == [30, 39]


def test_a_movie_whose_srt_was_edited_still_reads_its_words(tmp_path: Path) -> None:
    movie = tmp_path / "m-review.mp4"
    movie.touch()
    movie.with_suffix(".srt").write_text(
        "1\n00:00:01,000 --> 00:00:03,000\nあいえ\n\n", encoding="utf-8"
    )
    movie.with_suffix(".words.json").write_text(
        json.dumps(
            {
                "words": [
                    {"word": "あい", "start": 1.0, "end": 1.4},
                    {"word": "うえ", "start": 1.4, "end": 1.8},
                ]
            }
        ),
        encoding="utf-8",
    )
    assert caption_plan_srt.main([str(movie), "--style-from", str(FIXTURE)]) == 0
    plan = json.loads(movie.with_suffix(".captions.json").read_text(encoding="utf-8"))
    frames = plan["titles"][0]["graphemeFrames"]
    assert frames[0] == 30
    assert frames[1] == 36
    assert frames[2] < 90


def test_the_style_follows_the_long_edge() -> None:
    style = caption_plan_srt.scaled_style(reference(), 3840, 2160)
    assert style["fontSize"] == 165.91160220994475
    assert style["gradientTop"] == "#97D8F7"


def test_a_movie_with_only_an_srt_gets_a_drawn_plan_at_the_current_revision(tmp_path: Path) -> None:
    movie = tmp_path / "m-review.mp4"
    movie.touch()
    movie.with_suffix(".srt").write_text(
        "1\n00:00:01,000 --> 00:00:02,000\nこんにちは\n\n", encoding="utf-8"
    )
    assert caption_plan_srt.main([str(movie), "--style-from", str(FIXTURE)]) == 0
    plan = json.loads(movie.with_suffix(".captions.json").read_text(encoding="utf-8"))
    assert plan["burned"] is False
    assert plan["captionRevision"] == caption_plan.REVISION
    assert plan["movie"] == "m-review.mp4"
    assert plan["titles"][0]["text"] == "こんにちは"
    assert plan["titles"][0]["y"] == -576.0


def test_the_drawn_plan_carries_the_frames_safe_margins(tmp_path: Path) -> None:
    movie = tmp_path / "m-review.mp4"
    movie.touch()
    movie.with_suffix(".srt").write_text(
        "1\n00:00:01,000 --> 00:00:02,000\nこんにちは\n\n", encoding="utf-8"
    )
    assert caption_plan_srt.main([str(movie), "--style-from", str(FIXTURE)]) == 0
    plan = json.loads(movie.with_suffix(".captions.json").read_text(encoding="utf-8"))
    margins = caption_plan.margins(1080, 1920)
    assert {key: plan[key] for key in margins} == margins


def test_a_plan_written_without_margins_gets_them(tmp_path: Path) -> None:
    movie = tmp_path / "synthetic-review.mp4"
    movie.touch()
    movie.with_suffix(".srt").write_text(
        "1\n00:00:00,000 --> 00:00:01,000\nふぅ\n\n", encoding="utf-8"
    )
    margins = caption_plan.margins(1080, 1920)
    bare = {
        **{key: value for key, value in reference().items() if key not in margins},
        "burned": True,
        "nameplate": None,
        "titles": [
            {
                "text": "ふぅ",
                "startFrame": 14,
                "endFrame": 34,
                "x": 7.0,
                "y": 9.0,
                "graphemeFrames": [14, 18],
            }
        ],
    }
    movie.with_suffix(".captions.json").write_text(json.dumps(bare), encoding="utf-8")
    assert caption_plan_srt.main([str(movie), "--style-from", str(FIXTURE)]) == 0
    plan = json.loads(movie.with_suffix(".captions.json").read_text(encoding="utf-8"))
    margins = caption_plan.margins(plan["width"], plan["height"])
    assert {key: plan[key] for key in margins} == margins


def test_a_burned_plan_keeps_its_titles_and_becomes_drawn(tmp_path: Path) -> None:
    movie = tmp_path / "synthetic-review.mp4"
    movie.touch()
    movie.with_suffix(".srt").write_text(
        "1\n00:00:00,000 --> 00:00:01,000\nふぅ\n\n", encoding="utf-8"
    )
    burned = {
        **reference(),
        "burned": True,
        "nameplate": None,
        "titles": [
            {
                "text": "ふぅ",
                "startFrame": 14,
                "endFrame": 34,
                "x": 7.0,
                "y": 9.0,
                "graphemeFrames": [14, 18],
            }
        ],
    }
    movie.with_suffix(".captions.json").write_text(json.dumps(burned), encoding="utf-8")
    assert caption_plan_srt.main([str(movie), "--style-from", str(FIXTURE)]) == 0
    plan = json.loads(movie.with_suffix(".captions.json").read_text(encoding="utf-8"))
    assert plan["burned"] is False
    assert plan["titles"][0]["x"] == 7.0


def test_a_movie_with_no_srt_fails_alone(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    missing = tmp_path / "gone-review.mp4"
    assert caption_plan_srt.main([str(missing), "--style-from", str(FIXTURE)]) == 1
    assert capsys.readouterr().out.startswith("FAIL ")
    with pytest.raises(ReplayError, match="no SRT"):
        caption_plan_srt.write_plan(missing, reference=reference(), terms=(), ffprobe="ffprobe")


def test_a_movie_keeping_its_music_is_not_measured(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    def refuse(_ffmpeg: str, _movie: Path) -> None:
        raise AssertionError("measured")

    monkeypatch.setattr(caption_revision, "voice_map", refuse)
    monkeypatch.setattr(caption_revision, "silent_spans", refuse)
    movie = tmp_path / "m-review.mp4"
    movie.touch()
    movie.with_suffix(".srt").write_text(
        "1\n00:00:01,000 --> 00:00:02,000\nこんにちは\n\n", encoding="utf-8"
    )
    arguments = [str(movie), "--style-from", str(FIXTURE), "--music-kept"]
    assert caption_plan_srt.main(arguments) == 0
    plan = json.loads(movie.with_suffix(".captions.json").read_text(encoding="utf-8"))
    assert plan["titles"][0]["graphemeFrames"] == [30, 36, 42, 48, 54]


def test_a_silence_inside_a_word_does_not_space_the_word(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """A measured gap inside a word is an artifact: spacing the word over it left a hole between
    the word's own characters (6/55 "いら|っしゃい", 0:08 "ミル|ク")."""
    monkeypatch.setattr(caption_revision, "word_end", lambda _text, index: index in {0, 3})
    assert caption_plan_srt.word_gaps("あいうえ", [(0.5, 0.6)], [0.0, 0.2, 0.6, 0.8]) == []
    assert caption_plan_srt.word_gaps("あいうえ", [(0.5, 0.6)], [0.0, 0.1, 0.2, 0.3]) == [
        (0.5, 0.6)
    ]


def test_a_page_starts_when_its_first_grapheme_appears() -> None:
    """A cue beginning before the words are said drew nothing until the first grapheme arrived:
    the Viewer showed a blank where the plan said a caption was on (measured 2026-12-13, up to
    0.6 s over 25 pages of youtube-FDBz5R8uqpk)."""
    titles = caption_plan_srt.srt_titles(
        [("00:00:00,000 --> 00:00:01,000", "二十")],
        gaps=[],
        rate=30,
        frames=300,
        y=-5.0,
        words=[("二十", 0.5, 0.9)],
    )
    assert titles[0]["startFrame"] == caption_plan.rows_of(titles[0]["graphemeFrames"])[0] == 15
