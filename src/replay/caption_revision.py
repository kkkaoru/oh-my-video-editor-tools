"""Bring a delivery's caption plan up to the current caption logic, without any render.

``captionRevision`` in ``<stem>.captions.json`` names the logic that wrote the plan (absent: 0), so
old plans can be found and upgraded in place. Revisions:

1. A page no longer leads with the replaced page's last words. Paging's ``carried`` words kept
   the old text on screen for its reading time, and read as nonsense: "なっちゃったイリアムは" for
   the spoken "イリアムは" (user, 2026-11-08). A one-grapheme page split from its word ("合" then
   "わない配信は" across a cut) joins its neighbour.
2. No grapheme appears during a digital silence of the delivered audio: "ございます" was shown over
   the second of silence after it was said (user, 2026-11-08). The transcribe app's rule that no
   caption is timed into silence, measured on the delivered audio, so no model runs.
3. Page and line breaks fall at natural places: not inside a word or phrase ("22" then "時には",
   "風呂" then "キャン"), nor before words that read with the last ("時間" then "ないよ")
   (user, 2026-11-08). Each stretch of speech is paged anew at the least cost, the transcribe app's
   way, keeping paging's breaks where they read well. Words the dictionary does not know are
   measured on the video's own text: "キャン" nearly always follows "風呂".
4. A line break before a leaning word is the last resort whatever the balance ("長い/んだよ"), and a
   line of a grapheme or two is avoided ("とか/する") (user, 2026-11-08). ``audit`` lists the rest.
5. A page holds one sentence where it can: a sentence end inside a page costs ("いやわかるー" then
   "そう"), a word that opens the next phrase does not end a page ("そんな" then "時間はない"), and
   a closing particle stays with its sentence ("さー" then "スキンケア") (user, 2026-11-08).
6. A page's first grapheme starts with its voice, measured on the delivered audio: one in a silence
   waits for the voice ("風" shown 0.8 s before it was said), and one after a voice no grapheme
   claims moves to that voice's start ("髪" shown 0.2 s after it was said) (user, 2026-11-08).
   ``edit`` applies the same rule and ``audit --voice`` lists what it would move.
7. A noun said twice at once shows once, at its first saying ("髪髪" for "髪") (user, 2026-11-08).
8. Paging starts again from the current rules, so a plan written by an older paging keeps no page
   of it: a page ends where the speech does and at a natural part-of-speech boundary rather than
   inside a phrase (user, 2026-12-08). Plans below this revision are repaged by ``upgrade``.
9. Revision 33's ``upgrade`` read no movie, so a plan it stamped was never repaged nor aligned to
   the delivered voice and still showed a page's first grapheme after the speech had begun
   (user, 2026-12-09). A plan below this revision is repaged and voice-aligned by ``upgrade``.
10. A page edge that reads badly but cannot be moved without growing a page past its line count
   is paid for in one more page instead of left leaning: the pair's spoken text is unchanged and
   the split lands on a cheap break (``split_costly_edges``, written but never wired into the
   delivery's paging). Plans below this revision are repaged by ``upgrade``.
11. ``split_costly_edges`` priced its breaks on the pair's own graphemes instead of the plan's
   vocabulary, so measured words read as unknown and the split was taken wrongly; it now prices
   them the way the pager and ``break_findings`` do. Plans below this revision are repaged.
12. A page whose only line break leans and that holds no cheap position of its own is not
   repaired: splitting it trades the leaning line for a leaning page edge, measured 84 -> 83
   with 25 more pages and new inside-word edges, and pricing its wrap with the plan's own words
   measured 85 (2026-12-09).

Paging still carries, for its burned path and its readability gate; a plan that is drawn live is
upgraded when it is written (``recording_caption_steps.caption_plan_step``). Burned plans describe
the pixels and multi-speaker plans never carried, so those only get the number.

    python -m replay.caption_revision scan ROOT...
    python -m replay.caption_revision upgrade PLAN... [--correct FROM=TO]... [--glossary FILE]...
        [--dry-run]
    python -m replay.caption_revision upgrade --all ROOT...
    python -m replay.caption_revision audit PLAN... [--glossary FILE]... [--voice]
    python -m replay.caption_revision edit PLAN --speech OLD=NEW...

``upgrade`` touches exactly the plans it is given; only ``--all`` walks a tree. ``--correct`` is an
explicit edit of one video's words, grapheme for grapheme, in its plan and SRT. ``edit`` rewrites a
stretch of speech: ``NEW`` has ``|`` between pages and ``/`` between lines, and its graphemes keep
the times of the ones they match, the rest spaced between them. ``audit --voice`` also reads the
movie for titles with no voice under them. The old files are replaced with no backup
(user, 2026-11-08).
"""

import argparse
import bisect
import difflib
import itertools
import json
import math
import re
import subprocess
import sys
from collections.abc import Callable, Iterator, Mapping, Sequence
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from fractions import Fraction
from functools import lru_cache
from itertools import accumulate
from pathlib import Path

import numpy as np
import regex

from replay import (
    asr_glossary,
    caption_display_hold,
    caption_linguistics,
    caption_plan,
    caption_safe_wrap,
    caption_timing,
    mecari,
)
from replay.asr_dtw_timing import spoken_beats
from replay.core import ReplayError
from replay.recordings import record

GRAPHEME = regex.compile(r"\X")
# Motion's line advance per font size (``CaptionPlacement.emAdvance``).
EM_ADVANCE = 1.448
# A carried word was spoken within the last pages, not necessarily the very last.
RECENT_CHARACTERS = 40
MOST_SKIPPED_CHARACTERS = 24  # spoken words no title shows, before the reading counts as wrong
WORD_REACH_SECONDS = 2.0  # transcribe app ``SPLIT_WORD_REACH_SECONDS``: no page reads across more
LONGEST_PAGE_SECONDS = 7.0  # transcribe app ``MAX_CUE_SECONDS``
LONGEST_RUN_CHARACTERS = 4000  # well inside ``caption_linguistics.MAX_TEXT_LENGTH``
SHORTEST_WORD_COUNT = 3  # fewer sightings say nothing about a word the dictionary lacks
WORD_SHARE = 0.8  # of a piece's sightings that follow the same piece
FRAGMENT_COUNT = 2  # sightings that show a piece only ever glued to the same morpheme
FRAGMENT_GRAPHEMES = 2  # a single kana is no evidence of a piece the dictionary invented
FRAGMENT_MORPHEMES = 3  # a contraction the dictionary splits spans a few morphemes ("かも|しん")
DEPENDENT_PARTS = frozenset({"助詞", "助動詞"})
GEMINATES = ("っ", "ッ")  # a sokuon belongs to the kana after it
# No Japanese word begins with these, so a break before one is always inside a word.
NO_BREAK_BEFORE = frozenset("ーっッゃゅょャュョぁぃぅぇぉァィゥェォゎヮ")
MAX_LINES = 2
THREE_LINES = 3  # a run allowing this many lines may wrap a page twice (two-speaker rows)
# Page cost weights, the transcribe app's (``captions.rs``): only their order matters much. A page
# ends at a clause rather than a particle, at a particle rather than mid-phrase, and it breaks a
# word only when nothing else fits.
CLAUSE_COST = 0.0
CLOSING_COST = 0.3
CONNECTIVE_COST = 0.6
PARTICLE_COST = 1.2
PLAIN_COST = 2.0
HEAVY_PHRASE_COST = 4.0
LEANING_COST = 6.0
WORD_COST = 15.0
KATAKANA_COST = 25.0
INSIDE_COST = 40.0
PAGE_COST = 1.0
# A break after one of these reads as a clause break, however the dictionary tagged the mark:
# "?" comes back 名詞/サ変接続, and "。" never reaches phrase_cost at all.
SENTENCE_END = frozenset("。！？!?")
COMMA = frozenset("、,，")
WIDTH_PAGE_COST = 1.5
TINY_PAGE_COST = 6.0
SHORT_PAGE_COST = 2.0
FLASH_COST = 30.0
# A break before a leaning word or inside one costs the pages it takes to avoid it, so a
# page never reads badly to save a page (user, 2026-12-08: accept more pages).
UNNATURAL_BREAK_COST = 10.0
ROOM_COST = 10.0  # a page that cannot give each of its graphemes its own frame flashes them at once
FAST_PAGE_COST = 3.0
FASTEST_PAGE_COST = 20.0
OVERLONG_PAGE_COST = 100.0
SPLIT_LINE_COST = 40.0  # above FLASH_COST: a short page reads better than a word split over lines
WORD_SPLIT_COST = (
    400.0  # a word split over a line or a page yields to any pagination that avoids it
)
FORCED_PAGE_COST = 1000.0
LINE_EMS_PER_COST = 4.0  # full-width characters of imbalance a line break accepts per unit of cost
STRAY_GRAPHEMES = 2
STRAY_MORAE = 2  # a line of one or two morae reads as a stray row, however it is written
BREATH_PAUSE_SECONDS = 0.25  # a measured volume drop this long is a breath: a natural break
SHORT_PAGE_GRAPHEMES = 4
PAGE_TARGET_SECONDS = 3.0
SHORTEST_PAGE_SECONDS = 5.0 / 6.0
SHORTEST_SPEECH_SECONDS = 0.1
FAST_READING = 12.0  # full-width characters per second
# Onsets are all a plan has: the app's 0.25 s between words, plus about a grapheme's own time.
PHRASE_PAUSE_SECONDS = 0.35
# Paging heard the speech: its breaks at natural places stay (2009 pages became 1612, not 1519).
KEPT_BREAK_CREDIT = 2.0
# A page should hold one sentence: this outweighs a page's own cost, not a flash or a stray page.
SENTENCE_INSIDE_COST = 3.0
SENTENCE_MARGIN = 3  # graphemes from a page's edge within which a sentence end is the page's end
PREDICATE_PARTS = frozenset({"動詞", "形容詞"})
CONTENT_PARTS = frozenset({"名詞", "動詞", "形容詞", "副詞"})
INFLECTING = frozenset({"動詞", "形容詞", "助動詞"})
OPEN_FORMS = ("未然", "連用", "仮定")  # forms an ending still follows
LINE_TIERS = (0.0, 1.0, 2.0)  # a phrase end, one leaving a stray line, any break that fits
OPENING_PARTS = frozenset({"連体詞", "接頭詞"})  # they read with what follows ("そんな|時間")
VOICE_NOISE = "-50dB"  # what counts as no voice for ``audit --voice``, above any BGM-free room
# Kana said twice around a slip ("たいんたい"), but not two beats said on ("ゆるりゆるり").
# A beat cannot start on a small kana or ん ("めちゃくちゃ", "なんやかんや", "ってなって").
KANA_SLIP = regex.compile(
    r"((?:(?![んっゃゅょぁぃぅぇぉ])\p{Hiragana}){2,3})([^っ\P{Hiragana}])\1(?!\2)"
)
# Said twice on purpose, unlike a slip ("場面場面で", "毎日毎日"); 〇〇 stands in for a word.
DOUBLED_ON_PURPOSE = frozenset(
    {"毎日", "毎週", "毎月", "毎年", "毎回", "場面", "一つ", "一人", "〇"}
)
DOUBLED = regex.compile(r"(.)\1+")
REPEATED_BEATS = regex.compile(r"(\p{Hiragana}{2,4})\1")
HAN = regex.compile(r"\p{Han}")
LONG_KANA = regex.compile(r"\p{Hiragana}ー$")
# 42: repaged and timed with the latest logic: mora stray pages/lines, measured voice pauses,
# line tiers avoiding a one-or-two-mora line, voice alignment that keeps MIN_GAP_FRAMES,
# held_page_ends computed from the last onset, and split_at_silences clamping trailing unspoken
# marks before a pause (on top of the hole segmentation that keeps a pause from splitting a word).
REPAGED_REVISION = 45
# Below a video's speech loudness: above its breaths (-27 dB under -18.3 LUFS), below its words.
WORD_GAP_BELOW_SPEECH_DB = 8.0
LOUDNESS = re.compile(r"\bI:\s+(-?[\d.]+) LUFS")
SHORTEST_WORD_GAP_SECONDS = 0.04
SHORTEST_VOICE_SECONDS = 0.08
LONGEST_CUE_SHIFT_SECONDS = 1.5  # further, the same words are another saying
CONTEXT = 12  # characters a finding quotes from each side of a page break
SILENCE_NOISE = "-70dB"
SHORTEST_SILENCE_SECONDS = 0.3
SILENCE_EDGE_SECONDS = 0.1  # an onset this near a silence's edge is timing error, not misplaced
# transcribe app ``VOICE_ONSET_REACH_SECONDS``: further, a voice's start belongs to other words.
VOICE_ONSET_REACH_SECONDS = 0.6
# A page never reads across a silence this long: the next voice starts another utterance, so the
# page ends when the voice stops and the next one opens after it.
SILENCE_BREAK_SECONDS = BREATH_PAUSE_SECONDS
# A grapheme within this of its measured voice onset is on the clock; frame rounding and a
# collision spread can move it a few frames without moving the word off the speech.
ONSET_SLACK_SECONDS = 0.25
# How much of a hole between two graphemes the delivered audio must be silent across to explain
# it. Word gaps cover most of the timeline and explain almost any hole (measured 2026-12-10).
HOLE_SILENCE_SHARE = 0.5
MIN_SPLIT_GRAPHEMES = 1  # a silence or sentence split may leave a lone glyph: a page must not
# read across a pause, and a stray line is not a defect the audit reports (measured 2026-12-07).
# A page edge at a sentence end must leave both sides readable: splitting a sentence end whose
# neighbour is only a word or two strands it ("すっきり" alone at 0.03s), so such a page keeps
# the sentence end as a line break (user, 2026-12-07). Measured on the 3022-page delivery:
# 0.5 leaves 19 sentence-inside findings, 0.3 leaves 11 and adds 8 pages (user accepts more
# pages, 2026-12-08); below 0.3 the count does not fall further.
MIN_SENTENCE_PAGE_SECONDS = 0.3
REPAIR_PASSES = 6  # a moved edge can leave its neighbour leaning; only improving rounds are kept
FASTEST_GRAPHEMES_PER_SECOND = 20.0  # closing words up further would invent speech
SILENCE_START = re.compile(r"silence_start: (-?[\d.]+)")
SILENCE_END = re.compile(r"silence_end: (-?[\d.]+)")
SRT_CUE = re.compile(r"(\d+)\n(\S+ --> \S+)\n(.*?)(?:\n\n|\n*\Z)", re.S)


@dataclass(frozen=True)
class SpeechRun:
    """One stretch of speech by grapheme, with everything paging needs."""

    titles: list[dict[str, object]]
    marks: list[str]
    frames: list[int]
    source: list[int]  # each grapheme's index in ``titles``
    costs: list[float]  # how badly a break reads before each grapheme
    widths: list[float]  # total width before each grapheme
    starts: frozenset[int]  # graphemes that open a title
    size: float
    width: float
    rate: int
    lines: int = MAX_LINES  # the most lines a page may wrap into
    forced: frozenset[int] = frozenset()  # graphemes that must open a page
    pauses: Sequence[tuple[float, float]] = ()  # measured voice drops (seconds): breaths
    # Morae said before each grapheme (prefix sums, length len(marks) + 1): the pager's cheap
    # approximation of ``caption_display_hold.beats``, so it never asks mecari per candidate page.
    morae: Sequence[int] = ()


def revision(plan: dict[str, object]) -> int:
    return caption_plan.integer(plan.get(caption_plan.REVISION_KEY, 0), caption_plan.REVISION_KEY)


def graphemes(text: str) -> list[str]:
    return GRAPHEME.findall(text)


def unspaced(text: str) -> str:
    return "".join(text.split())


def spoken_end(rest: str, spoken: str, position: int) -> int | None:
    """Where ``rest`` ends in ``spoken`` when it comes next, or None. A title growing through
    several caption chains has each earlier chain's words there too: ``rest`` may follow them.
    A title may also show once what ``spoken`` holds twice ("あ、席?" for "あ、あ、席?")."""
    if spoken.startswith(rest, position):
        return position + len(rest)
    for skip in range(1, len(rest)):
        if not spoken.startswith(rest[:skip], position):
            return None
        end = spoken_end(rest, spoken, position + skip)
        if end is not None:
            return end
        for size in range(1, skip + 1):
            if spoken.startswith(rest[skip - size : skip], position + skip):
                end = spoken_end(rest[skip:], spoken, position + skip + size)
                if end is not None:
                    return end
    return None


def undoubled(text: str) -> str:
    """``text`` with a character said again at once said once: a title may show once what the words
    hold twice, and so carry it ("ふふふっ令和" for "ふふふっ令令和")."""
    return DOUBLED.sub(r"\1", text)


def carried_options(
    title: dict[str, object], spoken: str, position: int
) -> Iterator[tuple[int, int]]:
    """Each way to read ``title`` at ``position`` in ``spoken``: how many leading graphemes, line
    breaks included, were spoken just before it rather than here, and where the rest ends.

    ``spoken`` holds the words alone (the SRT, or paging's chains): looks alike cannot tell a
    carried word from a real repeat ("あ", "あもしかして").
    """
    shown = graphemes(str(title["text"]))
    recent = spoken[max(position - RECENT_CHARACTERS, 0) : position]
    words = ""
    for index in range(len(shown)):
        rest = unspaced("".join(shown[index:]))
        carried = words in recent or undoubled(words) in undoubled(recent)
        end = spoken_end(rest, spoken, position) if rest and carried else None
        if end is not None:
            yield index, end
        words += unspaced(shown[index])


def without_carried(
    title: dict[str, object], count: int, style: dict[str, object]
) -> dict[str, object]:
    """``title`` without its first ``count`` graphemes, its last line staying where it was."""
    shown = graphemes(str(title["text"]))
    kept = count
    while kept < len(shown) and not shown[kept].strip():
        kept += 1
    text = "".join(shown[kept:])
    lines = str(title["text"]).count("\n") - text.count("\n")
    size = float(str(record(title.get("style", style))["fontSize"]))
    frames = caption_plan.rows_of(title["graphemeFrames"])[kept:]
    first = next((int(str(frame)) for frame in frames if frame is not None), None)
    return {
        **title,
        "text": text,
        "graphemeFrames": frames,
        "y": float(str(title["y"])) - lines * EM_ADVANCE * size,
        # A page starts when its first shown grapheme is said: the carried words it dropped are
        # not shown, so their frames cannot open it (measured 2026-12-16: 508 pages drawn blank).
        **({"startFrame": first} if first is not None else {}),
    }


def carried_counts(titles: Sequence[dict[str, object]], spoken: str) -> list[int]:
    """Each title's carried graphemes, over the one reading that ends with the spoken words: a
    title like "なくないない" alone reads several ways. Paging can drop a repeat the words hold
    ("ほっ" said four times, shown three), so a title may lie a few spoken characters further on."""
    layers: list[dict[int, tuple[int, int]]] = []
    positions = [0]
    for title in titles:
        layer: dict[int, tuple[int, int]] = {}
        for skipped in range(MOST_SKIPPED_CHARACTERS + 1):
            for position in positions:
                for count, end in carried_options(title, spoken, position + skipped):
                    layer.setdefault(end, (position, count))
            if layer:
                break
        if not layer:
            raise ReplayError(f"{title['text']!r} is not the next spoken words")
        layers.append(layer)
        positions = list(layer)
    ends = (
        [end for end in layers[-1] if len(spoken) - end <= MOST_SKIPPED_CHARACTERS]
        if layers
        else []
    )
    if layers and not ends:
        raise ReplayError(f"The captions do not end with the {len(spoken)} spoken characters")
    counts: list[int] = []
    position = max(ends, default=0)
    for layer in reversed(layers):
        position, count = layer[position]
        counts.append(count)
    return counts[::-1]


