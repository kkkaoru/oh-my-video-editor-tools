"""A caption plan for a delivery with no caption parts left: from its SRT and its audio.

Old deliveries burned their captions and their render work is gone, so only the movie and the SRT
remain. Each cue's graphemes are spaced over the voice inside it, then ``caption_revision`` pages
and times them as for any plan. A plan that already exists describes the burned pixels: its titles
are kept and it becomes drawn. The movie is not touched, and may show both (user, 2026-11-08).

    python -m replay.caption_plan_srt MOVIE... --style-from PLAN [--glossary FILE]... \
        [--ffprobe PATH] [--music-kept]

``--music-kept`` is for a movie whose audio keeps its BGM: it hides the silences and its sounds pass
for voice, so nothing is measured and graphemes are spaced over each cue.
"""

import argparse
import json
from collections.abc import Sequence
from pathlib import Path

from replay import asr_dtw_timing, caption_plan, caption_revision
from replay.core import ReplayError
from replay.recordings import record

# shortcut: no face data remains, so captions sit in the lower third, clear of the burned ones
# above the face; the Viewer's 位置 moves them. Read a face track if these old videos get one.
LOWER_THIRD = -0.3
PIXEL_STYLE_KEYS = ("fontSize", "keyline", "rim", "shadowOffsetY", "shadowSigma", "whiteBorder")


def scaled_style(reference: dict[str, object], width: int, height: int) -> dict[str, object]:
    """The reference plan's style on a canvas of this size: its pixels follow the long edge."""
    scale = max(width, height) / max(
        caption_plan.integer(reference["width"], "width"),
        caption_plan.integer(reference["height"], "height"),
    )
    style = record(reference["style"])
    return {
        **style,
        **{key: float(str(style[key])) * scale for key in PIXEL_STYLE_KEYS},
    }


def voiced_onsets(
    begin: float, end: float, count: int, gaps: Sequence[tuple[float, float]]
) -> list[float]:
    """``count`` onsets spaced evenly over the voice in ``begin`` to ``end``; all of it if the gaps
    leave none."""
    spans: list[tuple[float, float]] = []
    at = begin
    for start, stop in gaps:
        if stop <= begin or start >= end:
            continue
        if start > at:
            spans.append((at, start))
        at = max(at, stop)
    if at < end:
        spans.append((at, end))
    spans = spans or [(begin, end)]
    total = sum(stop - start for start, stop in spans)
    onsets: list[float] = []
    for index in range(count):
        left = total * index / count
        for start, stop in spans:
            if left < stop - start:
                onsets.append(start + left)
                break
            left -= stop - start
        else:
            onsets.append(spans[-1][1])
    return onsets


def word_gaps(
    text: str, gaps: Sequence[tuple[float, float]], onsets: Sequence[float]
) -> list[tuple[float, float]]:
    """The gaps that separate two words of ``text``: a silence inside a word is a measurement
    artifact, and spacing the word over it left a hole between its own characters (6/55
    "いら|っしゃい", 0:08 "ミル|ク"). ``onsets`` are the spacing the gaps made."""
    return [
        (start, stop)
        for start, stop in gaps
        if (said := sum(1 for at in onsets if at < start))
        and caption_revision.word_end(text, said - 1)
    ]


Word = tuple[str, float, float]
# Where the next cue starts: a word index, or that index with the characters a previous cue
# already took from the word. A transcription and a cue split words differently (cohere says
# 「ゃ嬉」 where the cue says 「ゃ」「嬉」), so a cue may end inside a word.
Cursor = int | tuple[int, int]

# A grapheme waits no longer than this for the next one unless the delivered audio is silent
# between them: the model's spans leave holes of up to a second inside continuously spoken
# phrases (6/38 "やつが鳴|らない"), and a hole the audio does not have holds the caption still
# while the voice goes on.
MEASURED_GAP = caption_revision.PHRASE_PAUSE_SECONDS

# Words this far outside a cue may still be what the cue says: an edited SRT and a transcription of
# the same audio disagree on where a sentence starts and ends.
ALIGN_MARGIN = 2.0
# A cue whose graphemes mostly find no word is a summary line or a rewrite, not speech.
ALIGN_SHARE = 0.3


def measured_words(path: Path) -> list[Word]:
    """The word spans a transcription kept beside its SRT (``cohere_asr --json``)."""
    payload = json.loads(path.read_text(encoding="utf-8"))
    found = payload.get("words") if isinstance(payload, dict) else None
    if not isinstance(found, list):
        raise ReplayError(f"{path}: no words")
    spans: list[Word] = []
    for word in found:
        if not isinstance(word, dict):
            raise ReplayError(f"{path}: a word must be an object")
        spans.append((str(word["word"]), float(str(word["start"])), float(str(word["end"]))))
    return spans