def strip_carried(
    titles: list[dict[str, object]], spoken: str, style: dict[str, object]
) -> list[dict[str, object]]:
    """Every title without the words it carries from the titles before it."""
    counts = carried_counts(titles, spoken)
    return [
        without_carried(title, count, style) if count else title
        for title, count in zip(titles, counts, strict=True)
    ]


def splits_word(left: str, right: str) -> bool:
    """Whether a one-grapheme side of this boundary is a piece of a word across it."""
    first, second = unspaced(left), unspaced(right)
    if not first or not second or min(len(graphemes(first)), len(graphemes(second))) > 1:
        return False
    # "ハ" then "ハチ" is one page revealing more words, not two pieces.
    if second.startswith(first):
        return False
    return len(first) not in caption_linguistics.boundaries(first + second)[1]


def joins(left: str, right: str, gap: int, rate: int) -> bool:
    """Whether a page and the next one, ``gap`` frames later, are one word split between them."""
    return (
        "\n" not in left and gap < caption_display_hold.LINGER * rate and splits_word(left, right)
    )


def join_word_pages(
    titles: Sequence[dict[str, object]],
    words: str,
    terms: Sequence[str],
    rate: int,
    *,
    width: float | None = None,
    style: Mapping[str, object] | None = None,
) -> tuple[list[dict[str, object]], list[tuple[str, str]]]:
    """Pages split inside a word with no pause between them are one page again: a break the
    pager put inside a word is not a pause the speaker made."""
    longest = max(
        (len(graphemes(line)) for title in titles for line in str(title["text"]).split("\n")),
        default=0,
    )
    result: list[dict[str, object]] = []
    pairs: list[tuple[str, str]] = []
    for index, title in enumerate(titles):
        previous = result[-1] if result else None
        if previous is not None and index:
            left, right = str(previous["text"]), str(title["text"])
            before, after = page_onsets(previous), page_onsets(title)
            if (
                "\n" not in left
                and not previous.get("droppedMark")
                and after[0][1] - before[-1][1] <= PHRASE_PAUSE_SECONDS * rate
                and len(graphemes((left + right).split("\n")[0])) <= longest
                and (
                    width is None
                    or style is None
                    or lines_fit(
                        list(left + right),
                        float(str(record(title.get("style", style))["fontSize"])),
                        width,
                    )
                )
            ):
                marks = [mark for mark, _ in before + after]
                if inside_word(break_costs(marks, words, terms)[len(before)]):
                    result[-1] = {
                        **title,
                        "text": left + right,
                        "startFrame": previous["startFrame"],
                        "graphemeFrames": [
                            *caption_plan.rows_of(previous["graphemeFrames"]),
                            *caption_plan.rows_of(title["graphemeFrames"]),
                        ],
                    }
                    pairs.append((left, right))
                    continue
        result.append(title)
    return result, pairs


def join_split_words(
    titles: list[dict[str, object]], rate: int
) -> tuple[list[dict[str, object]], list[tuple[str, str]]]:
    """The titles with split one-grapheme pieces joined when the line still fits (the plan's own
    longest line is the bound), and the joined pairs' texts."""
    longest = max(
        (len(graphemes(line)) for title in titles for line in str(title["text"]).split("\n")),
        default=0,
    )
    joined: list[dict[str, object]] = []
    pairs: list[tuple[str, str]] = []
    for title in titles:
        previous = joined[-1] if joined else None
        if previous is not None:
            left, right = str(previous["text"]), str(title["text"])
            first_line = (left + right).split("\n")[0]
            # The gap is between speech, not display: a page held into a pause before the next
            # voice must not make a word split across the pause look like one word.
            end_frame = int(str(previous["endFrame"]))
            last_onset = max(onset_frames(previous), default=end_frame)
            gap = int(str(title["startFrame"])) - min(end_frame, last_onset + 1)
            same = previous.get("speaker") == title.get("speaker")
            if same and len(graphemes(first_line)) <= longest and joins(left, right, gap, rate):
                joined[-1] = {
                    **title,
                    "text": left + right,
                    "startFrame": previous["startFrame"],
                    "graphemeFrames": [
                        *caption_plan.rows_of(previous["graphemeFrames"]),
                        *caption_plan.rows_of(title["graphemeFrames"]),
                    ],
                }
                pairs.append((left, right))
                continue
        joined.append(title)
    return joined, pairs


def silent_spans(
    ffmpeg: str,
    movie: Path,
    noise: str = SILENCE_NOISE,
    shortest: float = SHORTEST_SILENCE_SECONDS,
) -> list[tuple[float, float]]:
    """The movie's silences in seconds, in order; digital ones unless ``noise`` says otherwise."""
    filter_text = f"silencedetect=noise={noise}:d={shortest}"
    command = [ffmpeg, "-nostdin", "-hide_banner", "-i", str(movie), "-vn", "-af", filter_text]
    log = subprocess.run(
        [*command, "-f", "null", "-"], capture_output=True, text=True, check=True
    ).stderr
    starts = SILENCE_START.findall(log)
    ends = SILENCE_END.findall(log)
    return [(float(start), float(end)) for start, end in zip(starts, ends, strict=False)]


def phrase_end(text: str, index: int) -> bool:
    """Whether a phrase ends after grapheme ``index``: its characters are said together."""
    said = len(unspaced("".join(graphemes(text)[: index + 1])))
    return said in caption_linguistics.boundaries(unspaced(text))[0]


def word_end(text: str, index: int) -> bool:
    """Whether a word ends after grapheme ``index``: a pause there separates two words."""
    said = len(unspaced("".join(graphemes(text)[: index + 1])))
    return said in caption_linguistics.boundaries(unspaced(text))[1]


def breaks_between(
    marks: Sequence[str], frames: Sequence[int], opens: int, closes: int
) -> list[int]:
    """``frames`` with each line break held between the onsets around it: a break is not said, so a
    silence shift that moves a spoken onset must not leave the break of its own line behind it (a
    plan needs its onsets in reading order; measured 2026-12-11: a newline onset past the graphemes
    after it refused the whole plan)."""
    last = max(closes, opens + 1) - 1
    result = list(frames)
    for index, mark in enumerate(marks):
        if mark != "\n":
            continue
        before = next((result[at] for at in range(index - 1, -1, -1) if marks[at] != "\n"), opens)
        after = next((result[at] for at in range(index + 1, len(marks)) if marks[at] != "\n"), last)
        result[index] = min(max(result[index], before), after)
    return result


def within_voice(
    title: dict[str, object], silences: Sequence[tuple[float, float]], rate: int
) -> dict[str, object]:
    """``title`` with no onset inside a silence: words running into one close up before it, and a
    title starting in one waits for the voice when that is near."""
    frames = [int(str(frame)) for frame in caption_plan.rows_of(title["graphemeFrames"])]
    begin, end = int(str(title["startFrame"])), int(str(title["endFrame"]))
    edge, reach = round(SILENCE_EDGE_SECONDS * rate), round(VOICE_ONSET_REACH_SECONDS * rate)
    text, burst = str(title["text"]), 0
    for start, stop in silences:
        quiet, voice = math.ceil(start * rate), math.floor(stop * rate)
        if voice <= begin or quiet >= end:
            continue
        held = [index for index, frame in enumerate(frames) if quiet + edge < frame < voice - edge]
        if held and held[0] > burst and frames[burst] < quiet:
            closing = held[-1]
            # The rest of a phrase timed just after the silence was said before it ("ござ|います").
            while (
                closing + 1 < len(frames)
                and frames[closing + 1] < voice + edge
                and not phrase_end(text, closing)
            ):
                closing += 1
            origin = frames[burst]
            if (quiet - origin) * FASTEST_GRAPHEMES_PER_SECOND >= (closing - burst) * rate:
                scale = (quiet - origin) / (frames[closing] - origin)
                frames[burst : closing + 1] = [
                    origin + round((frame - origin) * scale)
                    for frame in frames[burst : closing + 1]
                ]
        elif held and voice - frames[held[0]] <= reach and voice < end:
            frames = [voice if index >= held[0] and frame < voice else frame
                      for index, frame in enumerate(frames)]  # fmt: skip
        burst = bisect.bisect_left(frames, voice)
    return {**title, "graphemeFrames": breaks_between(graphemes(text), frames, begin, end)}


@dataclass(frozen=True)
class VoiceMap:
    """The delivered audio's silences, in seconds: ``quiet`` holds no voice at all, and ``gaps`` are
    the short drops between one voice and the next."""

    quiet: Sequence[tuple[float, float]] = ()
    gaps: Sequence[tuple[float, float]] = ()


def speech_loudness(ffmpeg: str, movie: Path) -> float:
    """The movie's gated loudness in LUFS, which only speech reaches in a delivery without BGM."""
    command = [ffmpeg, "-nostdin", "-hide_banner", "-i", str(movie), "-vn", "-af", "ebur128"]
    log = subprocess.run(
        [*command, "-f", "null", "-"], capture_output=True, text=True, check=True
    ).stderr
    found = LOUDNESS.findall(log)
    if not found:
        raise ReplayError(f"{movie}: ffmpeg reported no loudness")
    return float(found[-1])


def voice_silences(
    voice: VoiceMap, *, shortest: float = BREATH_PAUSE_SECONDS
) -> list[tuple[float, float]]:
    """Measured quiet plus voice gaps long enough to end a page, merged in order."""
    spans = sorted([*voice.quiet, *(gap for gap in voice.gaps if gap[1] - gap[0] >= shortest)])
    merged: list[tuple[float, float]] = []
    for start, stop in spans:
        if merged and start <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], stop))
        else:
            merged.append((start, stop))
    return merged


def voice_map(ffmpeg: str, movie: Path) -> VoiceMap:
    # shortcut: a movie keeping its BGM hides the silences and its sounds pass for voice, so nothing
    # is measured; pass the voice-only audio (``caption_plan_step``'s) if such a plan needs it.
    if movie.with_suffix(".bgm.json").is_file():
        return VoiceMap()
    # The first silence scan needs only the file, so it decodes in its own ffmpeg while the
    # loudness is measured; the word-gap scan waits for the loudness it is thresholded by.
    with ThreadPoolExecutor(max_workers=1) as pool:
        first = pool.submit(silent_spans, ffmpeg, movie, VOICE_NOISE)
        loudness = speech_loudness(ffmpeg, movie)
        quiet = first.result()
    noise = f"{loudness - WORD_GAP_BELOW_SPEECH_DB:.1f}dB"
    return VoiceMap(quiet, silent_spans(ffmpeg, movie, noise, SHORTEST_WORD_GAP_SECONDS))


def voice_after_silence(
    frames: Sequence[int], quiet: Sequence[tuple[float, float]], rate: int
) -> int | None:
    """Where the voice starts when a page's first onset lies in a silence and it is the voice of
    this grapheme: nearby, or the next grapheme comes after it, so no other words lie between."""
    first = frames[0] / rate
    for start, stop in quiet:
        if start <= first < stop - SILENCE_EDGE_SECONDS:
            voice = math.floor(stop * rate)
            later = next((frame for frame in frames if frame > frames[0]), None)
            if stop - first <= VOICE_ONSET_REACH_SECONDS or (later is not None and later >= voice):
                return voice
    return None


def unclaimed_voice(
    first: int, earlier: int | None, gaps: Sequence[tuple[float, float]], rate: int
) -> int | None:
    """The start of a voice just before a page's first onset that starts after the last page's last
    onset: no other grapheme claims it, so it is this one's."""
    at = first / rate
    after = -math.inf if earlier is None else earlier / rate + SILENCE_EDGE_SECONDS
    index = bisect.bisect_left([stop for _, stop in gaps], at) - 1
    while index >= 0:
        voice, close = gaps[index][1], gaps[index + 1][0] if index + 1 < len(gaps) else math.inf
        if at - voice > VOICE_ONSET_REACH_SECONDS or voice < after:
            return None
        if close - voice >= SHORTEST_VOICE_SECONDS:
            near = close >= at - SILENCE_EDGE_SECONDS and voice < at - SILENCE_EDGE_SECONDS
            return math.ceil(voice * rate) if near else None
        index -= 1
    return None


def onset_frames(title: dict[str, object]) -> list[int]:
    return [int(str(frame)) for frame in caption_plan.rows_of(title["graphemeFrames"])]


def plan_on_onsets(
    plan: dict[str, object], onsets: Path, voice: VoiceMap | None = None
) -> dict[str, object]:
    """``plan`` with its graphemes on the measured onsets in ``onsets``."""
    document = record(json.loads(onsets.read_text(encoding="utf-8")))
    tokens = document.get("tokens")
    if not isinstance(tokens, list) or not tokens:
        raise ReplayError(f"{onsets} has no speech tokens")
    rate = caption_plan.integer(plan["rate"], "rate")
    frames = caption_plan.integer(plan["frames"], "frames")
    titles = timed_to_onsets(
        caption_plan.rows(plan["titles"], "titles"),
        [record(token) for token in tokens],
        rate=rate,
        frames=frames,
        voice=voice,
    )
    return caption_plan.validate({**plan, "titles": titles})


def timed_to_onsets(
    titles: Sequence[dict[str, object]],
    tokens: Sequence[Mapping[str, object]],
    *,
    rate: int,
    frames: int,
    voice: VoiceMap | None = None,
) -> list[dict[str, object]]:
    """Each grapheme on the measured onset of the same character.

    Paging keeps a token's start for every character in it, so a caption appears before or after
    the voice. A character the onsets do not contain keeps its frame. A title never overlaps the
    next, and no grapheme leaves its title.
    """
    shown = [dict(title) for title in titles]
    placed, finishes = _onset_places(shown, tokens, rate, LONGEST_CUE_SHIFT_SECONDS)
    for index, title in enumerate(shown):
        own = onset_frames(title)
        moved = [placed.get((index, slot), frame) for slot, frame in enumerate(own)]
        title["graphemeFrames"] = _filled(graphemes(str(title["text"])), moved)
    return _fitted(shown, frames, rate, finishes, voice)


def _onset_places(
    titles: Sequence[dict[str, object]],
    tokens: Sequence[Mapping[str, object]],
    rate: int,
    reach: float,
) -> tuple[dict[tuple[int, int], int], dict[int, int]]:
    """Each grapheme slot's measured onset frame, and each page's measured speech end frame.

    A repeated phrase must not borrow another saying's onsets, so each title is aligned against
    only the tokens after the previous page's last used one up to its own span's end (all tokens
    when none is near, so a far-off paging clock still matches), and every onset placed is at or
    after the one placed before it: a title's graphemes are said in order.
    """
    heard = [str(record(token)["text"]) for token in tokens]
    times = [float(str(record(token)["start"])) for token in tokens]
    places: dict[tuple[int, int], int] = {}
    finishes: dict[int, int] = {}
    limit = round(reach * rate)
    floor = 0
    after = 0
    for index, title in enumerate(titles):
        frames = onset_frames(title)
        slots = [
            (slot, mark, frames[slot])
            for slot, mark in enumerate(graphemes(str(title["text"])))
            if mark != "\n"
        ]
        if not slots:
            continue
        high = max(frame for _, _, frame in slots) + limit
        # A token already placed on the page before is not said again: leaving it in the
        # window let a repeated phrase match the earlier saying, then the order guard kept
        # only its last token and put the page's first grapheme behind the page start. The
        # window starts at the first unused token, not around the page's own late clock: a
        # page clocked late must still find its first saying (measured 2026-12-16:
        # 炙りカルビ、炙りカルビ at 110908 while the voice began it at 110884).
        window = [at for at in range(after, len(times)) if round(times[at] * rate) <= high]
        if not window:
            window = list(range(after, len(heard)))
        matcher = difflib.SequenceMatcher(
            None, [mark for _, mark, _ in slots], [heard[at] for at in window], autojunk=False
        )
        latest = floor
        used = after
        for tag, left, right, low_at, _high in matcher.get_opcodes():
            if tag != "equal":
                continue
            # The alignment itself is the evidence: a run of two or more characters matched in
            # order cannot be a different saying, so its onsets win however far the paging clock
            # was off. A single matched character keeps the reach guard, rejecting a stray one.
            trusted = right - left >= 2
            for step in range(right - left):
                slot, _, frame = slots[left + step]
                at = window[low_at + step]
                onset = round(times[at] * rate)
                if onset < latest or not (trusted or abs(onset - frame) <= limit):
                    continue
                latest = onset
                used = max(used, at + 1)
                places[(index, slot)] = onset
                spoken_end = tokens[at].get("end")
                if spoken_end is not None:
                    stop = round(float(str(spoken_end)) * rate)
                    finishes[index] = max(finishes.get(index, stop), stop)
        floor = latest
        after = max(after, used)
    return places, finishes


def _filled(marks: Sequence[str], frames: list[int]) -> list[int]:
    """A line break takes the next character's onset, else the previous one."""
    filled = list(frames)
    for slot, mark in enumerate(marks):
        if mark != "\n":
            continue
        following = next((frame for frame in filled[slot + 1 :] if frame >= 0), None)
        previous = next((frame for frame in reversed(filled[:slot]) if frame >= 0), None)
        filled[slot] = following if following is not None else (previous or 0)
    return filled


def voiced_stop(at: int, fallback: int, voice: VoiceMap | None, rate: int) -> int:
    """The frame the voice stops after onset ``at``, from the delivered audio's pauses.

    The recognizer's token end can overshoot into the silence after the word or stop short of it;
    the first measured pause (word gap or silence) at or after ``at`` is where the voice really
    stops, when it lies within reach of that end. A pause the onset itself sits inside is not the
    end of this word, so the recognized end is kept.
    """
    if voice is None:
        return fallback
    reach = round(VOICE_ONSET_REACH_SECONDS * rate)
    start_time = at / rate
    for start, stop in sorted((*voice.gaps, *voice.quiet)):
        if stop <= start_time:
            continue
        if start <= start_time:
            return fallback
        stop_frame = round(start * rate)
        return stop_frame if stop_frame <= fallback + reach else fallback
    return fallback


def _fitted(
    titles: list[dict[str, object]],
    frames: int,
    rate: int,
    speech_ends: Mapping[int, int] | None = None,
    voice: VoiceMap | None = None,
) -> list[dict[str, object]]:
    """Titles in order, each grapheme on its measured onset, each page covering its onsets.

    The measured onsets are authoritative: no reveal tail, clamp or spread moves a grapheme off the
    frame the voice starts it on. A page starts at its first onset and ends when its measured
    speech does, held readable by ``caption_display_hold`` (mora beats from mecari) and never
    past the next page (2026-12-16; 2026-12-21).
    """
    tail = math.ceil(caption_display_hold.REVEAL_TAIL * rate)
    heard = speech_ends or {}
    # The page opens when its first drawn grapheme does: a later grapheme whose placed onset is
    # earlier must not start the page before any text is drawn (``late``).
    starts = [onset_frames(title)[0] for title in titles]
    previous_end = 0
    for index, title in enumerate(titles):
        own = onset_frames(title)
        start = min(max(starts[index], previous_end), frames - 2)
        following = starts[index + 1] if index + 1 < len(titles) else frames
        measured = voiced_stop(own[-1], heard.get(index, own[-1] + 1), voice, rate)
        speech = max(own[-1] + 1, start + 1, min(measured, following))
        wanted = caption_display_hold.held_end(
            str(title["text"]),
            Fraction(start, rate),
            Fraction(speech, rate),
            following=Fraction(following, rate),
            rate=rate,
        )
        end = max(speech, int(wanted * rate))
        if index + 1 == len(titles):
            end = max(end, min(own[-1] + tail + 1, frames))
        end = min(end, frames)
        held = caption_plan.distinct([max(frame, start) for frame in own], end)
        clamped = [min(max(frame, start), end - 1) for frame in held]
        monotonic: list[int] = []
        for frame in clamped:
            monotonic.append(frame if not monotonic else max(frame, monotonic[-1]))
        title["graphemeFrames"] = monotonic
        title["startFrame"] = start
        title["endFrame"] = end
        previous_end = end
    return titles


def voice_aligned(
    titles: Sequence[dict[str, object]], voice: VoiceMap, rate: int
) -> list[dict[str, object]]:
    """``titles`` with each page's first grapheme at the start of its voice."""
    result: list[dict[str, object]] = []
    for title in titles:
        frames = onset_frames(title)
        previous = result[-1] if result else None
        earlier = onset_frames(previous)[-1] if previous else None
        begin, end = int(str(title["startFrame"])), int(str(title["endFrame"]))
        waits = voice_after_silence(frames, voice.quiet, rate)
        if waits is not None and waits < end:
            # A page held from the voice start still shows its graphemes in sequence: clamping
            # every onset to that frame would land the first two on one time.
            frames = caption_plan.distinct([max(frame, waits) for frame in frames], end)
            begin = max(begin, waits) if begin == onset_frames(title)[0] else begin
        else:
            moved = unclaimed_voice(frames[0], earlier, voice.gaps, rate)
            if moved is not None:
                frames[0], begin = moved, min(begin, moved)
                if previous is not None and int(str(previous["endFrame"])) > begin:
                    # Keep the standard minimum gap before the page moved onto its voice, without
                    # cutting off the previous page's last measured onset.
                    last = max(onset_frames(previous), default=begin - 1)
                    floor = max(last + 1, int(str(previous["startFrame"])) + 1)
                    result[-1] = {
                        **previous,
                        "endFrame": max(floor, begin - caption_display_hold.MIN_GAP_FRAMES),
                    }
        result.append({**title, "startFrame": begin, "graphemeFrames": frames})
    return result


def voice_findings(plan: dict[str, object], voice: VoiceMap) -> list[tuple[int, str, str]]:
    """Pages whose first grapheme is off its voice: what ``voice_aligned`` would move."""
    rate = caption_plan.integer(plan["rate"], "rate")
    titles = caption_plan.rows(plan["titles"], "titles")
    found: list[tuple[int, str, str]] = []
    for old, new in zip(titles, voice_aligned(titles, voice, rate), strict=True):
        was, now = onset_frames(old)[0], onset_frames(new)[0]
        if was != now:
            kind = "before voice" if now > was else "after voice"
            found.append((was, kind, f"{(now - was) / rate:+.2f}s {unspaced(str(old['text']))}"))
    return found


def lingering_findings(plan: dict[str, object], voice: VoiceMap) -> list[tuple[int, str, str]]:
    """Pages that stay on screen after their speech stops: where _fitted ends at the voice.

    The voice map is the movie own pauses; the fallback is the next page start because the
    audit has no recognizer token ends, so the first pause after the last onset is the stop.
    """
    rate = caption_plan.integer(plan["rate"], "rate")
    titles = caption_plan.rows(plan["titles"], "titles")
    frames = caption_plan.integer(plan["frames"], "frames")
    starts = [onset_frames(title)[0] for title in titles]
    found: list[tuple[int, str, str]] = []
    for index, title in enumerate(titles):
        own = onset_frames(title)
        if not own:
            continue
        start = int(str(title["startFrame"]))
        end = int(str(title["endFrame"]))
        following = starts[index + 1] if index + 1 < len(titles) else frames
        measured = voiced_stop(own[-1], following, voice, rate)
        speech = max(own[-1] + 1, start + 1, min(measured, following))
        wanted = caption_display_hold.held_end(
            str(title["text"]),
            Fraction(start, rate),
            Fraction(speech, rate),
            following=Fraction(following, rate),
            rate=rate,
        )
        allowed = max(speech, int(wanted * rate))
        if end > allowed + 1:
            found.append(
                (
                    start,
                    "after speech",
                    f"{(end - allowed) / rate:.2f}s {unspaced(str(title['text']))}",
                )
            )
    return found


def page_onsets(title: dict[str, object]) -> list[tuple[str, int]]:
    """The title's graphemes and onsets, without its line breaks."""
    shown = graphemes(str(title["text"]))
    frames = [int(str(frame)) for frame in caption_plan.rows_of(title["graphemeFrames"])]
    return [(mark, frame) for mark, frame in zip(shown, frames, strict=True) if mark != "\n"]


def feature_part(features: Sequence[str], index: int) -> str:
    return features[index] if index < len(features) else ""


def leans(features: Sequence[str]) -> bool:
    """Whether a morpheme reads with the one before it ("入っ|てる", "そういう|の")."""
    return features[0] in DEPENDENT_PARTS or feature_part(features, 1) in {"非自立", "接尾"}


def phrase_cost(previous: Sequence[str], item: Sequence[str]) -> float:
    """How badly a break reads between two phrases (transcribe app ``break_class``)."""
    before, kind = feature_part(previous, 0), feature_part(previous, 1)
    opening = feature_part(item, 0)
    if before == "記号":
        return CLAUSE_COST
    if kind == "接続助詞":  # before an opening word too: "来てくれて|ありがとう" is one sentence
        return CONNECTIVE_COST
    if opening in {"感動詞", "接続詞"} or kind == "終助詞":
        return CLOSING_COST
    if opening == "フィラー":
        # The dictionary tags the tail of a slurred word as a filler ("痛|え", "すげ|え"): a real
        # filler follows a pause or punctuation, which rewards its break on its own.
        return WORD_COST if before in CONTENT_PARTS else CLOSING_COST
    if (
        before in {"動詞", "形容詞", "助動詞"}
        and feature_part(previous, 5) == "基本形"
        and opening != "名詞"
    ):
        return CLOSING_COST
    # A formal noun reads with what follows ("の|かな", which the dictionary takes for a verb).
    if before in OPENING_PARTS or (before == "名詞" and kind == "非自立"):
        return LEANING_COST
    # A case particle binds to the verb that follows it, and a サ変接続 noun ("会議", "確認") is
    # that verb's stem: the particle leans across the break exactly as it does before a 動詞.
    if kind in {"格助詞", "係助詞"} and (
        opening in {"動詞", "形容詞"} or feature_part(item, 1) == "サ変接続"
    ):
        return HEAVY_PHRASE_COST
    if before == "助詞":
        return PARTICLE_COST
    if before == "名詞" and opening == "名詞" and feature_part(item, 1) != "代名詞":
        return HEAVY_PHRASE_COST
    return PLAIN_COST


def reads_as_one(tail: str, head: str, words: str) -> bool:
    """Whether ``words``, the video's own text, nearly always has ``tail`` before ``head``: a word
    the dictionary does not know ("風呂キャン")."""
    together = words.count(tail + head)
    return together >= SHORTEST_WORD_COUNT and together >= WORD_SHARE * words.count(head)


def is_fragment(tail: str, head: str, words: str) -> bool:
    """Whether ``words`` has ``tail`` only ever followed by ``head``: a piece the dictionary cut
    out of a contraction or compound it does not know ("かもしん|ない": the video says
    "かもしんない" and never "かもしん"). A piece of two graphemes or more that the video never
    uses on its own is not a word of its own, however common ``head`` is — which is what
    ``reads_as_one`` cannot see, since it measures from the head."""
    if len(graphemes(tail)) < FRAGMENT_GRAPHEMES:
        return False
    together = words.count(tail + head)
    return together >= FRAGMENT_COUNT and together >= WORD_SHARE * words.count(tail)


def morpheme_cost(
    tail: tuple[str, list[str]], item: tuple[str, list[str]], *, phrase: bool, words: str
) -> float:
    """How badly a break reads before the morpheme ``item``, after the morpheme ``tail``."""
    # A mark ends a phrase however often the video repeats the words around it: 「、|どうしよう」
    # measured as one word and a page break there read as a word split.
    if tail[1][0] == "記号":
        return 0.0
    # No word begins with a long vowel or a small kana: the break is inside one.
    if item[0][0] in NO_BREAK_BEFORE:
        return INSIDE_COST
    # Dictionary pieces of one name or loanword read as anything ("カシス|ミルク",
    # "クリ|エイ|ター"), unless this video says the tail on its own and never with the head: two
    # separate loanwords ("コミュニティー|ガイドライン") read as a phrase break.
    if caption_linguistics.KATAKANA_PAIR.fullmatch(tail[0][-1] + item[0][0]):
        apart = (
            words.count(tail[0] + item[0]) < FRAGMENT_COUNT
            and words.count(tail[0]) >= SHORTEST_WORD_COUNT
        )
        if not apart:
            return KATAKANA_COST
    # A leaning word follows anything often ("ます|ようこそ"): only content words measure as one.
    # A predicate the dictionary knows starts its own phrase however often the same word comes
    # before it ("いっぱい|食べ" said three times is no unknown word).
    predicate = item[1][0] in PREDICATE_PARTS and feature_part(item[1], 1) == "自立"
    measured = not leans(tail[1]) and not predicate and reads_as_one(tail[0], item[0], words)
    if measured or not (phrase or leans(item[1])):
        return WORD_COST
    # An inflected word's ending is the same word ("くれ|てる", "ござい|ます", "お待た|せ").
    if (
        leans(item[1])
        and tail[1][0] in INFLECTING
        and feature_part(tail[1], 5).startswith(OPEN_FORMS)
    ):
        return WORD_COST
    if not phrase or leans(item[1]) or tail[0].endswith(GEMINATES):
        return LEANING_COST
    # A one-grapheme noun before a noun is the compound's head ("黒|胡椒", "生|ハム"), not a phrase.
    if tail[1][0] == item[1][0] == "名詞" and len(graphemes(tail[0])) == 1:
        return LEANING_COST
    return phrase_cost(tail[1], item[1])


def mecari_phrases(flat: str) -> list[int]:
    """Character offsets in ``flat`` where mecari starts an accent phrase; empty when the analyzer
    is unavailable or its tokens do not reproduce ``flat`` exactly (it drops spaces)."""
    tokens = mecari.tokens(flat)
    if not tokens or "".join(token.surface for token in tokens) != flat:
        return []
    offsets: list[int] = []
    position = 0
    for token in tokens:
        if token.starts_phrase:
            offsets.append(position)
        position += len(token.surface)
    return offsets


def break_costs(marks: Sequence[str], words: str, terms: Sequence[str] = ()) -> list[float]:
    """How badly a break reads before each of ``marks``: between phrases, before a word leaning on
    the last, inside a word the video measures or the glossary's ``terms`` name, or inside a
    morpheme. A space ends a segment."""
    return list(_break_costs_cached(tuple(marks), words, tuple(terms)))


@lru_cache(maxsize=4096)
def _break_costs_cached(
    marks: tuple[str, ...], words: str, terms: tuple[str, ...]
) -> tuple[float, ...]:
    shown = [index for index, mark in enumerate(marks) if mark.strip()]
    offsets = dict(zip(accumulate((len(marks[i]) for i in shown), initial=0), shown, strict=False))
    flat = "".join(marks[index] for index in shown)
    costs = [INSIDE_COST] * (len(marks) + 1)
    phrases = set(caption_linguistics.boundaries(flat)[0])
    tokens = [
        (item.surface(), item.feature().split(","))
        for item in caption_linguistics._tokenizer().tokenize(flat)
    ]
    before: dict[int, list[str]] = {}
    after: dict[int, list[str]] = {}
    position = 0
    for item in tokens:
        after[position] = item[1]
        position += len(item[0])
        before[position] = item[1]
    position = 0
    for index, item in enumerate(tokens):
        if index and position in offsets:
            previous = tokens[index - 1]
            cost = morpheme_cost(previous, item, phrase=position in phrases, words=words)
            # A contraction the dictionary splits leaves a content morpheme that the video never
            # says apart from the content morpheme after it ("かも|しん|ない"): one word.
            for back in range(2, FRAGMENT_MORPHEMES + 1):
                piece = tokens[index - back : index]
                if index < back or item[1][0] in DEPENDENT_PARTS:
                    break
                if (
                    piece[-1][1][0] not in DEPENDENT_PARTS
                    and feature_part(piece[-1][1], 1) != "非自立"
                    and is_fragment("".join(token[0] for token in piece), item[0], words)
                ):
                    cost = max(cost, WORD_COST)
            costs[offsets[position]] = cost
            # A drawn-out kana ends what is said ("わかるー", "さー"); the dictionary lacks it.
            if (
                previous[0] == "ー"
                and LONG_KANA.search(flat[:position])
                and item[1][0] not in DEPENDENT_PARTS
            ):
                costs[offsets[position]] = CLOSING_COST
        position += len(item[0])
    # mecari's accent phrases mark where the speaker breathes between words ("今日はネタ帳を|厚く
    # する"): a case particle the dictionary made heavy before a verb is the phrase boundary the
    # speaker actually made. A 連語 particle ("ぞって") stays heavy: it quotes, not binds. Only a
    # flat holding such a boundary is sent to mecari: the analyzer is a subprocess per phrase.
    candidates = {
        point
        for point in offsets
        if costs[offsets[point]] == HEAVY_PHRASE_COST
        and before.get(point, [])[:1] == ["助詞"]
        and feature_part(before.get(point, []), 2) != "連語"
    }
    words_split = {
        point
        for point in offsets
        if costs[offsets[point]] == WORD_COST
        and not leans(before.get(point, []))
        and not leans(after.get(point, []))
    }
    if candidates or words_split:
        for point in mecari_phrases(flat):
            if point in candidates:
                costs[offsets[point]] = CLAUSE_COST
            if point in words_split:
                costs[offsets[point]] = PLAIN_COST
    for term in terms:
        for match in re.finditer(re.escape(term), flat):
            for inner in range(match.start() + 1, match.end()):
                if inner in offsets:
                    costs[offsets[inner]] = max(costs[offsets[inner]], WORD_COST)
            # A name the dictionary lacks merges with the kana before it ("さかし|みる" for
            # "さ|かしみる", "と|かかし|みる"), so the boundary before the term reads as inside
            # or across a word: the term opens its own word, so a break before it is natural.
            start = match.start()
            if start and start in offsets and costs[offsets[start]] >= WORD_COST:
                costs[offsets[start]] = min(costs[offsets[start]], PLAIN_COST)
    for index, mark in enumerate(marks):
        following = marks[index + 1] if index + 1 < len(marks) else ""
        if not mark.strip() and following not in caption_linguistics.PROHIBITED_LINE_START:
            costs[index] = costs[index + 1] = CLAUSE_COST
        # The dictionary tags "?" as 名詞/サ変接続 and a word after "。" leans on it, so neither
        # phrase_cost nor the leaning rule can see the sentence end: it needs its own rule.
        if (
            mark in SENTENCE_END
            and index + 1 < len(marks)
            and following not in caption_linguistics.PROHIBITED_LINE_START
        ):
            costs[index + 1] = CLAUSE_COST
        # A comma always ends a phrase, however the words around it repeat: the measured-word
        # rule below cannot see that, and priced the break as a split inside a word.
        if mark in COMMA and index + 1 < len(marks):
            costs[index + 1] = min(costs[index + 1], CLOSING_COST)
        if (
            mark in caption_linguistics.PROHIBITED_LINE_START
            or following in caption_linguistics.PROHIBITED_LINE_START
            and not mark.strip()
        ):
            costs[index] = INSIDE_COST
        # A beat or placeholder repeats one grapheme ("ててて", "〇〇"): no word starts inside it.
        # A pair across two words ("けど|どっか", "とか|かし") is not a beat: only a run of three
        # or a placeholder pair is.
        if mark == following and spoken(mark) and index + 1 < len(marks):
            beat = (index > 0 and marks[index - 1] == mark) or (
                index + 2 < len(marks) and marks[index + 2] == mark
            )
            if beat or mark == "〇":
                costs[index + 1] = INSIDE_COST
    return tuple(costs)


def paused_between(
    pauses: Sequence[tuple[float, float]], before: int, after: int, rate: int
) -> bool:
    """Whether the measured voice dropped for a breath between two grapheme onsets (frames):
    the volume's own pause, not the recognizer's times."""
    first, last = before / rate, after / rate
    return any(
        min(stop, last) - max(start, first) >= BREATH_PAUSE_SECONDS for start, stop in pauses
    )


def speech_runs(
    titles: Sequence[dict[str, object]], rate: int
) -> Iterator[list[dict[str, object]]]:
    """The titles in stretches of speech: a longer pause, or another style, is never read across."""
    run: list[dict[str, object]] = []
    for title in titles:
        if run and (
            page_onsets(title)[0][1] - page_onsets(run[-1])[-1][1] > WORD_REACH_SECONDS * rate
            or title.get("style") != run[-1].get("style")
            or sum(len(str(item["text"])) for item in run) > LONGEST_RUN_CHARACTERS
        ):
            yield run
            run = []
        run.append(title)
    if run:
        yield run


def spoken(mark: str) -> bool:
    """Whether a grapheme is voice, not the space or mark between words."""
    return bool(mark.strip()) and mark not in caption_linguistics.UNSPOKEN_MARKS


def forced_breaks(
    marks: Sequence[str],
    frames: Sequence[int],
    quiet: Sequence[tuple[float, float]],
    rate: int,
    starts: frozenset[int] = frozenset(),
    costs: Sequence[float] | None = None,
) -> frozenset[int]:
    """Graphemes that must open a page: the first one said after a measured silence, when the page
    would otherwise read across it, and the one after every sentence end, so no page reads across a
    sentence (user, 2026-12-08: accept more pages, the sentence split is the intended change). A
    break no page can end at (a grapheme on the same frame as the one before, not a title's own
    first) is left out: forcing it left the run unpagable, so its words vanished from the plan."""
    forced: set[int] = set()
    for index, mark in enumerate(marks):
        if (
            mark in SENTENCE_END
            and index + 1 < len(marks)
            and marks[index + 1] not in caption_linguistics.PROHIBITED_LINE_START
            and (index + 1 in starts or frames[index + 1] > frames[index])
        ):
            forced.add(index + 1)
    for start, stop in quiet:
        if stop - start < SILENCE_BREAK_SECONDS:
            continue
        point = next(
            (
                index
                for index, frame in enumerate(frames)
                if frame >= start * rate and spoken(marks[index])
            ),
            None,
        )
        if (
            point
            and (costs is None or costs[point] < LEANING_COST)
            and any(
                spoken(marks[index]) and frames[index] <= start * rate for index in range(point)
            )
        ):
            forced.add(point)
    return frozenset(forced)


def speech_run(
    titles: list[dict[str, object]],
    words: str,
    terms: Sequence[str],
    *,
    size: float,
    width: float,
    rate: int,
    lines: int = MAX_LINES,
    quiet: Sequence[tuple[float, float]] = (),
    pauses: Sequence[tuple[float, float]] = (),
) -> SpeechRun:
    """``titles`` as one sequence of graphemes, ready to page into at most ``lines`` lines; a
    measured silence in ``quiet`` ends a page."""
    onsets = [
        (mark, frame, at) for at, title in enumerate(titles) for mark, frame in page_onsets(title)
    ]
    marks = [mark for mark, _, _ in onsets]
    frames = [frame for _, frame, _ in onsets]
    source = [at for _, _, at in onsets]
    starts = frozenset(at for at in range(len(marks)) if at == 0 or source[at] != source[at - 1])
    costs = break_costs(marks, words, terms)
    # Prefix sums of the per-grapheme beats (numpy: one SIMD pass) so ``page_cost`` and
    # ``stray_lines`` read a page's morae in O(1) instead of starting mecari per candidate page.
    beats = np.array(
        [
            1 if mark == "ー" else 0 if not spoken(mark) or not mark.strip() else spoken_beats(mark)
            for mark in marks
        ],
        dtype=np.int32,
    )
    morae = np.empty(len(marks) + 1, dtype=np.int32)
    morae[0] = 0
    np.cumsum(beats, out=morae[1:])
    return SpeechRun(
        titles=titles,
        marks=marks,
        frames=frames,
        source=source,
        costs=costs,
        widths=list(
            accumulate((caption_safe_wrap.measure_em(mark, size)[0] for mark in marks), initial=0.0)
        ),
        starts=starts,
        size=size,
        width=width,
        rate=rate,
        lines=lines,
        forced=forced_breaks(marks, frames, quiet, rate, starts, costs),
        pauses=pauses,
        morae=morae.tolist(),
    )