def exact_onsets(
    marks: Sequence[str],
    words: Sequence[Word],
    cursor: Cursor,
    quiet: Sequence[tuple[float, float]],
    previous: float = 0.0,
) -> tuple[list[float], Cursor] | None:
    """Onsets for ``marks`` read off the measured word spans from ``cursor`` on, with where the
    next cue starts, or None when the words do not line up with the cue.

    A cue is a run of whole words (``cohere_asr.cues``), so its graphemes are the words' own; each
    word's graphemes are spaced over that word's measured span, so a cue is read at the pace it was
    said instead of evenly over the whole cue. A span the audio does not pause in is capped at
    ``MEASURED_GAP``, so the model's holes cannot stall the page. ``previous`` is the last onset
    already shown, so the cap holds across a cue boundary too. A word the cue ends inside keeps
    its measured span for both cues: dropping it for the whole cue made the page read at the cue's
    own SRT time, up to 1.2s before the voice (measured 2026-12-11: 「そ」155.26 read at 154.06).
    """
    said = [mark for mark in marks if mark.strip()]
    onsets: list[float] = []
    index, taken = _cursor(cursor)
    while len(onsets) < len(said):
        if index >= len(words):
            return None
        word, begin, stop = words[index]
        word_marks = _word_marks(word)
        if len(word_marks) <= taken:
            index, taken = index + 1, 0
            continue
        if previous and (
            caption_revision.silence_share(previous, begin, quiet)
            < caption_revision.HOLE_SILENCE_SHARE
        ):
            begin = min(begin, previous + MEASURED_GAP)
        step = min(max((stop - begin) / len(word_marks), 0.0), MEASURED_GAP)
        left = word_marks[taken:]
        said_left = said[len(onsets) :]
        if said_left[: len(left)] != left[: len(said_left)]:
            return None
        take = min(len(left), len(said_left))
        onsets.extend(begin + step * (taken + at) for at in range(take))
        previous = begin + step * (taken + take - 1)
        taken += take
        if taken >= len(word_marks):
            index, taken = index + 1, 0
    return filled(marks, onsets), index if not taken else (index, taken)


def _cursor(cursor: Cursor) -> tuple[int, int]:
    return cursor if isinstance(cursor, tuple) else (cursor, 0)


def _word_marks(word: str) -> list[str]:
    return [mark for mark in caption_revision.graphemes(word) if mark.strip()]


def filled(marks: Sequence[str], onsets: Sequence[float]) -> list[float]:
    """One onset per mark: a mark that is only spacing repeats the one before it."""
    placed: list[float] = []
    at = 0
    for mark in marks:
        if mark.strip():
            placed.append(onsets[at])
            at += 1
        else:
            placed.append(placed[-1] if placed else onsets[0])
    return placed


def aligned_onsets(
    marks: Sequence[str],
    words: Sequence[Word],
    span: tuple[float, float],
    quiet: Sequence[tuple[float, float]],
    previous: float = 0.0,
) -> tuple[list[float], int] | None:
    """Onsets for ``marks`` mapped onto the measured words that touch ``span``, with the word the
    next cue starts at, or None when too little of the cue was said as transcribed.

    An edited SRT and a transcription of the same audio never agree character for character (a
    correction, a summary line), so ``exact_onsets`` gives up on every cue of such a plan. The cue
    is aligned to the words around it instead and only the graphemes that found a word take its
    measured time; the others are read between them, across the cue.
    """
    said = [mark for mark in marks if mark.strip()]
    begin, end = span
    near = [
        index
        for index, (_word, start, stop) in enumerate(words)
        if stop >= begin - ALIGN_MARGIN and start <= end + ALIGN_MARGIN
    ]
    letters: list[str] = []
    times: list[float] = []
    for index in near:
        word, start, stop = words[index]
        word_marks = [mark for mark in caption_revision.graphemes(word) if mark.strip()]
        if not word_marks:
            continue
        step = min(max((stop - start) / len(word_marks), 0.0), MEASURED_GAP)
        letters.extend(word_marks)
        times.extend(start + step * taken for taken in range(len(word_marks)))
    matched = asr_dtw_timing.matched_characters("".join(said), "".join(letters))
    anchors = [(at, times[found]) for at, found in enumerate(matched) if found is not None]
    if len(anchors) < max(1, round(len(said) * ALIGN_SHARE)):
        return None
    # The cue's own ends bracket the words it found, so a grapheme with no word is read across the
    # cue instead of stalling on the nearest one.
    anchors = [(-1, min(begin, anchors[0][1])), *anchors, (len(said), max(end, anchors[-1][1]))]
    spaced: list[float] = []
    for position in range(len(said)):
        when = asr_dtw_timing.time_at(position, anchors)
        spaced.append(begin if when is None else when)
    for at in range(len(spaced)):
        # The cue's own begin brackets its first grapheme: a previous page that ended long before it
        # would drag the whole page back onto its start (measured 2026-12-10: 59 holes).
        before = max(previous, begin) if at == 0 else spaced[at - 1]
        if before and (
            caption_revision.silence_share(before, spaced[at], quiet)
            < caption_revision.HOLE_SILENCE_SHARE
        ):
            spaced[at] = min(spaced[at], before + MEASURED_GAP)
    after = [index for index in near if words[index][1] > end]
    return filled(marks, spaced), after[0] if after else len(words)