def inked(run: SpeechRun, start: int, end: int) -> tuple[int, int]:
    """``start`` and ``end`` without the spaces at their edges."""
    while start < end and not run.marks[start].strip():
        start += 1
    while end > start and not run.marks[end - 1].strip():
        end -= 1
    return start, end


def shown_edges(run: SpeechRun, start: int, end: int) -> tuple[int, int]:
    """``start`` and ``end`` without the spaces and terminal marks a page does not show: a page's
    own first and last comma are dropped (``caption_plan.without_full_stops``), so the pager must
    not let them take a line's width (user, 2026-12-12: "集まってないんですけど、" wrapped
    before ん only because its trailing comma overflowed the line)."""
    start, end = inked(run, start, end)
    while start < end and run.marks[start] in caption_timing.TERMINAL_MARKS:
        start += 1
    while end > start and run.marks[end - 1] in caption_timing.TERMINAL_MARKS:
        end -= 1
    return inked(run, start, end)


def inside_word(cost: float) -> bool:
    """A break that splits a word: no morpheme boundary at all, or a word the video says as one.
    A katakana boundary only leans against a break, so it is not one."""
    return cost >= INSIDE_COST or WORD_COST <= cost < KATAKANA_COST


def wrap_point(
    run: SpeechRun, start: int, end: int, *, natural: bool = False, word_splits: bool = True
) -> int | None:
    """Where a page wraps: 0 when one line fits, else the most even break weighing how badly it
    reads (transcribe app ``balanced_split``), or None when two lines cannot hold it; with
    ``natural``, only breaks before a phrase end, and never inside a word unless ``word_splits``."""
    if run.widths[end] - run.widths[start] <= run.width:
        return 0
    if run.widths[end] - run.widths[start] > MAX_LINES * run.width + run.size:
        return None
    best, chosen = (math.inf, math.inf), None
    for point in range(start + 1, end):
        if natural and run.costs[point] >= LEANING_COST:
            continue
        if not word_splits and inside_word(run.costs[point]):
            continue
        score = two_line_score(run, start, point, end)
        if score is not None and score < best:
            best, chosen = score, point
    return chosen


def two_line_score(run: SpeechRun, start: int, point: int, end: int) -> tuple[float, float] | None:
    """How a wrap before ``point`` reads (line tier, then imbalance and how badly the break reads),
    or None when a line is too wide."""
    first, stop = inked(run, start, point)
    second, last = inked(run, point, end)
    left, right = run.widths[stop] - run.widths[first], run.widths[last] - run.widths[second]
    if max(left, right) > run.width:
        return None
    return (
        line_tier(
            run,
            point,
            (stop - first, last - second),
            (line_morae(run, first, stop), line_morae(run, second, last)),
        ),
        abs(left - right) / run.size + line_break_cost(run, point) * LINE_EMS_PER_COST,
    )


def line_break_cost(run: SpeechRun, point: int) -> float:
    """How badly a line break before ``point`` reads: a split inside a word yields to any other
    wrap, so it is priced far above the imbalance it could spare, in proportion to how badly it
    reads (a word the video says as one still beats a break with no boundary at all)."""
    cost = run.costs[point]
    return WORD_SPLIT_COST * cost / INSIDE_COST if cost >= WORD_COST else cost


def wrap_points(run: SpeechRun, start: int, end: int) -> tuple[int, ...] | None:
    """Where a page wraps: () when one line fits, two lines as ``wrap_point`` wraps them, else,
    when the run allows three, the break pair weighing worst line tier, then imbalance and how
    badly the breaks read; None when no allowed lines hold it. Phrase ends come first, then
    morpheme ends, and a break inside a word only when nothing else holds the page."""
    for natural, word_splits in ((True, False), (False, False), (False, True)):
        points = _wrap_points(run, start, end, natural=natural, word_splits=word_splits)
        if points is not None:
            return points
    return None


def _wrap_points(
    run: SpeechRun, start: int, end: int, *, natural: bool, word_splits: bool = True
) -> tuple[int, ...] | None:
    """``wrap_points``, with breaks before a leaning word allowed only when ``natural`` is False
    and breaks inside a word only when ``word_splits``."""
    two = wrap_point(run, start, end, natural=natural, word_splits=word_splits)
    if two == 0:
        return ()
    if run.lines < THREE_LINES or run.widths[end] - run.widths[start] > (
        run.lines * run.width + run.size
    ):
        return None if two is None else (two,)
    scored = None if two is None else two_line_score(run, start, two, end)
    three = (
        None
        if scored is not None and scored[0] < LINE_TIERS[-1]
        else three_lines(run, start, end, natural=natural, word_splits=word_splits)
    )
    if two is not None and (three is None or scored is None or three[0] >= scored):
        return (two,)
    return None if three is None else three[1]


def three_lines(
    run: SpeechRun, start: int, end: int, *, natural: bool = False, word_splits: bool = True
) -> tuple[tuple[float, float], tuple[int, int]] | None:
    """The best pair of breaks wrapping graphemes ``start`` to ``end`` into three lines, with how
    it reads (worst line tier, then imbalance and how badly the breaks read); with ``natural``,
    only pairs of phrase ends, and never inside a word unless ``word_splits``."""
    best, chosen = (math.inf, math.inf), None
    for first_break in range(start + 1, end - 1):
        if natural and run.costs[first_break] >= LEANING_COST:
            continue
        if not word_splits and inside_word(run.costs[first_break]):
            continue
        for second_break in range(first_break + 1, end):
            if natural and run.costs[second_break] >= LEANING_COST:
                continue
            if not word_splits and inside_word(run.costs[second_break]):
                continue
            spans = [
                inked(run, *edge)
                for edge in ((start, first_break), (first_break, second_break), (second_break, end))
            ]
            wide = [run.widths[stop] - run.widths[begin] for begin, stop in spans]
            if max(wide) > run.width or min(stop - begin for begin, stop in spans) == 0:
                continue
            counts = [stop - begin for begin, stop in spans]
            morae = [line_morae(run, begin, stop) for begin, stop in spans]
            score = (
                max(
                    line_tier(run, first_break, (counts[0], counts[1]), (morae[0], morae[1])),
                    line_tier(run, second_break, (counts[1], counts[2]), (morae[1], morae[2])),
                ),
                (max(wide) - min(wide)) / run.size
                + (line_break_cost(run, first_break) + line_break_cost(run, second_break))
                * LINE_EMS_PER_COST,
            )
            if score < best:
                best, chosen = score, (first_break, second_break)
    return None if chosen is None else (best, chosen)


def line_tier(
    run: SpeechRun,
    point: int,
    counts: tuple[int, int],
    morae: tuple[int, int] | None = None,
) -> float:
    """How far a line break is from the best kind, whatever the balance: a phrase end with no stray
    line (a grapheme or two, or a mora or two), then a phrase end, then anything that fits
    ("長い/んだよ" only when nothing else does)."""
    if run.costs[point] >= LEANING_COST:
        return LINE_TIERS[2]
    stray = min(counts) <= STRAY_GRAPHEMES or (morae is not None and min(morae) <= STRAY_MORAE)
    return LINE_TIERS[1] if stray else LINE_TIERS[0]


def line_morae(run: SpeechRun, begin: int, stop: int) -> int:
    """The morae a line says: the run's SIMD prefix sums, or the exact analyzer without them."""
    if run.morae:
        return run.morae[stop] - run.morae[begin]
    return caption_display_hold.beats("".join(run.marks[begin:stop]))


def page_cost(run: SpeechRun, span: tuple[int, int]) -> float:
    """How badly a page reads; a page shows graphemes ``start`` to ``end``. Fewer, readable pages
    win (transcribe app ``page_cost``)."""
    start, end = shown_edges(run, *span)
    if start == end:
        return 0.0
    points = wrap_points(run, start, end)
    wide = run.widths[end] - run.widths[start]
    if points is None:
        return FORCED_PAGE_COST + wide / run.size
    count = sum(1 for mark in run.marks[start:end] if mark.strip())
    seconds = (run.frames[end - 1] - run.frames[start]) / run.rate
    closes = (
        run.frames[span[1]] if span[1] < len(run.marks) else int(str(run.titles[-1]["endFrame"]))
    )
    speed = wide / run.size / max(seconds, SHORTEST_SPEECH_SECONDS)
    morae = line_morae(run, start, end)
    return (
        PAGE_COST
        + (seconds / PAGE_TARGET_SECONDS) ** 2
        + WIDTH_PAGE_COST * (wide / run.width) ** 2
        + (TINY_PAGE_COST if count <= STRAY_GRAPHEMES or morae <= STRAY_MORAE else 0.0)
        + (SHORT_PAGE_COST if STRAY_GRAPHEMES < count <= SHORT_PAGE_GRAPHEMES else 0.0)
        + (FLASH_COST if (closes - run.frames[start]) / run.rate < SHORTEST_PAGE_SECONDS else 0.0)
        + min(max(speed / FAST_READING - 1.0, 0.0) * FAST_PAGE_COST, FASTEST_PAGE_COST)
        # The ASR times a phrase short, so a page can span fewer frames than it has graphemes; those
        # graphemes then share a frame and flash at once (``caption_plan.distinct`` cannot spread
        # them). Charging the deficit makes the DP pick a page it can actually show in sequence.
        + ROOM_COST * max(0, count - 1 - (closes - run.frames[start]))
        + (OVERLONG_PAGE_COST if seconds > LONGEST_PAGE_SECONDS else 0.0)
        + UNNATURAL_BREAK_COST
        * sum(
            max(run.costs[point], WORD_SPLIT_COST)
            if run.costs[point] >= WORD_COST
            else run.costs[point]
            for point in points
            if run.costs[point] >= LEANING_COST
        )
        + (TINY_PAGE_COST if stray_lines(run, (start, end), points) else 0.0)
        + SENTENCE_INSIDE_COST * sentence_ends_inside(run, start, end)
    )


def ends_sentence(run: SpeechRun, point: int) -> bool:
    """Whether a sentence ends before grapheme ``point``: only the mark itself (``。！？!?``)
    says so. A cheap break (``CLOSING_COST``) is a morpheme boundary that ``break_cost`` already
    prices, and every page long enough to read holds several of them -- counting those as sentence
    ends reported pages as holding a sentence they never held."""
    return point > 0 and run.marks[point - 1] in SENTENCE_END


def sentence_ends_inside(run: SpeechRun, start: int, end: int) -> int:
    """Sentence ends inside a page, not counting those just by its edges: within ``SENTENCE_MARGIN``
    graphemes, or nearer an edge than the shortest page a split may make. There the pager cannot
    put a boundary -- it would leave a page under ``MIN_SENTENCE_PAGE_SECONDS`` -- so the end is the
    page's own, however many graphemes the onsets squeeze against it."""
    span = MIN_SENTENCE_PAGE_SECONDS * run.rate
    # A page too short for the pager to split at all keeps whatever sentence end it holds: there
    # is no boundary to put anywhere, so every interior end is the page's own.
    splittable = run.frames[end - 1] - run.frames[start] >= 2 * span
    return sum(
        ends_sentence(run, point)
        for point in range(start + SENTENCE_MARGIN, end - SENTENCE_MARGIN + 1)
        if not splittable
        or (
            run.frames[point] - run.frames[start] >= span
            and run.frames[end - 1] - run.frames[point] >= span
        )
    )


def stray_lines(run: SpeechRun, span: tuple[int, int], points: Sequence[int]) -> bool:
    """Whether a wrapped page has a line of a grapheme or two, or of one or two morae."""
    edges = [span[0], *points, span[1]]
    lines = [inked(run, begin, stop) for begin, stop in itertools.pairwise(edges)]
    return bool(points) and any(
        stop - begin <= STRAY_GRAPHEMES or line_morae(run, begin, stop) <= STRAY_MORAE
        for begin, stop in lines
    )


def break_cost(
    run: SpeechRun, point: int, *, morphemes: bool = True, word_splits: bool = True
) -> float:
    """What ending a page before grapheme ``point`` costs; infinite if a grapheme would never show.
    A pause makes a phrase end natural, and a natural break paging already chose stays. With
    ``word_splits`` False a boundary inside a word is refused outright."""
    if point >= len(run.marks):
        return 0.0
    # A page drops its own last terminal mark (``shown_edges``), so the frame that decides whether
    # this grapheme would show is the last one the page actually draws.
    shown = point - 1
    while shown > 0 and (
        run.marks[shown] in caption_timing.TERMINAL_MARKS or not run.marks[shown].strip()
    ):
        shown -= 1
    if point not in run.starts and run.frames[point] <= run.frames[shown]:
        return math.inf
    cost = run.costs[point]
    if cost < HEAVY_PHRASE_COST and run.frames[point] - run.frames[point - 1] >= (
        PHRASE_PAUSE_SECONDS * run.rate
    ):
        cost = CLAUSE_COST
    if (
        run.pauses
        and point > 0
        and cost < WORD_COST
        and paused_between(run.pauses, run.frames[point - 1], run.frames[point], run.rate)
    ):
        cost = CLAUSE_COST
    if cost >= INSIDE_COST and morphemes:
        # A page never ends inside a morpheme: nothing can wrap it back together.
        return math.inf
    if cost >= WORD_COST:
        # A page ending inside a word reads worse than a short page, exactly as a line break there
        # does, and worse than any other page shape: the price is far above every balance and
        # timing term, so the pager takes a word split only when no pagination avoids one.
        return max(cost, WORD_SPLIT_COST) if word_splits else math.inf
    if cost >= LEANING_COST:
        # A page ends before a leaning word only when no pagination of the run avoids it: the
        # price is far above any page shape, as an inside-word break's is.
        return cost * UNNATURAL_BREAK_COST
    return cost - KEPT_BREAK_CREDIT if point in run.starts else cost


def page_spans(run: SpeechRun) -> list[tuple[int, int]]:
    """The cheapest pages over the whole run, each (first grapheme, end); a page never reads
    across a silence, so a forced break ends one page and opens the next. No page ends inside a
    word while any pagination keeps every word whole, and none ends inside a morpheme unless the
    run has no pagination that keeps every morpheme whole."""
    for kwargs in (
        {"morphemes": True, "word_splits": False},
        {"morphemes": True},
        {"morphemes": False},
    ):
        spans = _spans(run, **kwargs)
        if spans and all(wrap_points(run, *shown_edges(run, *span)) is not None for span in spans):
            return spans
    return []


def _spans(run: SpeechRun, *, morphemes: bool, word_splits: bool = True) -> list[tuple[int, int]]:
    count = len(run.marks)
    best = [0.0, *[math.inf] * count]
    origin = [0] * (count + 1)
    for end in range(1, count + 1):
        stop = break_cost(run, end, morphemes=morphemes, word_splits=word_splits)
        if stop == math.inf:
            continue
        for start in range(end - 1, -1, -1):
            too_wide = run.widths[end] - run.widths[start] > run.lines * run.width + run.size
            if too_wide and best[end] < math.inf:
                break
            if best[start] == math.inf:
                continue
            if any(start < point < end for point in run.forced):
                continue
            cost = best[start] + page_cost(run, (start, end)) + stop
            if cost < best[end]:
                best[end], origin[end] = cost, start
    if best[count] == math.inf:
        return []
    spans: list[tuple[int, int]] = []
    end = count
    while end:
        spans.append((origin[end], end))
        end = origin[end]
    return spans[::-1]


def shown_page(run: SpeechRun, span: tuple[int, int], points: Sequence[int]) -> dict[str, object]:
    """The page for ``span``, wrapped at ``points``, its last line where its last title's was."""
    start, end = inked(run, *span)
    last = run.titles[run.source[end - 1]]
    marks, frames = run.marks[start:end], run.frames[start:end]
    if points:
        lines = [
            inked(run, begin, stop) for begin, stop in itertools.pairwise([start, *points, end])
        ]
        marks, frames = [], []
        for begin, stop in lines:
            # A wrap point whose slice is only spaces leaves no grapheme to draw: it is not a
            # line, and giving it one writes a blank row into the page (measured 2026-12-11:
            # 'こぽこファームに\n\nひとりで', which the SRT reader rejects, so the whole recording
            # left the catalog and `summarize` failed with "No matching loaded videos").
            if begin >= stop:
                continue
            if marks:
                marks.append("\n")
                frames.append(run.frames[begin])
            marks += run.marks[begin:stop]
            frames += run.frames[begin:stop]
    text = "".join(marks)
    begins = (
        caption_plan.integer(run.titles[run.source[start]]["startFrame"], "startFrame")
        if start in run.starts
        else run.frames[start]
    )
    kept = span[1] >= len(run.marks) or span[1] in run.starts
    end_frame = int(str(last["endFrame"])) if kept else int(run.frames[span[1]])
    # A page whose tail the ASR timed before its own start has no frames to show graphemes in: it
    # keeps one, so its onsets stay inside it (measured 2026-12-11: caption-plan refused 40..7).
    end_frame = max(end_frame, begins + 1)
    # The word times a page is built from can land several graphemes on one frame (a word the ASR
    # timed short, or a page whose tail it timed before its own end): they show in sequence over the
    # page's own frames instead (measured 2026-12-09: 12 pages of one delivery).
    spread = iter(
        caption_plan.distinct(
            [frame for mark, frame in zip(marks, frames, strict=True) if mark != "\n"], end_frame
        )
    )
    frames = [
        next(spread) if mark != "\n" else frame for mark, frame in zip(marks, frames, strict=True)
    ]
    # A line's own frame is the word's, which the spread run may already have passed, and a page
    # whose tail the ASR timed before its end sits past it: a plan needs every onset inside the
    # page and in reading order, so the page's own frames decide.
    frames = [max(begins, min(frame, end_frame - 1)) for frame in frames]
    # A newline is not said, so it may only sit between the frames of the graphemes around it: a
    # break whose word the ASR timed at the page's end must not drag the line after it onto that one
    # frame, undoing the spread above (measured 2026-12-11: 10 graphemes at one frame).
    previous = begins
    for index, mark in enumerate(marks):
        if mark != "\n":
            frames[index] = max(frames[index], previous)
            previous = frames[index]
    for index, mark in enumerate(marks):
        if mark != "\n":
            continue
        after = next(
            (frames[at] for at in range(index + 1, len(frames)) if marks[at] != "\n"),
            end_frame - 1,
        )
        frames[index] = max(frames[index - 1] if index else begins, min(frames[index], after))
    moved = text.count("\n") - str(last["text"]).count("\n")
    return {
        **last,
        "text": text,
        "startFrame": begins,
        "endFrame": end_frame,
        "graphemeFrames": frames,
        "y": float(str(last["y"])) + moved * EM_ADVANCE * run.size,
    }


def split_at_silences(
    titles: Sequence[dict[str, object]], silences: Sequence[tuple[float, float]], rate: int
) -> list[dict[str, object]]:
    """``titles`` with every page that reads across a silence split there: the page before ends
    where the voice stops, and the words after it open a page where the voice starts again. Each
    part keeps its page's text, line breaks, style and position."""
    result: list[dict[str, object]] = []
    for title in titles:
        result += [
            within_voice(part, silences, rate) for part in _silence_parts(title, silences, rate)
        ]
    return result


def in_span(frames: Sequence[int], opens: int, closes: int) -> list[int]:
    """``frames`` clamped into the page's own half-open span ``[opens, closes)``: a plan needs every
    onset inside its page, and a silence split moves graphemes to the page's edges (measured
    2026-12-11: onsets landing exactly on ``endFrame`` refused the whole plan)."""
    last = max(closes, opens + 1) - 1
    return [min(max(frame, opens), last) for frame in frames]


def held_at_silence(text: str, start: int, quiet: int, following: int, rate: int) -> int:
    """Hold a page ending at a silence into the gap before the next voice, without crossing
    ``MIN_GAP_FRAMES`` before it (caption_display_hold.held_end)."""
    held = caption_display_hold.held_end(
        text,
        Fraction(start, rate),
        Fraction(quiet, rate),
        following=Fraction(following, rate),
        rate=rate,
    )
    return max(quiet, int(held * rate))