def measured_onsets(
    marks: Sequence[str],
    words: Sequence[Word],
    cursor: Cursor,
    quiet: Sequence[tuple[float, float]],
    previous: float = 0.0,
    span: tuple[float, float] | None = None,
) -> tuple[list[float], Cursor] | None:
    """``exact_onsets``, then, with ``span``, ``aligned_onsets`` for a cue whose text was edited."""
    exact = exact_onsets(marks, words, cursor, quiet, previous)
    if exact is not None or span is None:
        return exact
    return aligned_onsets(marks, words, span, quiet, previous)


def srt_titles(
    cues: Sequence[tuple[str, str]],
    *,
    gaps: Sequence[tuple[float, float]],
    rate: int,
    frames: int,
    y: float,
    words: Sequence[Word] = (),
    quiet: Sequence[tuple[float, float]] = (),
) -> list[dict[str, object]]:
    """One single-line title per cue, on the delivery's frames and never overlapping; with
    ``words``, each word reads on its measured span and ``gaps`` only when they do not line up,
    and a span the audio does not pause in (``quiet``) is capped."""
    titles: list[dict[str, object]] = []
    closed = 0
    cursor: Cursor = 0
    said = 0.0
    for times, text in cues:
        begin, end = (caption_revision.cue_seconds(part) for part in times.split(" --> "))
        marks = caption_revision.graphemes("".join(text.split("\n")).strip())
        first, last = max(round(begin * rate), closed), min(round(end * rate), frames)
        if not marks or first >= last:
            continue
        measured = (
            measured_onsets(marks, words, cursor, quiet, said, (begin, end)) if words else None
        )
        if measured is not None:
            spaced, cursor = measured
            first = max(min(first, round(spaced[0] * rate)), closed)
        else:
            spaced = voiced_onsets(first / rate, last / rate, len(marks), gaps)
            spaced = voiced_onsets(
                first / rate, last / rate, len(marks), word_gaps(text, gaps, spaced)
            )
        # The model may time a word before the one it follows (overlapping spans); a grapheme
        # cannot be shown before its predecessor, so the measured times are read in order.
        onsets = caption_plan.distinct(
            sorted(min(max(round(at * rate), first), last - 1) for at in spaced),
            last,
        )
        titles.append(
            {
                "text": "".join(marks),
                # The first grapheme's own onset: a page declared from the cue's begin but with
                # no grapheme yet draws nothing, so the Viewer showed a blank where the plan said
                # a caption was on (measured 2026-12-13: 25 pages of youtube-FDBz5R8uqpk, up to
                # 0.6 s of nothing).
                "startFrame": onsets[0],
                "endFrame": last,
                "x": 0,
                "y": y,
                "graphemeFrames": onsets,
            }
        )
        closed = last
        said = onsets[-1] / rate
    return titles


def drawn_plan(
    movie: Path,
    *,
    reference: dict[str, object],
    ffprobe: str,
    voice: caption_revision.VoiceMap,
    words: Sequence[Word] = (),
    from_srt: bool = False,
    srt: Path | None = None,
) -> dict[str, object]:
    """The plan before any revision: the existing one's titles, or the SRT's.

    ``from_srt`` keeps the existing plan's canvas, style and nameplate but re-derives every title
    from the SRT, so the plan is a function of the SRT, the delivered audio and the style alone
    and re-running reproduces it byte for byte.
    """
    existing = movie.with_suffix(caption_plan.SUFFIX)
    found = (
        caption_plan.validate(json.loads(existing.read_text(encoding="utf-8")))
        if existing.is_file()
        else None
    )
    if found is not None and not from_srt:
        return {
            **caption_plan.margins(
                caption_plan.integer(found["width"], "width"),
                caption_plan.integer(found["height"], "height"),
            ),
            **found,
            "burned": False,
            caption_plan.REVISION_KEY: 0,
        }
    if found is not None:
        width = caption_plan.integer(found["width"], "width")
        height = caption_plan.integer(found["height"], "height")
        rate = caption_plan.integer(found["rate"], "rate")
        frames = caption_plan.integer(found["frames"], "frames")
        style, nameplate = record(found["style"]), found["nameplate"]
    else:
        width, height, rate, frames = caption_plan.probed(movie, ffprobe)
        style, nameplate = scaled_style(reference, width, height), None
    source = movie.with_suffix(".srt") if srt is None else srt
    cues = caption_revision.srt_cues(source.read_text(encoding="utf-8"))
    return {
        "version": caption_plan.VERSION,
        "clock": caption_plan.CLOCK,
        "movie": movie.name,
        "burned": False,
        "width": width,
        "height": height,
        "rate": rate,
        "frames": frames,
        "style": style,
        "titles": srt_titles(
            cues,
            gaps=voice.gaps,
            rate=rate,
            frames=frames,
            y=LOWER_THIRD * height,
            words=words,
            quiet=voice.quiet,
        ),
        "nameplate": nameplate,
        **caption_plan.margins(width, height),
    }


def write_plan(
    movie: Path,
    *,
    reference: dict[str, object],
    terms: Sequence[str],
    ffprobe: str,
    music_kept: bool = False,
    voice: caption_revision.VoiceMap | None = None,
    words: Sequence[Word] = (),
    from_srt: bool = False,
    srt: Path | None = None,
) -> str:
    """Write the movie's current plan beside it; the SRT stays, so its summaries stay valid.

    ``voice`` is the delivered audio's measurement when the caller already has it (the layout
    report names what the breaks and advances came from, so it measures once).
    """
    source = movie.with_suffix(".srt") if srt is None else srt
    if not source.is_file():
        raise ReplayError(f"{movie}: no SRT beside it")
    if voice is None:
        voice = (
            caption_revision.VoiceMap()
            if music_kept
            else caption_revision.voice_map("ffmpeg", movie)
        )
    plan = drawn_plan(
        movie,
        reference=reference,
        ffprobe=ffprobe,
        voice=voice,
        words=words,
        from_srt=from_srt,
        srt=srt,
    )
    spoken = "".join(text for _, text in caption_revision.srt_cues(source.read_text("utf-8")))
    new, _ = caption_revision.upgraded(
        plan,
        spoken,
        silences=[] if music_kept else caption_revision.silent_spans("ffmpeg", movie),
        terms=terms,
        voice=voice,
    )
    path = movie.with_suffix(caption_plan.SUFFIX)
    caption_revision.replace(path, json.dumps(new, ensure_ascii=False, indent=1, allow_nan=False))
    return f"{path}: {len(caption_plan.rows(new['titles'], 'titles'))} titles"


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("movies", nargs="+", type=Path)
    parser.add_argument("--style-from", type=Path, required=True)
    parser.add_argument("--glossary", action="append", default=[])
    parser.add_argument("--ffprobe", default="ffprobe")
    parser.add_argument("--music-kept", action="store_true")
    parser.add_argument(
        "--words",
        type=Path,
        help="measured word spans beside each SRT (default: the movie's .words.json)",
    )
    parser.add_argument(
        "--srt",
        type=Path,
        nargs="+",
        help="SRT to read instead of each movie's own, one per movie: a transcript whose cue "
        "clocks are the measured ones needs no drift correction",
    )
    args = parser.parse_args(argv)
    reference = caption_plan.validate(json.loads(args.style_from.read_text(encoding="utf-8")))
    terms = caption_revision.glossary_terms(args.glossary)
    failed = 0
    for index, movie in enumerate(args.movies):
        try:
            print(
                write_plan(
                    movie,
                    reference=reference,
                    terms=terms,
                    ffprobe=args.ffprobe,
                    music_kept=args.music_kept,
                    words=measured_words(args.words or movie.with_suffix(".words.json"))
                    if (args.words or movie.with_suffix(".words.json")).is_file()
                    else (),
                    srt=None if not args.srt or index >= len(args.srt) else args.srt[index],
                )
            )
        except (ReplayError, OSError, ValueError) as error:
            failed += 1
            print(f"FAIL {movie}: {error}")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