def _silence_parts(
    title: dict[str, object], silences: Sequence[tuple[float, float]], rate: int
) -> list[dict[str, object]]:
    """``title`` split at the silences its words read across, in order."""
    marks = list(str(title["text"]))
    frames = [int(str(frame)) for frame in caption_plan.rows_of(title["graphemeFrames"])]
    begin, end = int(str(title["startFrame"])), int(str(title["endFrame"]))
    cuts: list[tuple[int, int, int]] = []
    for start, stop in silences:
        if stop - start < SILENCE_BREAK_SECONDS:
            continue
        quiet, voice = math.ceil(start * rate), math.ceil(stop * rate)
        if begin < quiet < end and voice > end:
            if not any(spoken(marks[index]) and frames[index] >= quiet for index in range(len(marks))):
                return [{**title, "endFrame": max(begin + 1, quiet)}]
            continue
        if not (begin <= quiet and voice <= end):
            continue
        first = next(
            (
                index
                for index in range(len(marks))
                if frames[index] >= quiet and spoken(marks[index])
            ),
            None,
        )
        if first is None:
            # Only unspoken marks ("?") sit after the silence: they belong to the words before it,
            # so show them before the pause instead of holding a grapheme across it.
            if not any(
                spoken(marks[index]) and frames[index] <= quiet for index in range(len(marks))
            ):
                continue
            clamped = in_span([min(frame, quiet) for frame in frames], begin, quiet)
            if clamped == frames and end <= quiet:
                continue
            return [
                {
                    **title,
                    "graphemeFrames": clamped,
                    "endFrame": held_at_silence(str(title["text"]), begin, quiet, voice, rate),
                }
            ]
        said = any(spoken(marks[index]) and frames[index] <= quiet for index in range(first or 0))
        if not first or not said:
            continue
        # The words said across the silence end at a phrase end: the page ends where the last
        # phrase before the voice resumes does, so a word is never split over the two pages.
        limit = next(
            (
                index
                for index in range(len(marks))
                if frames[index] >= voice and spoken(marks[index])
            ),
            len(marks),
        )
        point = max(
            (
                index + 1
                for index in range(first - 1, limit)
                if phrase_end(str(title["text"]), index)
            ),
            default=0,
        )
        if not point:
            # No phrase end across the silence: still break at the silence boundary rather than
            # showing words from after the pause on the same page (user, 2026-12-25).
            point = first
        # ``MIN_SPLIT_GRAPHEMES`` guards a lone grapheme, not a lone spoken one: "何?" is a page.
        before = sum(1 for index in range(point) if marks[index].strip())
        after = sum(1 for index in range(point, len(marks)) if marks[index].strip())
        if point >= len(marks) or (cuts and point <= cuts[-1][0]):
            continue
        if before < MIN_SPLIT_GRAPHEMES or after < MIN_SPLIT_GRAPHEMES:
            continue
        cuts.append((point, quiet, voice))
    if not cuts:
        return [title]
    bounds = [0, *[cut[0] for cut in cuts], len(marks)]
    edges = [
        (begin, cuts[0][1]),
        *((cuts[index - 1][2], cuts[index][1]) for index in range(1, len(cuts))),
        (cuts[-1][2], end),
    ]
    parts: list[dict[str, object]] = []
    for part_index, ((opens, closes), (first, last)) in enumerate(
        zip(edges, zip(bounds, bounds[1:], strict=False), strict=True)
    ):
        while first < last and not marks[first].strip():
            first += 1
        while last > first and not marks[last - 1].strip():
            last -= 1
        held = frames[first:last]
        if held and held[0] < opens:
            held = [frame + opens - held[0] for frame in held]
        text = "".join(marks[first:last])
        if text.strip():
            # A part begins when its first grapheme does: starting at the silence's end before
            # the first onset drew the page blank (``late``).
            start = max(opens, min(held[0], closes - 1)) if held else opens
            end_frame = max(closes, start + 1)
            if part_index < len(cuts):
                end_frame = held_at_silence(text, start, closes, edges[part_index + 1][0], rate)
            parts.append(
                {
                    **title,
                    "text": text,
                    "graphemeFrames": in_span(held, start, closes),
                    "startFrame": start,
                    "endFrame": end_frame,
                }
            )
    return parts


def pin_silences(
    titles: Sequence[dict[str, object]], silences: Sequence[tuple[float, float]], rate: int
) -> list[dict[str, object]]:
    """``titles`` with every page boundary that falls in a silence pinned to it: the page before
    ends when the voice stops, the page after starts when it starts again, its graphemes held
    between those two frames."""
    result = [{**title} for title in titles]
    starts = [math.ceil(start * rate) for start, _ in silences]
    for left, right in zip(result, result[1:], strict=False):
        boundary = int(str(left["endFrame"]))
        index = bisect.bisect_right(starts, boundary) - 1
        if index < 0:
            continue
        quiet, voice = starts[index], math.ceil(silences[index][1] * rate)
        if (
            boundary > voice
            or voice <= quiet
            or quiet <= int(str(left["startFrame"]))
            or voice >= int(str(right["endFrame"]))
        ):
            continue
        before = [frame for mark, frame in page_onsets(left) if spoken(mark)]
        after = [frame for mark, frame in page_onsets(right) if spoken(mark)]
        if not before or not after or before[-1] > quiet or after[0] > voice:
            continue
        # The page ends where the voice stops, but is held into the silence (up to the minimum
        # display time and the next page's gap) so a short utterance between two pauses is not a
        # flash (measured 2026-12-23: '待って' shown 0.23 s while 0.63 s of silence followed).
        held = caption_display_hold.held_end(
            str(left["text"]),
            Fraction(int(str(left["startFrame"])), rate),
            Fraction(quiet, rate),
            following=Fraction(voice, rate),
            rate=rate,
        )
        left["endFrame"] = max(quiet, int(held * rate))
        # No drawn grapheme may still be waiting after the voice stops.
        left["graphemeFrames"] = [
            min(int(str(frame)), quiet - 1)
            for frame in caption_plan.rows_of(left["graphemeFrames"])
        ]
        frames = [int(str(frame)) for frame in caption_plan.rows_of(right["graphemeFrames"])]
        reach = int(str(right["endFrame"]))
        if reach > voice + 1 and frames[0] < reach:
            right["graphemeFrames"] = caption_plan.distinct(
                [
                    voice + round((frame - frames[0]) * (reach - 1 - voice) / (reach - frames[0]))
                    for frame in frames
                ],
                reach,
            )
        else:
            right["graphemeFrames"] = [voice] * len(frames)
        right["startFrame"] = voice
    return result


def closed_holes(
    titles: Sequence[dict[str, object]], silences: Sequence[tuple[float, float]], rate: int
) -> list[dict[str, object]]:
    """``titles`` with every hole the voice runs through closed: the graphemes after it are pulled
    back by the hole's width, so a page never jumps forward while the voice goes on
    (``sparse_findings``). ``pin_silences`` only moves a page boundary that falls in a silence; a
    hole inside a page is left to this pass. A real silence keeps its hole."""
    result = [{**title} for title in titles]
    for title in result:
        frames = [int(str(frame)) for frame in caption_plan.rows_of(title["graphemeFrames"])]
        marks = graphemes(str(title["text"]))
        if len(frames) != len(marks):
            continue
        begin = int(str(title["startFrame"]))
        stop = int(str(title["endFrame"]))
        shift = 0
        repaired = list(frames)
        previous: int | None = None
        for index, mark in enumerate(marks):
            if mark == "\n":
                continue
            frame = frames[index] - shift
            if (
                previous is not None
                and frame - previous > 1
                and reads_across_hole(previous / rate, frame / rate, silences)
            ):
                shift += frame - previous - 1
                frame = previous + 1
            repaired[index] = max(min(frame, stop - 1), begin)
            previous = repaired[index]
        if repaired != frames:
            title["graphemeFrames"] = repaired
    return result


def repair_line_breaks(
    titles: Sequence[dict[str, object]],
    style: dict[str, object],
    width: float,
    terms: Sequence[str] = (),
) -> list[dict[str, object]]:
    """``titles`` with every in-page line break moved to the nearest position where the break reads
    naturally, so no line starts on a particle or inside a word. A newline is not said, so the
    spoken text is unchanged."""
    words = "".join(unspaced(str(title["text"])) for title in titles)
    result: list[dict[str, object]] = []
    for title in titles:
        onsets = page_onsets(title)
        marks = [mark for mark, _ in onsets]
        frames = [frame for _, frame in onsets]
        starts = line_starts(str(title["text"]))
        if len(marks) < 3 or not starts:
            result.append(title)
            continue
        costs = break_costs(marks, words, terms)
        natural = [index for index in range(1, len(marks)) if costs[index] < LEANING_COST]
        size = float(str(record(title.get("style", style))["fontSize"]))
        # The nearest natural break that the page can actually hold: one that does not fit is no
        # better than the leaning break it replaces, however close it is.
        fitted = [
            index
            for index in natural
            if (split := split_lines("".join(marks), [index], frames)) is not None
            and lines_fit(list(split[0]), size, width)
        ]
        pool = fitted or natural
        moved = (
            sorted(
                min(pool, key=lambda index: abs(index - at)) if costs[at] >= LEANING_COST else at
                for at in starts
            )
            if pool
            else []
        )
        shown = split_lines("".join(marks), moved, frames) if moved else None
        if shown is None:
            result.append(title)
            continue
        if lines_fit(list(shown[0]), size, width):
            result.append({**title, "text": shown[0], "graphemeFrames": shown[1]})
            continue
        # The natural break does not fit two lines, so the page kept a break that starts a line on
        # a particle. A third line at cheap positions is better than a mid-phrase break: the same
        # lever took the page class 108 -> 95 (measured 2026-12-07).
        grown = wrap_three("".join(marks), frames, size, width)
        if grown is not None:
            result.append({**title, "text": grown[0], "graphemeFrames": grown[1]})
            continue
        result.append(title)
    return result


def page_at(title: dict[str, object], point: int) -> list[dict[str, object]] | None:
    """``title`` cut in two pages at spoken grapheme ``point``; None when a part would be empty."""
    frames = [int(str(frame)) for frame in caption_plan.rows_of(title["graphemeFrames"])]
    head, head_frames, rest, rest_frames = take_front(str(title["text"]), frames, point)
    if not unspaced(head) or not unspaced(rest) or not head_frames or not rest_frames:
        return None
    start, end = int(str(title["startFrame"])), int(str(title["endFrame"]))
    return [
        {
            **title,
            "text": head,
            "graphemeFrames": head_frames,
            "endFrame": max(head_frames[-1], start + 1),
        },
        {
            **title,
            "text": rest,
            "graphemeFrames": rest_frames,
            "startFrame": min(rest_frames[0], end - 1),
        },
    ]


def line_starts(text: str) -> list[int]:
    """Where each line after the first starts, as an index into the spoken graphemes."""
    starts: list[int] = []
    spoken = 0
    for mark in text:
        if mark == "\n":
            starts.append(spoken)
        else:
            spoken += 1
    return starts


def split_lines(
    spoken: str, starts: Sequence[int], frames: Sequence[int]
) -> tuple[str, list[int]] | None:
    """``spoken`` with a newline at each of ``starts``, and the frame of every grapheme; None when
    a break would leave an empty line."""
    # The same point named twice is one break: keeping both writes a blank row between them.
    starts = list(dict.fromkeys(starts))
    if any(not 0 < at < len(spoken) for at in starts):
        return None
    bounds = [0, *starts, len(spoken)]
    text = "\n".join(spoken[first:last] for first, last in zip(bounds, bounds[1:], strict=False))
    held: list[int] = []
    spoken_at = 0
    for mark in text:
        if mark == "\n":
            held.append(frames[min(spoken_at, len(frames) - 1)])
        else:
            held.append(frames[spoken_at])
            spoken_at += 1
    return text, held


def lines_fit(marks: Sequence[str], size: float, width: float) -> bool:
    """Whether every line of ``marks`` measures within ``width``."""
    return all(
        sum(caption_safe_wrap.measure_em(mark, size)[0] for mark in line) <= width
        for line in "".join(marks).split("\n")
    )


def wrap_three(
    text: str,
    frames: Sequence[int],
    size: float,
    width: float,
    words: str = "",
    terms: Sequence[str] = (),
) -> tuple[str, list[int]] | None:
    """``text`` re-wrapped into ``THREE_LINES`` lines at cheap positions, or None when no pair of
    cheap positions lets every line fit ``width``. A move that only grows a page past its line
    count is still taken: refusing it left 108 page edges flagged, 86 of them with a cheap
    alternative (measured 2026-12-07)."""
    spoken = text.replace("\n", "")
    kept = [frame for mark, frame in zip(text, frames, strict=False) if mark != "\n"]
    if not spoken or len(kept) != len(spoken):
        return None
    costs = break_costs(list(spoken), words or spoken, terms)
    cheap = [at for at in range(1, len(spoken)) if costs[at] < LEANING_COST]
    for first in cheap:
        for second in cheap:
            if second <= first:
                continue
            shown = split_lines(spoken, [first, second], kept)
            if shown is not None and lines_fit(list(shown[0]), size, width):
                return shown
    return None


def repair_page_breaks(
    titles: Sequence[dict[str, object]],
    style: dict[str, object],
    width: float,
    rate: int,
    terms: Sequence[str] = (),
    quiet: Sequence[tuple[float, float]] = (),
) -> list[dict[str, object]]:
    """``titles`` with every page edge that falls inside a phrase moved to the nearest break that
    reads naturally, so no page starts on a particle or in the middle of a word. The graphemes
    move between the two pages with their frames, and only a move that leaves both pages fitting
    ``width`` is taken. A move whose graphemes sit inside a measured silence in ``quiet`` is
    refused: it would carry their frames across the pause and the silence split could no longer
    land on it (measured 2026-12-07)."""
    words = "".join(unspaced(str(title["text"])) for title in titles)
    result = [dict(title) for title in titles]
    for index in range(len(result) - 1):
        left, right = result[index], result[index + 1]
        before, after = page_onsets(left), page_onsets(right)
        if not before or not after:
            continue
        marks = [mark for mark, _ in before + after]
        costs = break_costs(marks, words, terms)
        at = len(before)
        if costs[at] < LEANING_COST or after[0][1] - before[-1][1] > PHRASE_PAUSE_SECONDS * rate:
            continue
        natural = [k for k in range(1, len(marks)) if costs[k] < LEANING_COST]
        if not natural:
            continue
        move = min(natural, key=lambda k: abs(k - at))
        if quiet:
            # Refuse only a move that carries the edge across a measured silence: then the page
            # would read across the pause and the silence split could no longer land on it.
            # Testing the moved graphemes' frames instead refused almost every move, because a
            # silence covers much of the timeline (measured 2026-12-07: 266 -> 266).
            edge = before[-1][1]
            moved_edge = after[move - at - 1][1] if move > at else before[move - 1][1]
            low, high = min(edge, moved_edge), max(edge, moved_edge)
            if any(start * rate <= high and low <= stop * rate for start, stop in quiet):
                continue
        size = float(str(record(left.get("style", style))["fontSize"]))
        if move > at:
            head, head_frames, rest, rest_frames = take_front(
                str(right["text"]),
                [int(str(frame)) for frame in caption_plan.rows_of(right["graphemeFrames"])],
                move - at,
            )
            left_text, left_frames = (
                str(left["text"]) + head,
                [
                    *[int(str(frame)) for frame in caption_plan.rows_of(left["graphemeFrames"])],
                    *head_frames,
                ],
            )
            right_text, right_frames = rest, rest_frames
        else:
            head, head_frames, rest, rest_frames = take_front(
                str(left["text"]),
                [int(str(frame)) for frame in caption_plan.rows_of(left["graphemeFrames"])],
                move,
            )
            left_text, left_frames = head, head_frames
            right_text, right_frames = (
                rest + str(right["text"]),
                [
                    *rest_frames,
                    *[int(str(frame)) for frame in caption_plan.rows_of(right["graphemeFrames"])],
                ],
            )
        if not unspaced(left_text) or not unspaced(right_text):
            continue
        if not lines_fit(list(left_text), size, width):
            grown = wrap_three(left_text, left_frames, size, width, words, terms)
            if grown is None:
                continue
            left_text, left_frames = grown
        if not lines_fit(list(right_text), size, width):
            grown = wrap_three(right_text, right_frames, size, width, words, terms)
            if grown is None:
                continue
            right_text, right_frames = grown
        left.update(
            text=left_text,
            graphemeFrames=left_frames,
            endFrame=max(left_frames[-1], left_frames[0] + 1),
        )
        right.update(
            text=right_text,
            graphemeFrames=right_frames,
            startFrame=min(right_frames[0], int(str(right["endFrame"])) - 1),
        )
    return result


def split_costly_edges(
    titles: Sequence[dict[str, object]],
    style: dict[str, object],
    width: float,
    rate: int,
    terms: Sequence[str] = (),
) -> list[dict[str, object]]:
    """``titles`` with each page edge that reads badly and has a cheap alternative split there
    instead of moved. ``repair_page_breaks`` refuses a move that grows a page past its line count,
    so the same repair is paid for in one more page; the pair's spoken text is unchanged
    (measured 2026-12-07: 86 of 108 flagged edges had a cheap alternative and every move was
    refused by the width check)."""
    result: list[dict[str, object]] = []
    # ``words`` is the whole plan's vocabulary, as the pager and ``break_findings`` use it: a
    # title-local vocabulary made measured words look unknown and priced their breaks wrongly.
    words = "".join(unspaced(str(title["text"])) for title in titles)
    for title in titles:
        if result:
            left = result[-1]
            before, after = page_onsets(left), page_onsets(title)
            if before and after:
                marks = [mark for mark, _ in before + after]
                frames = [frame for _, frame in before + after]
                at = len(before)
                costs = break_costs(marks, words, terms)
                if (
                    costs[at] >= LEANING_COST
                    and after[0][1] - before[-1][1] <= PHRASE_PAUSE_SECONDS * rate
                ):
                    size = float(str(record(left.get("style", style))["fontSize"]))
                    pair: list[dict[str, object]] | None = None
                    for cut in sorted(
                        (k for k in range(1, len(marks)) if costs[k] < LEANING_COST),
                        key=lambda k: abs(k - at),
                    ):
                        head, rest = "".join(marks[:cut]), "".join(marks[cut:])
                        if lines_fit(list(head), size, width) and lines_fit(
                            list(rest), size, width
                        ):
                            pair = [
                                {
                                    **left,
                                    "text": head,
                                    "graphemeFrames": frames[:cut],
                                    "endFrame": max(frames[cut - 1] + 1, frames[0] + 1),
                                },
                                {
                                    **left,
                                    "text": rest,
                                    "graphemeFrames": frames[cut:],
                                    "startFrame": frames[cut],
                                    "endFrame": max(frames[-1] + 1, frames[cut] + 1),
                                },
                            ]
                            break
                    if pair:
                        result[-1:] = pair
                        continue
        result.append(title)
    return result


def take_front(
    text: str, frames: Sequence[int], count: int
) -> tuple[str, list[int], str, list[int]]:
    """``text`` cut after ``count`` spoken graphemes: the part kept, then the rest, with frames, and
    no newline left at either edge of the cut."""
    spoken = 0
    for index, mark in enumerate(text):
        if mark == "\n":
            continue
        if spoken == count:
            head, head_frames = text[:index].rstrip("\n"), list(frames[:index])
            rest = text[index:].lstrip("\n")
            return head, head_frames[: len(head)], rest, list(frames[len(frames) - len(rest) :])
        spoken += 1
    return text, list(frames), "", []


def _unnatural(titles: Sequence[dict[str, object]], rate: int, terms: Sequence[str]) -> int:
    """How many unnatural breaks these pages hold, by the audit's own predicate."""
    return len(break_findings({"titles": list(titles), "rate": rate}, terms))


def hole_segments(
    titles: Sequence[dict[str, object]],
    quiet: Sequence[tuple[float, float]],
    rate: int,
    terms: Sequence[str] = (),
) -> list[list[dict[str, object]]]:
    """``titles`` grouped into stretches no hole runs through: split inside a title at each hole
    and between two titles when the voice runs across the gap, so the pager re-pages each stretch
    as one run (user, 2026-12-16: ネ|タ帳 was split on a pause inside the word). A hole inside a
    word ("達|成!") is no split: the page must keep the word whole."""
    words = "".join(unspaced(str(title["text"])) for title in titles)
    parts: list[list[dict[str, object]]] = []
    for title in split_at_silences(titles, _hole_spans(titles, quiet, rate, words, terms), rate):
        if parts:
            before = page_onsets(parts[-1][-1])[-1][1]
            after = page_onsets(title)[0][1]
            joined = [mark for mark, _ in page_onsets(parts[-1][-1]) + page_onsets(title)]
            cost = break_costs(joined, words, terms)[len(joined) - len(page_onsets(title))]
            if not reads_across_hole(before / rate, after / rate, quiet) or cost >= LEANING_COST:
                parts[-1].append(title)
                continue
        parts.append([title])
    return parts


def natural_breaks(
    titles: list[dict[str, object]],
    style: dict[str, object],
    width: float,
    rate: int,
    quiet: Sequence[tuple[float, float]] = (),
    terms: Sequence[str] = (),
    pauses: Sequence[tuple[float, float]] = (),
    frames: int | None = None,
) -> list[dict[str, object]]:
    """``titles`` re-paged at natural breaks, with every page that reads across a silence split
    there and every page edge and line break moved to a natural one; the delivery's paging."""
    words = "".join(unspaced(str(title["text"])) for title in titles)
    holes = _hole_spans(titles, quiet, rate, words, terms) if quiet else []
    if holes:
        # A hole is a hard page break, so page each stretch on its own: one paging pass would merge
        # them back and re-space the onsets that the hole was measured from.
        paged = [
            page
            for part in hole_segments(titles, quiet, rate, terms)
            for page in natural_pages(
                part, style, width=width, rate=rate, terms=terms, quiet=quiet, pauses=pauses
            )
        ]
    else:
        paged = natural_pages(
            titles, style, width=width, rate=rate, terms=terms, quiet=quiet, pauses=pauses
        )
    split = split_at_silences(paged, quiet, rate) if quiet else paged
    sentences = split_costly_edges(
        split_at_sentences(split, rate, terms), style, width, rate, terms
    )
    edges = repair_page_breaks(sentences, style, width, rate, terms)
    repaired = repair_line_breaks(edges, style, width, terms)
    # A moved edge leaves its neighbour leaning, so repair again -- but only ever keep a round that
    # lowers the audit's own count, so the loop cannot drift a silence split back (measured).
    best = repaired
    best_count = _unnatural(best, rate, terms)
    for _ in range(REPAIR_PASSES):
        candidate = repair_line_breaks(
            repair_page_breaks(
                split_costly_edges(
                    split_at_sentences(best, rate, terms), style, width, rate, terms
                ),
                style,
                width,
                rate,
                terms,
            ),
            style,
            width,
            terms,
        )
        count = _unnatural(candidate, rate, terms)
        if count >= best_count:
            break
        best, best_count = candidate, count
    return held_page_ends(
        spaced_pages(
            span_pages(split_at_silences(best, quiet, rate) if quiet else best), limit=frames
        ),
        rate,
    )


def split_at_sentences(
    titles: list[dict[str, object]],
    rate: int,
    terms: Sequence[str] = (),
    minimum: int = MIN_SPLIT_GRAPHEMES,
) -> list[dict[str, object]]:
    """``titles`` with every page that reads across the end of a sentence split there, so no page
    holds a sentence end away from its edges."""
    words = "".join(unspaced(str(title["text"])) for title in titles)
    result: list[dict[str, object]] = []
    for title in titles:
        result += _sentence_parts(title, words, terms, rate, minimum)
    return result


def _sentence_parts(
    title: dict[str, object], words: str, terms: Sequence[str], rate: int, minimum: int
) -> list[dict[str, object]]:
    """``title`` split before each sentence end its words hold away from its edges."""
    onsets = page_onsets(title)
    marks = [mark for mark, _ in onsets]
    run = SpeechRun(
        titles=[title],
        marks=marks,
        frames=[frame for _, frame in onsets],
        source=[0] * len(marks),
        costs=break_costs(marks, words, terms),
        widths=[],
        starts=frozenset(),
        size=1.0,
        width=1.0,
        rate=rate,
    )
    if not sentence_ends_inside(run, 0, len(marks)):
        return [title]
    cuts = [
        point for point in range(minimum, len(marks) - minimum + 1) if ends_sentence(run, point)
    ]
    if not cuts:
        return [title]
    text = str(title["text"])
    frames = [int(str(frame)) for frame in caption_plan.rows_of(title["graphemeFrames"])]
    spots = [index for index, mark in enumerate(text) if mark != "\n"]
    start, end = int(str(title["startFrame"])), int(str(title["endFrame"]))
    parts: list[dict[str, object]] = []
    bounds = [0, *cuts, len(marks)]
    for number, (first, last) in enumerate(zip(bounds, bounds[1:], strict=False)):
        begin = spots[first]
        stop = spots[last] if last < len(spots) else len(text)
        shown, held = text[begin:stop], frames[begin:stop]
        while shown[:1] == "\n":  # one row at a time: ``strip`` would drop two characters and
            shown, held = shown[1:], held[1:]  # leave the onsets a row out of step (2026-12-08).
        while shown[-1:] == "\n":
            shown, held = shown[:-1], held[:-1]
        if not unspaced(shown) or not held:
            continue
        opens = start if number == 0 else int(onsets[first][1])
        # A page ends after its own last onset: two graphemes either side of a sentence end can
        # share one onset frame, and a span that stops on it would hold the onset out of range.
        closes = end if last >= len(marks) else max(int(onsets[last][1]), held[-1] + 1)
        if len(held) != caption_plan.graphemes(shown) or any(
            not opens <= int(str(frame)) < max(closes, opens + 1) for frame in held
        ):
            return [title]  # never write a page the plan validator would refuse
        parts.append(
            {
                **title,
                "text": shown,
                "graphemeFrames": held,
                "startFrame": opens,
                "endFrame": max(closes, opens + 1),
            }
        )
    if (
        len(parts) > 1
        and min(int(str(part["endFrame"])) - int(str(part["startFrame"])) for part in parts)
        < MIN_SENTENCE_PAGE_SECONDS * rate
    ):
        return [title]
    return parts or [title]


def span_pages(titles: Sequence[dict[str, object]]) -> list[dict[str, object]]:
    """``titles`` with every span widened to cover its own onsets and every page starting where the
    one before it ends, which the plan requires: moving a page edge or a line break moves graphemes,
    not their onsets."""
    result: list[dict[str, object]] = []
    previous_end = 0
    for title in titles:
        raw = caption_plan.rows_of(title["graphemeFrames"])
        frames = [int(str(frame)) for frame in raw]
        if not frames:
            continue
        start = max(int(str(title["startFrame"])), previous_end)
        end = max(int(str(title["endFrame"])), frames[-1] + 1, start + 1)
        held = [min(max(frame, start), end - 1) for frame in frames]
        rows: object = held
        if (
            isinstance(title["graphemeFrames"], list)
            and title["graphemeFrames"]
            and isinstance(title["graphemeFrames"][0], list)
        ):
            nested, at = [], 0
            for row in title["graphemeFrames"]:
                nested.append(held[at : at + len(row)])
                at += len(row)
            rows = nested
        result.append({**title, "graphemeFrames": rows, "startFrame": start, "endFrame": end})
        previous_end = end
    return result


def spaced_pages(
    titles: Sequence[dict[str, object]], *, limit: int | None = None
) -> list[dict[str, object]]:
    """``titles`` with every page's drawn graphemes on their own frames: a page whose span is too
    short for them takes the room from the gap before the next page, so no clamp leaves a run of
    graphemes on one frame (``crowded_findings``, measured 2026-12-16). ``limit`` keeps the last
    page inside the plan's frames (2026-12-25: a held final page ended at frames + 1)."""
    result = [{**title} for title in titles]
    for index, title in enumerate(result):
        frames = onset_frames(title)
        marks = list(str(title["text"]))
        drawn = [at for at, mark in enumerate(marks) if mark != "\n"]
        if not drawn or len(frames) != len(marks):
            continue
        need = len(drawn)
        begin = int(str(title["startFrame"]))
        after = int(str(result[index + 1]["startFrame"])) if index + 1 < len(result) else None
        room = after - begin if after is not None else None
        if room is not None and room < need:
            continue  # the next page is too close: the onsets keep their frames
        end = max(int(str(title["endFrame"])), begin + need)
        if after is not None:
            end = min(end, after)
        if limit is not None and limit > begin:
            end = min(end, limit)
        held = [min(max(frame, begin), end - 1) for frame in (frames[at] for at in drawn)]
        spread = caption_plan.distinct(held, end)
        for at in range(len(spread) - 2, -1, -1):
            spread[at] = min(spread[at], spread[at + 1] - 1)
        if len(set(spread)) < need or spread[0] < begin:
            if need < 2 or end - 1 <= begin:
                continue
            spread = [begin + round(at * (end - 1 - begin) / (need - 1)) for at in range(need)]
        placed = dict(zip(drawn, spread, strict=True))
        new = [placed.get(at, frame) for at, frame in enumerate(frames)]
        for at, mark in enumerate(marks):
            if mark == "\n":
                new[at] = (
                    placed[drawn[0]]
                    if at < drawn[0]
                    else max((placed[d] for d in drawn if d < at), default=begin)
                )
        title["endFrame"] = end
        title["graphemeFrames"] = new
    return result


def natural_pages(
    titles: list[dict[str, object]],
    style: dict[str, object],
    *,
    width: float,
    rate: int,
    terms: Sequence[str] = (),
    lines: int = MAX_LINES,
    quiet: Sequence[tuple[float, float]] = (),
    pauses: Sequence[tuple[float, float]] = (),
) -> list[dict[str, object]]:
    """The titles paged and wrapped anew, speech run by speech run, at natural breaks into at most
    ``lines`` lines; a page that nothing can wrap keeps the titles it had. A measured silence
    in ``quiet`` always ends a page."""
    words = "".join(unspaced(str(title["text"])) for title in titles)
    result: list[dict[str, object]] = []
    for titles_run in speech_runs(titles, rate):
        size = float(str(record(titles_run[0].get("style", style))["fontSize"]))
        run = speech_run(
            titles_run,
            words,
            terms,
            size=size,
            width=width,
            rate=rate,
            lines=lines,
            quiet=quiet,
            pauses=pauses,
        )
        spans = [
            span
            for span in page_spans(run)
            if shown_edges(run, *span)[0] < shown_edges(run, *span)[1]
        ]
        if not spans:
            # The forced sentence breaks can leave a stretch no page fits between them; it keeps
            # its titles rather than vanishing from the plan (replay-7716863285009632052).
            result += titles_run
            continue
        for span in spans:
            start, end = shown_edges(run, *span)
            points = wrap_points(run, start, end)
            if points is None:
                # A page nothing can wrap keeps the titles it had, but only when they cover exactly
                # this page: reusing titles that start or end outside it made them overlap the pages
                # paged around them (replay-7716546155349953332, 18:46).
                kept = titles_run[run.source[start] : run.source[end - 1] + 1]
                stop = (
                    run.frames[end]
                    if end < len(run.marks)
                    else int(str(titles_run[-1]["endFrame"]))
                )
                if (
                    int(str(kept[0]["startFrame"])) == run.frames[start]
                    and int(str(kept[-1]["endFrame"])) == stop
                ):
                    result += kept
                else:
                    result.append(shown_page(run, span, ()))
            else:
                result.append(shown_page(run, span, points))
    return closed_holes(pin_silences(result, quiet, rate), quiet, rate) if quiet else result


def held_page_ends(titles: Sequence[dict[str, object]], rate: int) -> list[dict[str, object]]:
    """Pages held to their reading time from their last measured onset (``held_end``), bounded by
    the next page. A short page is held into the gap before the next voice ('待って' 0.23 s before
    0.63 s of silence became 0.8 s), and a stale end left by an earlier onset fit is trimmed to
    what speech needs (measured 2026-12-23: pages ended up to 1.9 s after speech)."""
    result: list[dict[str, object]] = []
    for index, title in enumerate(titles):
        if index + 1 == len(titles):
            result.append(title)
            continue
        start = int(str(title["startFrame"]))
        end = int(str(title["endFrame"]))
        following = int(str(titles[index + 1]["startFrame"]))
        onsets = onset_frames(title)
        speech = max(start + 1, min(end, max(onsets, default=end) + 1))
        held = caption_display_hold.held_end(
            str(title["text"]),
            Fraction(start, rate),
            Fraction(speech, rate),
            following=Fraction(following, rate),
            rate=rate,
        )
        wanted = max(speech, int(held * rate))
        result.append({**title, "endFrame": wanted} if wanted != end else title)
    return result


def break_findings(
    plan: dict[str, object], terms: Sequence[str] = (), voice: VoiceMap | None = None
) -> list[tuple[int, str, str]]:
    """Each unnatural break in a plan, as (frame, kind, where it falls): a line or page break before
    a word leaning on the last or inside a word, and a stray line of a grapheme or two (or one or
    two morae). With ``voice``, a break at a measured breath is natural, and a break with no
    measured pause and a leaning word stays a finding."""
    titles = caption_plan.rows(plan["titles"], "titles")
    rate = caption_plan.integer(plan["rate"], "rate")
    words = "".join(unspaced(str(title["text"])) for title in titles)
    found: list[tuple[int, str, str]] = []
    for title in titles:
        lines = str(title["text"]).split("\n")
        start = int(str(title["startFrame"]))
        if len(lines) > 1:
            marks = [mark for mark, _ in page_onsets(title)]
            # ``words`` is the whole plan's vocabulary, as the pager used it: a title-local
            # vocabulary made measured words look unknown and reported false word-internal breaks.
            cost = break_costs(marks, words, terms)[len(graphemes(lines[0]))]
            if cost >= LEANING_COST:
                found.append(
                    (start, "inside word" if inside_word(cost) else "line", "/".join(lines))
                )
            if (
                min(len(graphemes(line)) for line in lines) <= STRAY_GRAPHEMES
                or min(caption_display_hold.beats(line) for line in lines) <= STRAY_MORAE
            ):
                found.append((start, "stray line", "/".join(lines)))
    for left, right in zip(titles, titles[1:], strict=False):
        before, after = page_onsets(left), page_onsets(right)
        marks = [mark for mark, _ in before + after]
        # A trailing comma the plan no longer shows is still the clause boundary the speaker
        # voiced (``caption_plan.without_full_stops`` keeps it as droppedMark): reading the break
        # without it turned 15 natural page breaks into word splits (measured 2026-12-16).
        dropped = str(left.get("droppedMark", ""))
        if dropped:
            marks.insert(len(before), dropped)
        cost = break_costs(marks, words, terms)[len(before) + (1 if dropped else 0)]
        breath = voice is not None and paused_between(
            (*voice.gaps, *voice.quiet), before[-1][1], after[0][1], rate
        )
        if (
            after[0][1] - before[-1][1] <= PHRASE_PAUSE_SECONDS * rate
            and cost >= LEANING_COST
            and not (breath and cost < WORD_COST)
        ):
            shown = (
                f"{unspaced(str(left['text']))[-CONTEXT:]}|{unspaced(str(right['text']))[:CONTEXT]}"
            )
            found.append(
                (
                    int(str(right["startFrame"])),
                    "inside word" if inside_word(cost) else "page",
                    shown,
                )
            )
    return sorted(found + sentence_findings(titles, words, terms, rate))


def sentence_findings(
    titles: Sequence[dict[str, object]], words: str, terms: Sequence[str], rate: int
) -> list[tuple[int, str, str]]:
    """Pages holding a sentence end, or a word said twice in a row ("髪髪", "たいんたい")."""
    found: list[tuple[int, str, str]] = []
    for title in titles:
        marks = [mark for mark, _ in page_onsets(title)]
        frames = [frame for _, frame in page_onsets(title)]
        start = int(str(title["startFrame"]))
        shown = "/".join(str(title["text"]).split("\n"))
        run = SpeechRun(
            titles=[title],
            marks=marks,
            frames=frames,
            source=[0] * len(marks),
            costs=break_costs(marks, words, terms),
            widths=[],
            starts=frozenset(),
            size=1.0,
            width=1.0,
            rate=rate,
        )
        if sentence_ends_inside(run, 0, len(marks)):
            found.append((start, "sentence inside", shown))
        if said_twice("".join(marks), frames):
            found.append((start, "repeat", shown))
    return found


def said_twice(text: str, frames: Sequence[int] | None = None) -> bool:
    """Whether a word follows itself ("髪髪", not the 日 and 日曜 of "20日日曜") or kana slip. With
    ``frames``, the page's onsets, a slip only counts with no time of its own: a word the speaker
    said twice ("これもこれも") has a saying of its own, one the video never said apart does not."""
    shown = [index for index, mark in enumerate(text) if mark.strip()]
    flat = "".join(text[index] for index in shown)
    previous = ""
    for item in caption_linguistics._tokenizer().tokenize(flat):
        word = item.surface()
        if word == previous and HAN.search(word):
            return True
        previous = word
    # A beat repeats the whole match ("ゆるりゆるり"), so it is recognised over the flat text and
    # not over the kana slip's own span, which starts inside it.
    beats = [match.span() for match in REPEATED_BEATS.finditer(flat)]
    for match in KANA_SLIP.finditer(flat):
        first = match.start(1)
        second = first + len(match.group(1)) + 1
        if any(begin <= match.start() < stop for begin, stop in beats):
            continue
        if frames is None or frames[shown[second]] == frames[shown[first]]:
            return True
    return False


def kept_graphemes(shown: Sequence[str]) -> list[int]:
    """Which of ``shown`` stay when a noun in kanji said again at once is said once."""
    inked = [index for index, mark in enumerate(shown) if mark.strip()]
    if any(len(shown[index]) != 1 for index in inked):
        return list(range(len(shown)))  # shortcut: a multi-character grapheme keeps its page as is
    flat = "".join(shown[index] for index in inked)
    dropped: set[int] = set()
    position, previous = 0, ""
    for item in caption_linguistics._tokenizer().tokenize(flat):
        word, noun = item.surface(), item.feature().split(",")[0] == "名詞"
        if noun and word == previous and HAN.search(word) and word not in DOUBLED_ON_PURPOSE:
            dropped.update(inked[position : position + len(word)])
        previous = word
        position += len(word)
    return [index for index in range(len(shown)) if index not in dropped]


def said_once(title: dict[str, object], size: float) -> dict[str, object]:
    """``title`` with each noun said twice at once shown once, on the first saying's onsets; a line
    left empty goes, and the page's last line stays where it was."""
    shown = graphemes(str(title["text"]))
    kept = kept_graphemes(shown)
    if len(kept) == len(shown):
        return title
    frames = onset_frames(title)
    pairs = [(shown[index], frames[index]) for index in kept]
    while pairs and pairs[-1][0] == "\n":
        pairs.pop()
    while pairs and pairs[0][0] == "\n":
        pairs.pop(0)
    text = "".join(mark for mark, _ in pairs)
    lost = str(title["text"]).count("\n") - text.count("\n")
    return {
        **title,
        "text": text,
        "graphemeFrames": [frame for _, frame in pairs],
        "y": float(str(title["y"])) + lost * EM_ADVANCE * size,
    }


def silence_findings(
    plan: dict[str, object], silences: Sequence[tuple[float, float]]
) -> list[tuple[int, str, str]]:
    """Pages that read across a measured silence: the page must end when the voice stops, and the
    next start on the voice after it."""
    rate = caption_plan.integer(plan["rate"], "rate")
    found: list[tuple[int, str, str]] = []
    for title in caption_plan.rows(plan["titles"], "titles"):
        onsets = [(mark, frame) for mark, frame in page_onsets(title) if spoken(mark)]
        if not onsets:
            continue
        first, last = onsets[0][1] / rate, onsets[-1][1] / rate
        for start, stop in silences:
            if stop - start < SILENCE_BREAK_SECONDS or not (first <= start and stop <= last):
                continue
            before = next((mark for mark, at in reversed(onsets) if at / rate <= start), "")
            after = next((mark for mark, at in onsets if at / rate >= stop), "")
            found.append(
                (
                    int(str(title["startFrame"])),
                    "silence inside",
                    f"{stop - start:.2f}s {before}|{after} {unspaced(str(title['text']))}",
                )
            )
            break
    return found


def trailing_silence_findings(
    plan: dict[str, object], silences: Sequence[tuple[float, float]]
) -> list[tuple[int, str, str]]:
    """Pages still displayed after their last spoken grapheme into a measured silence."""
    rate = caption_plan.integer(plan["rate"], "rate")
    found: list[tuple[int, str, str]] = []
    for title in caption_plan.rows(plan["titles"], "titles"):
        onsets = [int(str(frame)) for mark, frame in page_onsets(title) if spoken(mark)]
        if not onsets:
            continue
        last, end = max(onsets), int(str(title["endFrame"]))
        if end <= last + 1:
            continue
        for start, stop in silences:
            if last < start * rate < end:
                found.append(
                    (
                        int(str(title["startFrame"])),
                        "silence after speech",
                        f"{stop - start:.2f}s {unspaced(str(title['text']))}",
                    )
                )
                break
    return found


def crowded_findings(plan: dict[str, object]) -> list[tuple[int, str, str]]:
    """Pages that show a run of graphemes at one time: they cannot be read in sequence, so the
    word lands whole on a time that belongs to one of its characters (5/47 "ハンモックが").

    A page whose own spacing is under a frame has no room for distinct onsets, so its runs are
    frame quantization rather than a layout choice, and only a page that could have placed each
    grapheme on its own frame is judged."""
    found: list[tuple[int, str, str]] = []
    for title in caption_plan.rows(plan["titles"], "titles"):
        onsets = [(mark, frame) for mark, frame in page_onsets(title) if spoken(mark)]
        if len(onsets) < 2 or onsets[-1][1] - onsets[0][1] < len(onsets) - 1:
            continue
        runs: list[list[tuple[str, int]]] = []
        for item in onsets:
            if runs and runs[-1][-1][1] == item[1]:
                runs[-1].append(item)
            else:
                runs.append([item])
        crowded = next((run for run in runs if len(run) > 1), None)
        if crowded is not None:
            found.append(
                (
                    crowded[0][1],
                    "same time",
                    f"{len(crowded)} at once {''.join(mark for mark, _ in crowded)}",
                )
            )
    return found


def silence_share(start: float, stop: float, silences: Sequence[tuple[float, float]]) -> float:
    """How much of [start, stop) the measured silences cover."""
    if stop <= start:
        return 1.0
    covered = sum(max(0.0, min(stop, end) - max(start, begin)) for begin, end in silences)
    return covered / (stop - start)


def reads_across_hole(before: float, after: float, quiet: Sequence[tuple[float, float]]) -> bool:
    """True when a page must not read from ``before`` to ``after``: the voice goes on across a gap
    longer than a phrase, so the grapheme after it would be held back by the page."""
    return (
        after - before > SILENCE_BREAK_SECONDS
        and silence_share(before, after, quiet) < HOLE_SILENCE_SHARE
    )


def _hole_spans(
    titles: Sequence[dict[str, object]],
    quiet: Sequence[tuple[float, float]],
    rate: int,
    words: str = "",
    terms: Sequence[str] = (),
) -> list[tuple[float, float]]:
    """The gaps a page reads across with the voice going on, which it must be split at too; a gap
    inside a word is not one: the page must keep the word whole."""
    spans: list[tuple[float, float]] = []
    for title in titles:
        onsets = page_onsets(title)
        marks = [mark for mark, _ in onsets]
        costs = break_costs(marks, words or unspaced(str(title["text"])), terms)
        for index, ((_, at), (_, later)) in enumerate(zip(onsets, onsets[1:], strict=False), 1):
            if costs[index] >= LEANING_COST:
                continue
            if reads_across_hole(at / rate, later / rate, quiet):
                spans.append((at / rate, later / rate))
    return spans


def sparse_findings(
    plan: dict[str, object],
    silences: Sequence[tuple[float, float]],
    *,
    tokens: Sequence[Mapping[str, object]] | None = None,
) -> list[tuple[int, str, str]]:
    """Pages with a hole between two drawn graphemes while the voice goes on: the rest of the page
    is pushed late, so a word shows after it was said (6/07 "寝れる"). Only the delivered audio
    explains a hole, by being silent across it; a measured word gap covers most of the timeline
    and would excuse whichever hole a word boundary falls on (measured 2026-12-10: 9564 gaps
    excuse 98 of 157 holes, while 45 are a real silence). Every drawn grapheme counts, not only
    the spoken ones: a mark such as ー or 、 shown in the hole keeps the page moving (measured
    2026-12-10: 16 of 79 holes were such a mark)."""
    rate = caption_plan.integer(plan["rate"], "rate")
    reference = (
        timed_to_onsets(
            caption_plan.rows(plan["titles"], "titles"),
            tokens,
            rate=rate,
            frames=caption_plan.integer(plan["frames"], "frames"),
        )
        if tokens is not None
        else None
    )
    slack = round(ONSET_SLACK_SECONDS * rate)
    found: list[tuple[int, str, str]] = []
    for index, title in enumerate(caption_plan.rows(plan["titles"], "titles")):
        text = str(title["text"])
        frames = [int(str(frame)) for frame in caption_plan.rows_of(title["graphemeFrames"])]
        onsets = [
            (mark, frame, at)
            for at, (mark, frame) in enumerate(zip(graphemes(text), frames, strict=True))
            if mark != "\n"
        ]
        expected = (
            [int(str(frame)) for frame in caption_plan.rows_of(reference[index]["graphemeFrames"])]
            if reference is not None
            else None
        )
        for (before, at, _), (after, later, position) in zip(onsets, onsets[1:], strict=False):
            gap = (later - at) / rate
            if not reads_across_hole(at / rate, later / rate, silences):
                continue
            if expected is not None and abs(expected[position] - later) <= slack:
                continue
            found.append((at, "voice skipped", f"{gap:.2f}s {before}|{after} {unspaced(text)}"))
            break
    return found


def on_measured_voice(
    title: dict[str, object],
    heard: Sequence[str],
    times: Sequence[int],
    places: Mapping[str, Sequence[int]],
    slack: int,
) -> bool:
    """Whether the page's own graphemes sit on a run of measured onsets: a phrase said twice may
    be paged on either saying, so moving it to the other is no correction."""
    shown = [
        (mark, frame)
        for mark, frame in zip(graphemes(str(title["text"])), onset_frames(title), strict=True)
        if mark != "\n"
    ]
    if not shown:
        return False
    first, start = shown[0]
    for at in places.get(first, ()):
        if abs(times[at] - start) > slack:
            continue
        cursor = at
        for mark, frame in shown:
            while cursor < len(heard) and heard[cursor] != mark:
                cursor += 1
            if cursor >= len(heard) or abs(times[cursor] - frame) > slack:
                break
            cursor += 1
        else:
            return True
    return False


def onset_findings(
    plan: dict[str, object], onsets: Path, voice: VoiceMap | None = None
) -> list[tuple[int, str, str]]:
    """Pages whose graphemes are off the measured voice onsets: the pager's old clock or a
    re-spacing that moved a word away from when it was said."""
    rate = caption_plan.integer(plan["rate"], "rate")
    moved = plan_on_onsets(plan, onsets)
    if voice is not None:
        moved = {
            **moved,
            "titles": voice_aligned(caption_plan.rows(moved["titles"], "titles"), voice, rate),
        }
    document = record(json.loads(onsets.read_text(encoding="utf-8")))
    listed = document.get("tokens")
    if not isinstance(listed, list) or not listed:
        raise ReplayError(f"{onsets} has no speech tokens")
    tokens = [record(token) for token in listed]
    heard = [str(token["text"]) for token in tokens]
    times = [round(float(str(token["start"])) * rate) for token in tokens]
    places: dict[str, list[int]] = {}
    for at, mark in enumerate(heard):
        places.setdefault(mark, []).append(at)
    slack = round(ONSET_SLACK_SECONDS * rate)
    found: list[tuple[int, str, str]] = []
    for title, measured in zip(
        caption_plan.rows(plan["titles"], "titles"),
        caption_plan.rows(moved["titles"], "titles"),
        strict=True,
    ):
        own = onset_frames(title)
        expected = onset_frames(measured)
        wrong = own[0] - expected[0]
        if wrong > slack and not on_measured_voice(title, heard, times, places, slack):
            found.append(
                (
                    int(str(title["startFrame"])),
                    "off onset",
                    f"{wrong / rate:.2f}s {unspaced(str(title['text']))}",
                )  # fmt: skip
            )
    return found


def voiceless_findings(
    plan: dict[str, object], silences: Sequence[tuple[float, float]]
) -> list[tuple[int, str, str]]:
    """Titles whose every grapheme starts in a silence of the movie: they caption no voice."""
    rate = caption_plan.integer(plan["rate"], "rate")
    found: list[tuple[int, str, str]] = []
    for title in caption_plan.rows(plan["titles"], "titles"):
        onsets = [frame / rate for _, frame in page_onsets(title)]
        if onsets and all(
            any(start <= onset <= end for start, end in silences) for onset in onsets
        ):
            found.append((int(str(title["startFrame"])), "no voice", unspaced(str(title["text"]))))
    return found


def without_marks(text: str) -> str:
    """``text`` without the page punctuation: a mark is not spoken, so it is no word."""
    return "".join(
        character for character in text if character not in caption_timing.TERMINAL_MARKS
    )


def restated_spoken(plan: dict[str, object], spoken: str) -> str:
    """``spoken`` with each recorded restatement standing in for the words it corrected.

    ``caption_plan.restated`` is the user's ground truth for a page the pipeline misheard, so the
    transcription it deliberately disagrees with cannot also be the authority for that page: it is
    compared after the same correction. A restatement whose misheard words are no longer in
    ``spoken`` is left alone, because that transcription no longer says them.
    """
    text = spoken
    cursor = 0
    for item in caption_plan.rows(plan.get(caption_plan.RESTATEMENTS_KEY, []), "restatements"):
        misheard = unspaced(without_marks(str(item["asr"])))
        heard = unspaced(without_marks(str(item["text"])))
        found = text.find(misheard, cursor) if misheard else -1
        if found < 0:
            continue
        text = text[:found] + heard + text[found + len(misheard) :]
        cursor = found + len(heard)
    return text


def words_failure(plan: dict[str, object], spoken: str) -> str | None:
    """Why an upgraded plan does not show the spoken words in order, or None.

    A page carries no mark at its end (revision 38), while the placed cues it is checked against
    still end theirs where the older paging broke the page: the same mark is inside a page on one
    side and at a page edge on the other. Punctuation is not spoken, so both sides drop it and
    only the words have to line up (replay-7717976416331090694). A page the user restated is
    checked against their words, not against the transcription they corrected.
    """
    titles: list[dict[str, object]] = []
    for title in caption_plan.rows(plan["titles"], "titles"):
        raw = str(title["text"])
        stripped = without_marks(raw)
        # A title made solely of punctuation marks carries no spoken words once both sides drop
        # marks, so omit it instead of asking carried_counts to match an empty string.
        if unspaced(raw) and not unspaced(stripped):
            continue
        titles.append({**title, "text": stripped})
    try:
        carried_counts(titles, restated_spoken(plan, unspaced(without_marks(spoken))))
    except ReplayError as error:
        return str(error)
    return None


def corrected(plan: dict[str, object], corrections: Sequence[tuple[str, str]]) -> dict[str, object]:
    """``plan`` with each explicit correction made; one that matches no title is refused. Each
    changed page is recorded as a restatement so the words gate checks the user's words."""
    titles = caption_plan.rows(plan["titles"], "titles")
    restatements = list(
        caption_plan.rows(plan.get(caption_plan.RESTATEMENTS_KEY, []), "restatements")
    )
    for wrong, right in corrections:
        if len(graphemes(wrong)) != len(graphemes(right)) or "\n" in wrong + right:
            raise ReplayError(f"{wrong!r} and {right!r} must have equal graphemes on one line")
        if not any(wrong in str(title["text"]) for title in titles):
            raise ReplayError(f"No caption shows {wrong!r}")
        updated: list[dict[str, object]] = []
        for title in titles:
            text = str(title["text"])
            if wrong in text:
                fixed = text.replace(wrong, right)
                restatements.append(
                    {
                        "asr": text,
                        "text": fixed,
                        "startFrame": caption_plan.integer(title["startFrame"], "startFrame"),
                    }
                )
                updated.append({**title, "text": fixed})
            else:
                updated.append(title)
        titles = updated
    result: dict[str, object] = {**plan, "titles": titles}
    if restatements:
        result[caption_plan.RESTATEMENTS_KEY] = restatements
    return result


SPACED_REVISION = 39  # a page ends on no mark and shows its graphemes in sequence


def upgraded(
    plan: dict[str, object],
    spoken: str,
    corrections: Sequence[tuple[str, str]] = (),
    silences: Sequence[tuple[float, float]] = (),
    terms: Sequence[str] = (),
    voice: VoiceMap | None = None,
    *,
    onsets: Path | None = None,
) -> tuple[dict[str, object], list[tuple[str, str]]]:
    """The validated plan at the current revision and the page pairs joined on the way;
    ``spoken`` is every caption's words in order, without carried ones, ``silences`` the
    delivered audio's, and ``terms`` the words of the glossary no page break may split."""
    pairs: list[tuple[str, str]] = []
    result = plan
    drawn = plan["version"] == caption_plan.VERSION and plan["burned"] is False
    rate = caption_plan.integer(plan["rate"], "rate")
    if drawn and revision(plan) < 1:
        titles = strip_carried(
            caption_plan.rows(result["titles"], "titles"), unspaced(spoken), record(plan["style"])
        )
        titles, pairs = join_split_words(titles, rate)
        result = {**result, "titles": titles}
    if drawn and revision(plan) < 2:
        titles = caption_plan.rows(result["titles"], "titles")
        result = {**result, "titles": [within_voice(title, silences, rate) for title in titles]}
    result = corrected(result, corrections)
    if drawn and revision(plan) < REPAGED_REVISION:
        margins = caption_plan.integer(plan.get("safeLeft", 0), "safeLeft") + caption_plan.integer(
            plan.get("safeRight", 0), "safeRight"
        )
        width = float(caption_plan.integer(plan["width"], "width") - margins)
        titles = caption_plan.rows(result["titles"], "titles")
        if voice is not None:
            paging_silences = voice_silences(voice)
            titles = [within_voice(title, paging_silences, rate) for title in titles]
        titles = natural_breaks(
            titles,
            record(plan["style"]),
            width,
            rate,
            voice_silences(voice) if voice is not None else silences,
            terms,
            pauses=voice.gaps if voice is not None else (),
            frames=int(str(plan["frames"])),
        )
        result = {**result, "titles": titles}
    # The repairs below are idempotent properties of the plan, so they run on every drawn plan:
    # gating them on the input's revision left a plan stamped by a probe (revision 40) with 121
    # trailing commas, 25 overflows and 78 crammed pages, and a re-upgrade skipped them.
    if drawn:
        size = float(str(record(plan["style"])["fontSize"]))
        titles = [
            said_once(
                title,
                float(str(record(title["style"])["fontSize"])) if title.get("style") else size,
            )
            for title in caption_plan.rows(result["titles"], "titles")
        ]
        result = {**result, "titles": titles}
        # A page carries no mark as its last shown character, and a page with room reveals its
        # graphemes in sequence instead of dropping a line in one instant (user, 2026-12-11).
        # This runs before the voice alignment: dropping a leading mark or respacing a page moves
        # its first grapheme, and aligning first left 18 pages off their voice (2026-12-16).
        result = caption_plan.respace_crammed(caption_plan.without_full_stops(result))
        if onsets is not None:
            result = plan_on_onsets(result, onsets, voice)
        titles = caption_plan.rows(result["titles"], "titles")
        titles = spaced_pages(titles, limit=int(str(plan["frames"])))
        if silences:
            titles = split_at_silences(titles, silences, rate)
        result = {**result, "titles": titles}
    if drawn and voice is not None:
        titles = voice_aligned(caption_plan.rows(result["titles"], "titles"), voice, rate)
        result = {**result, "titles": titles}
    if drawn:
        # A page never reads across a silence, so a word the speaker paused inside is split by the
        # run boundary rather than by the pager; joining it back is the same repair revision 1 made.
        titles = caption_plan.rows(result["titles"], "titles")
        titles, joined = join_split_words(titles, rate)
        if joined:
            result, pairs = {**result, "titles": titles}, [*pairs, *joined]
        titles = caption_plan.rows(result["titles"], "titles")
        words = "".join(unspaced(str(title["text"])) for title in titles)
        margins = caption_plan.integer(plan.get("safeLeft", 0), "safeLeft") + caption_plan.integer(
            plan.get("safeRight", 0), "safeRight"
        )
        width = float(caption_plan.integer(plan["width"], "width") - margins)
        titles, merged = join_word_pages(
            titles, words, terms, rate, width=width, style=record(plan["style"])
        )
        if merged:
            result, pairs = {**result, "titles": titles}, [*pairs, *merged]
        titles = caption_plan.rows(result["titles"], "titles")
        if silences:
            titles = split_at_silences(titles, silences, rate)
        titles = spaced_pages(titles, limit=int(str(plan["frames"])))
        if voice is not None:
            titles = voice_aligned(titles, voice, rate)
        result = {**result, "titles": titles}
        # A page whose reveal holds one grapheme while the rest wait reads as a stall, and
        # spreading the words between its measured ends can crowd them: stop the stall, then
        # keep every grapheme on its own frame again (user, 2026-12-22).
        result = caption_plan.respace_crammed(caption_plan.respace_stalled(result))
    return (
        caption_plan.bracket_onsets(
            caption_plan.validate({**result, caption_plan.REVISION_KEY: caption_plan.REVISION})
        ),
        pairs,
    )


def srt_cues(text: str) -> list[tuple[str, str]]:
    """The SRT's cues as (time line, text)."""
    return [(match[2], match[3]) for match in SRT_CUE.finditer(text.replace("\r\n", "\n"))]


def srt_text(cues: Sequence[tuple[str, str]]) -> str:
    return "".join(
        f"{index}\n{times}\n{without_blank_rows(text)}\n\n"
        for index, (times, text) in enumerate(cues, start=1)
    )


def without_blank_rows(text: str) -> str:
    """``text`` with no empty line in it: an SRT ends a block at a blank line, so one inside a cue
    splits it into an index-less block and the reader rejects the whole file (measured 2026-12-11:
    'こぽこファームに\\n\\nひとりで' cost a recording its catalog entry, and `summarize` failed
    with "No matching loaded videos")."""
    return "\n".join(line for line in text.split("\n") if line.strip())


def upgraded_srt(
    cues: list[tuple[str, str]],
    pairs: Sequence[tuple[str, str]],
    corrections: Sequence[tuple[str, str]],
) -> list[tuple[str, str]]:
    """The cues with the plan's joined pages joined where a cue is one's whole right side, then
    corrected."""
    # shortcut: a page spanning several cues stays split in the SRT, join by words if one is seen.
    pending, result = list(pairs), list[tuple[str, str]]()
    for times, text in cues:
        pair = next(
            (
                item
                for item in pending
                if result
                and unspaced(result[-1][1]).endswith(unspaced(item[0]))
                and unspaced(text) == unspaced(item[1])
            ),
            None,
        )
        if pair is None:
            result.append((times, text))
            continue
        pending.remove(pair)
        start = result[-1][0].split(" --> ")[0]
        result[-1] = (f"{start} --> {times.split(' --> ')[1]}", result[-1][1] + text)
    for wrong, right in corrections:
        result = [(times, text.replace(wrong, right)) for times, text in result]
    return result


def cue_seconds(stamp: str) -> float:
    hours, minutes, seconds = stamp.strip().replace(",", ".").split(":")
    return int(hours) * 3600 + int(minutes) * 60 + float(seconds)


def cue_said_once(text: str) -> str:
    shown = graphemes(text)
    return "".join(shown[index] for index in kept_graphemes(shown))


def cues_on_voice(
    cues: Sequence[tuple[str, str]], titles: Sequence[dict[str, object]], rate: int
) -> list[tuple[str, str]]:
    """The cues starting where the page saying their first words starts its voice."""
    result = list(cues)
    onsets = sorted((onset_frames(title)[0], unspaced(str(title["text"]))) for title in titles)
    for index, (times, text) in enumerate(cues):
        begin, end = (cue_seconds(part) for part in times.split(" --> "))
        words = unspaced(text)
        near = [
            frame
            for frame, shown in onsets
            if abs(frame / rate - begin) <= LONGEST_CUE_SHIFT_SECONDS
            and (shown.startswith(words) or words.startswith(shown))
        ]
        if not near or min(near, key=lambda f: abs(f / rate - begin)) / rate >= end:
            continue
        frame = min(near, key=lambda f: abs(f / rate - begin))
        result[index] = (f"{srt_stamp(frame, rate)} --> {times.split(' --> ')[1]}", text)
        if index == 0:
            continue
        opening, _, closing = result[index - 1][0].partition(" --> ")
        # Pulling the previous end before its own start makes the SRT unreadable, so the
        # whole movie drops out of the library.
        if cue_seconds(closing) <= frame / rate or cue_seconds(opening) > frame / rate:
            continue
        result[index - 1] = (f"{opening} --> {srt_stamp(frame, rate)}", result[index - 1][1])
    return result


def replace(path: Path, data: str) -> None:
    """Replace ``path`` atomically; the user keeps no backups of old captions."""
    fresh = path.with_name(f".{path.name}.new")
    fresh.write_text(data, encoding="utf-8")
    fresh.chmod(0o600)
    fresh.replace(path)


def glossary_terms(files: Sequence[str]) -> tuple[str, ...]:
    """The words of the glossary ``files`` that are one word on screen."""
    return asr_glossary.load([Path(file) for file in files]).guarded() if files else ()


def upgrade(
    path: Path,
    corrections: Sequence[tuple[str, str]] = (),
    *,
    dry_run: bool = False,
    terms: Sequence[str] = (),
    onsets: Path | None = None,
) -> str:
    """Upgrade one plan and the SRT beside it; a plan the SRT does not confirm is refused."""
    plan = caption_plan.validate(json.loads(path.read_text(encoding="utf-8")))
    old = revision(plan)
    srt = path.with_name(path.name.removesuffix(caption_plan.SUFFIX) + ".srt")
    cues = srt_cues(srt.read_text(encoding="utf-8")) if srt.is_file() else None
    drawn = plan["version"] == caption_plan.VERSION and plan["burned"] is False
    if cues is None and old < 1 and drawn:
        raise ReplayError(f"{path}: no SRT beside it tells the spoken words")
    movie = path.with_name(str(plan["movie"]))
    # Revision 33's upgrade read no movie, so a plan it stamped is repaged and aligned now.
    if old < REPAGED_REVISION and drawn and not movie.is_file():
        raise ReplayError(f"{path}: no movie beside it tells the silences")
    silences = silent_spans("ffmpeg", movie) if old < 2 and drawn else []
    voice = voice_map("ffmpeg", movie) if drawn and movie.is_file() else None
    new, pairs = upgraded(
        plan,
        "".join(text for _, text in cues or ()),
        corrections,
        silences,
        terms,
        voice,
        onsets=onsets,
    )
    if not corrections and new == plan:
        return f"{path}: already revision {old}"
    cues = None if cues is None else upgraded_srt(cues, pairs, corrections)
    before, after = (
        len(caption_plan.rows(plan["titles"], "titles")),
        len(caption_plan.rows(new["titles"], "titles")),
    )
    note = " (dry run)" if dry_run else ""
    rate = caption_plan.integer(plan["rate"], "rate")
    timed = (
        cues_on_voice(
            [(times, cue_said_once(text)) for times, text in cues],
            caption_plan.rows(new["titles"], "titles"),
            rate,
        )
        if cues is not None and voice is not None
        else cues
    )
    if not dry_run:
        if timed is not None and (pairs or corrections or timed != cues):
            cues = timed
            replace(srt, srt_text(cues))
            # A saved summary is bound to the SRT's text, so the Mac Viewer stops using it.
            note = ", SRT changed: regenerate its summary"
        data = json.dumps(new, ensure_ascii=False, indent=1, allow_nan=False) + "\n"
        replace(path, data)
    return (
        f"{path}: revision {old} to {caption_plan.REVISION}, {before} to {after} titles, "
        f"{len(pairs)} joined{note}"
    )


def plans(roots: Sequence[Path]) -> Iterator[Path]:
    for root in roots:
        yield from sorted(root.rglob(f"*{caption_plan.SUFFIX}"))


def scan(roots: Sequence[Path], out: Callable[[str], object] = print) -> int:
    """List the plans under ``roots`` older than the current revision; returns how many."""
    stale = 0
    for path in plans(roots):
        found = revision(record(json.loads(path.read_text(encoding="utf-8"))))
        if found < caption_plan.REVISION:
            stale += 1
            out(f"{found}\t{path}")
    return stale


def audit(
    paths: Sequence[Path],
    terms: Sequence[str],
    out: Callable[[str], object] = print,
    *,
    voice: bool = False,
) -> int:
    """Print every unnatural break in ``paths`` with its time; 1 if there is any. With ``voice``,
    also the titles with no voice under them, which reads the movie beside each plan."""
    total = 0
    for path in paths:
        plan = caption_plan.validate(json.loads(path.read_text(encoding="utf-8")))
        rate = caption_plan.integer(plan["rate"], "rate")
        found = break_findings(plan, terms)
        if voice:
            movie = path.with_name(str(plan["movie"]))
            voiced = voice_map("ffmpeg", movie)
            quiet = voice_silences(voiced)
            found = sorted(
                break_findings(plan, terms, voice=voiced)
                + crowded_findings(plan)
                + sparse_findings(plan, quiet)
                + voiceless_findings(plan, voiced.quiet)
                + voice_findings(plan, voiced)
                + lingering_findings(plan, voiced)
                + silence_findings(plan, quiet)
            )
        total += len(found)
        for frame, kind, shown in found:
            out(f"{frame // rate // 60:02d}:{frame // rate % 60:02d}\t{kind}\t{shown}")
        out(f"{path}: {len(found)} unnatural breaks")
    return 1 if total else 0


def compare_plans(
    before: dict[str, object],
    after: dict[str, object],
    terms: Sequence[str] = (),
    voice: VoiceMap | None = None,
    silences: Sequence[tuple[float, float]] = (),
) -> dict[str, object]:
    """The unnatural-break counts of two plans and how many the change reduced."""
    from collections import Counter

    first = break_findings(before, terms, voice=voice)
    second = break_findings(after, terms, voice=voice)
    if silences:
        first = sorted(first + silence_findings(before, silences))
        second = sorted(second + silence_findings(after, silences))
    return {
        "before": {
            "total": len(first),
            "kinds": dict(sorted(Counter(k for _, k, _ in first).items())),
        },
        "after": {
            "total": len(second),
            "kinds": dict(sorted(Counter(k for _, k, _ in second).items())),
        },
        "reduced": len(first) - len(second),
    }


def compare(
    before: Path,
    after: Path,
    terms: Sequence[str] = (),
    *,
    voice: bool = False,
    out: Callable[[str], object] = print,
) -> int:
    """Print the before/after unnatural-break counts of two plans; 1 if the change made more."""

    def load(
        path: Path,
    ) -> tuple[dict[str, object], VoiceMap | None, tuple[tuple[float, float], ...]]:
        plan = caption_plan.validate(json.loads(path.read_text(encoding="utf-8")))
        if not voice:
            return plan, None, ()
        movie = path.with_name(str(plan["movie"]))
        return plan, voice_map("ffmpeg", movie), tuple(silent_spans("ffmpeg", movie))

    first, first_voice, first_silences = load(before)
    second, second_voice, second_silences = load(after)
    result = compare_plans(
        first,
        second,
        terms,
        voice=first_voice or second_voice,
        silences=first_silences or second_silences,
    )
    for label in ("before", "after"):
        row = record(result[label])
        kinds = ", ".join(f"{kind} {count}" for kind, count in record(row["kinds"]).items())
        out(f"{label}: {row['total']} unnatural breaks ({kinds})")
    total = int(str(record(result["before"])["total"]))
    reduced = int(str(result["reduced"]))
    share = f" ({reduced / total * 100:.1f}%)" if total else ""
    out(f"reduced: {reduced}{share}")
    return 0 if reduced >= 0 else 1


def correction(text: str) -> tuple[str, str]:
    wrong, separator, right = text.partition("=")
    if not (wrong and separator and right):
        raise argparse.ArgumentTypeError("a correction is FROM=TO")
    return wrong, right


def respaced(old: Sequence[str], frames: Sequence[int], new: Sequence[str]) -> list[int]:
    """Onsets for the graphemes ``new`` that replace ``old``: a grapheme that matches keeps its
    time, the others are spaced evenly between those, within the stretch's first and last time. A
    word kept from a repeat keeps the first saying's time ("髪髪" to "髪")."""
    known: dict[int, int] = {}
    matcher = difflib.SequenceMatcher(None, list(old), list(new), autojunk=False)
    blocks = matcher.get_matching_blocks()
    matched = {block.a + offset for block in blocks for offset in range(block.size)}
    for block in blocks:
        for offset in range(block.size):
            known[block.b + offset] = frames[block.a + offset]
        first = block.a
        while (
            block.size and first > 0 and first - 1 not in matched and old[first - 1] == old[first]
        ):
            first -= 1
            known[block.b] = frames[first]
    known.setdefault(0, frames[0])
    known.setdefault(len(new) - 1, frames[-1])
    anchors = sorted(known)
    result = [0] * len(new)
    for left, right in zip(anchors, anchors[1:], strict=False):
        for index in range(left, right):
            share = (index - left) / (right - left)
            result[index] = round(known[left] + (known[right] - known[left]) * share)
    result[-1] = known[anchors[-1]]
    return result


def page_title(
    base: dict[str, object],
    marks: Sequence[str],
    frames: Sequence[int],
    span: tuple[int, int],
    *,
    size: float,
    width: float,
    rate: int,
    line: int | None = None,
) -> dict[str, object]:
    """A page of ``marks`` shown over frames ``span``, styled as ``base`` and placed where its last
    line was, wrapped before grapheme ``line`` or else where it reads best."""
    flat = {
        **base,
        "text": "".join(marks),
        "startFrame": span[0],
        "endFrame": span[1],
        "graphemeFrames": list(frames),
        "y": float(str(base["y"])) - str(base["text"]).count("\n") * EM_ADVANCE * size,
    }
    run = speech_run([flat], "", (), size=size, width=width, rate=rate)
    point = wrap_point(run, 0, len(marks)) if line is None else line
    if point is None:
        raise ReplayError(f"No two lines hold {''.join(marks)!r}")
    return shown_page(run, (0, len(marks)), (point,) if point else ())


@dataclass(frozen=True)
class SpeechEdit:
    """What an edit made: the plan, and the new pages with their frames, for the SRT."""

    plan: dict[str, object]
    pages: list[tuple[str, int, int]]


def edited_speech(plan: dict[str, object], old: str, new: str) -> SpeechEdit:
    """``plan`` with the speech ``old``, found once across its pages, replaced by ``new``."""
    titles = caption_plan.rows(plan["titles"], "titles")
    rate = caption_plan.integer(plan["rate"], "rate")
    onsets = [(mark, frame, at) for at, t in enumerate(titles) for mark, frame in page_onsets(t)]
    flat = "".join(mark for mark, _, _ in onsets)
    wanted = unspaced(old)
    if flat.count(wanted) != 1 or len(flat) != len(onsets):
        raise ReplayError(f"{old!r} is not shown exactly once in whole graphemes")
    first = flat.index(wanted)
    stop = first + len(wanted)
    touched = range(onsets[first][2], onsets[stop - 1][2] + 1)
    margins = caption_plan.integer(plan.get("safeLeft", 0), "safeLeft") + caption_plan.integer(
        plan.get("safeRight", 0), "safeRight"
    )
    width = float(caption_plan.integer(plan["width"], "width") - margins)
    base = titles[touched[0]]
    size = float(str(record(base.get("style", plan["style"]))["fontSize"]))
    shapes = [page.split("/") for page in new.split("|")]
    marks_new = [graphemes("".join(lines)) for lines in shapes]
    replaced = respaced(
        graphemes(wanted),
        [frame for _, frame, _ in onsets[first:stop]],
        [mark for marks in marks_new for mark in marks],
    )
    head = [item for item in onsets[:first] if item[2] == touched[0]]
    tail = [item for item in onsets[stop:] if item[2] == touched[-1]]
    pieces: list[tuple[list[str], list[int], int | None]] = []
    if head:
        pieces.append(([m for m, _, _ in head], [f for _, f, _ in head], None))
    position = 0
    for lines, marks in zip(shapes, marks_new, strict=True):
        wrap = len(graphemes(lines[0])) if len(lines) > 1 else None
        pieces.append((marks, replaced[position : position + len(marks)], wrap))
        position += len(marks)
    if tail:
        pieces.append(([m for m, _, _ in tail], [f for _, f, _ in tail], None))
    start = int(str(base["startFrame"]))
    closing = int(str(titles[touched[-1]]["endFrame"]))
    fresh: list[dict[str, object]] = []
    for index, (marks, frames, wrap) in enumerate(pieces):
        begins = start if index == 0 else frames[0]
        ends = pieces[index + 1][1][0] if index + 1 < len(pieces) else closing
        fresh.append(
            page_title(
                base, marks, frames, (begins, ends), size=size, width=width, rate=rate, line=wrap
            )
        )
    offset = 1 if head else 0
    pages = [
        (unspaced(str(t["text"])), int(str(t["startFrame"])), int(str(t["endFrame"])))
        for t in fresh[offset : offset + len(shapes)]
    ]
    result = {**plan, "titles": [*titles[: touched[0]], *fresh, *titles[touched[-1] + 1 :]]}
    return SpeechEdit(caption_plan.validate(result), pages)


def srt_stamp(frame: int, rate: int) -> str:
    total = round(frame * 1000 / rate)
    return (
        f"{total // 3_600_000:02d}:{total // 60_000 % 60:02d}:"
        f"{total // 1000 % 60:02d},{total % 1000:03d}"
    )


def edited_srt(
    cues: Sequence[tuple[str, str]], old: str, pages: Sequence[tuple[str, int, int]], rate: int
) -> list[tuple[str, str]]:
    """The cues with the speech ``old`` replaced by ``pages``; what else the cues it crosses say
    stays, on their own times outside the new pages."""
    flat = [unspaced(text) for _, text in cues]
    joined = "".join(flat)
    wanted = unspaced(old)
    if joined.count(wanted) != 1:
        raise ReplayError(f"{old!r} is not in the SRT exactly once")
    first = joined.index(wanted)
    stop = first + len(wanted)
    bounds = list(accumulate((len(text) for text in flat), initial=0))
    start_cue = bisect.bisect_right(bounds, first) - 1
    end_cue = bisect.bisect_left(bounds, stop) - 1
    before = flat[start_cue][: first - bounds[start_cue]]
    after = flat[end_cue][stop - bounds[end_cue] :]
    opening = cues[start_cue][0].split(" --> ")[0]
    closing = cues[end_cue][0].split(" --> ")[1]
    middle: list[tuple[str, str]] = []
    if before:
        middle.append((f"{opening} --> {srt_stamp(pages[0][1], rate)}", before))
    middle += [
        (f"{srt_stamp(begin, rate)} --> {srt_stamp(end, rate)}", text) for text, begin, end in pages
    ]
    if after:
        middle.append((f"{srt_stamp(pages[-1][2], rate)} --> {closing}", after))
    return [*cues[:start_cue], *middle, *cues[end_cue + 1 :]]


def edit(path: Path, speech: Sequence[tuple[str, str]]) -> str:
    """Rewrite stretches of one video's speech in its plan and the SRT beside it."""
    plan = caption_plan.validate(json.loads(path.read_text(encoding="utf-8")))
    srt = path.with_name(path.name.removesuffix(caption_plan.SUFFIX) + ".srt")
    cues = srt_cues(srt.read_text(encoding="utf-8")) if srt.is_file() else None
    rate = caption_plan.integer(plan["rate"], "rate")
    for old, new in speech:
        done = edited_speech(plan, old, new)
        plan = done.plan
        if cues is not None:
            cues = edited_srt(cues, old, done.pages, rate)
    movie = path.with_name(str(plan["movie"]))
    if movie.is_file():
        titles = voice_aligned(
            caption_plan.rows(plan["titles"], "titles"), voice_map("ffmpeg", movie), rate
        )
        plan = caption_plan.validate({**plan, "titles": titles})
        cues = None if cues is None else cues_on_voice(cues, titles, rate)
    if cues is not None:
        replace(srt, srt_text(cues))
    replace(path, json.dumps(plan, ensure_ascii=False, indent=1, allow_nan=False) + "\n")
    return f"{path}: {len(speech)} edits, SRT changed: regenerate its summary"


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    scanning = commands.add_parser("scan")
    scanning.add_argument("roots", nargs="+", type=Path)
    auditing = commands.add_parser("audit")
    auditing.add_argument("paths", nargs="+", type=Path)
    auditing.add_argument("--glossary", action="append", default=[], help="words never split")
    auditing.add_argument("--voice", action="store_true", help="titles over no voice or across one")
    comparing = commands.add_parser("compare", help="before/after unnatural-break counts")
    comparing.add_argument("before", type=Path)
    comparing.add_argument("after", type=Path)
    comparing.add_argument("--glossary", action="append", default=[], help="words never split")
    comparing.add_argument("--voice", action="store_true", help="judge pauses by the movie voice")
    editing = commands.add_parser("edit")
    editing.add_argument("path", type=Path)
    editing.add_argument("--speech", action="append", type=correction, required=True)
    upgrading = commands.add_parser("upgrade")
    upgrading.add_argument("paths", nargs="+", type=Path)
    upgrading.add_argument("--all", action="store_true", help="the paths are trees to walk")
    upgrading.add_argument("--correct", action="append", type=correction, default=[])
    upgrading.add_argument("--glossary", action="append", default=[], help="words never split")
    upgrading.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)
    if args.command == "scan":
        print(f"{scan(args.roots)} plans older than revision {caption_plan.REVISION}")
        return 0
    if args.command == "audit":
        return audit(args.paths, glossary_terms(args.glossary), voice=args.voice)
    if args.command == "compare":
        return compare(args.before, args.after, glossary_terms(args.glossary), voice=args.voice)
    if args.command == "edit":
        print(edit(args.path, args.speech))
        return 0
    if args.all and args.correct:
        parser.error("--correct is one video's edit, not for --all")
    failed = 0
    terms = glossary_terms(args.glossary)
    for path in plans(args.paths) if args.all else args.paths:
        try:
            print(upgrade(path, args.correct, dry_run=args.dry_run, terms=terms))
        except ReplayError as error:
            failed += 1
            print(error, file=sys.stderr)
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
