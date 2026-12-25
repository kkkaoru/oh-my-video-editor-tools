"""How long a displayed caption stays after its speech: readable, never stale, never late.

Paging ends a caption a fixed 80 ms after its last word, so a short reply vanished in a quarter
of a second (10/28: 49 % of the displayed captions were on screen under 1 s). Here the end of each
displayed caption (one Motion title: a chain of growing stages) is moved later, never earlier.
It is applied to the title's out point only (``motion_reveal_stages``), after its Type On keys
were computed from the unchanged stages, so the reveal and the cut exit stay exactly as they are;
the published SRT holds the same ends (``pipeline_completion.displayed``). A caption's required
on-screen time, from its first frame, is

    required = max(MIN_DISPLAY, characters / reading rate)

with the reading rate following the speech: ``clamp(characters / speech seconds, READING_CPS,
FAST_READING_CPS)``, so slow speech is read at the Japanese subtitle norm and fast speech, whose
text appears as fast as it is spoken, at most at the fast rate viewers still follow. The caption
also stays ``LINGER`` past its speech. The end is then bounded so that

- it never passes ``MAX_LINGER`` after its speech (no stale text over a silence) nor
  ``MAX_DISPLAY`` after its start;
- the next caption is never delayed: it ends ``MIN_GAP_FRAMES`` before the next caption starts
  (a cut exit has no transition to wait for), and a caption whose gap was already shorter keeps
  its end; a remaining gap under ``CHAIN_GAP`` is closed to ``MIN_GAP_FRAMES`` instead of flashing
  an empty frame, within the same bounds;
- it stays inside its part or the output (``limit``).

Sources:
- Netflix Japanese Timed Text Style Guide: up to 4 characters per second (``READING_CPS``).
- Netflix Timed Text Style Guide, subtitle timing: a minimum of 2 frames between subtitles; an
  out-time at least half a second past the end of the audio; gaps under half a second are chained
  to 2 frames, not extended past that half second (``MIN_GAP_FRAMES``, ``LINGER``, ``CHAIN_GAP``).
- Netflix Timed Text Style Guide, general requirements: minimum duration 5/6 s, maximum 7 s per
  event (``MIN_DISPLAY``, ``MAX_DISPLAY``).
- Szarkowska & Gerber-Moron (2018), "Viewers can keep up with fast subtitles: Evidence from eye
  movements", PLoS ONE 13(6): fast subtitles are followed without loss; Netflix's fastest CJK
  adult rate is 12 characters per second (Korean guide), the cap of ``FAST_READING_CPS``.
``MAX_LINGER`` equals ``MIN_DISPLAY``: a one-word reply spoken in an instant still reaches its
minimum duration, and nothing stays longer than that after its speech.
"""

import math
from collections.abc import Sequence
from fractions import Fraction
from functools import lru_cache

READING_CPS = 4
FAST_READING_CPS = 12
# A caption is read in morae, not characters: a kanji is usually two (明日 is あした), so counting
# characters under-times a kanji-dense page and over-times a kana-dense one. Measured on 5,916
# transcript samples of this repository: 1.066 morae a character, so the character rates above
# are 4.26 and 12.8 morae a second.
MORA_PER_CHARACTER = Fraction(1066, 1000)
MORA_READING_CPS = READING_CPS * MORA_PER_CHARACTER
MORA_FAST_READING_CPS = FAST_READING_CPS * MORA_PER_CHARACTER
MIN_DISPLAY = Fraction(5, 6)
MAX_DISPLAY = Fraction(7)
LINGER = Fraction(1, 2)
MAX_LINGER = MIN_DISPLAY
CHAIN_GAP = Fraction(1, 2)
MIN_GAP_FRAMES = 2
# The finished text stays fully visible this long before its page ends (``caption_readability``'s
# FLASH: under it a title is a flash), at most a third of a page too short for that.
REVEAL_TAIL = Fraction(3, 10)


def characters(text: str) -> int:
    """Shown characters: line breaks and spaces are not read."""
    return len("".join(text.split()))


@lru_cache(maxsize=4096)
def beats(text: str) -> int:
    """The morae ``text`` is said in, from the dictionary's reading of each morpheme.

    ``characters`` counts a kanji as one, but 明日 is said in three morae and 今日 in three, so a
    kanji-dense caption was held for less than it takes to read. Imported inside the call because
    ``caption_linguistics`` reaches ``caption_timing``, which reaches this module.
    """
    from replay.asr_dtw_timing import mora_beats

    return mora_beats(text)


def required(text: str, start: Fraction, end: Fraction) -> Fraction:
    """On-screen time from the caption's start that its text needs at its speech's rate."""
    count = beats(text)
    spoken = Fraction(count) / (end - start) if end > start else MORA_FAST_READING_CPS
    rate = min(max(spoken, MORA_READING_CPS), MORA_FAST_READING_CPS)
    return max(MIN_DISPLAY, count / rate)


def held_end(
    text: str, start: Fraction, end: Fraction, *, following: Fraction, rate: int
) -> Fraction:
    """The caption's new end (never before ``end``); ``following`` is the next caption's start
    or the output's end."""
    latest = min(end + MAX_LINGER, start + MAX_DISPLAY, following - Fraction(MIN_GAP_FRAMES, rate))
    if latest <= end:
        return end
    wanted = min(max(start + required(text, start, end), end + LINGER), latest)
    if following - wanted < CHAIN_GAP:
        wanted = latest
    return max(end, wanted)


def held_frames(captions: Sequence[tuple[str, int, int]], *, rate: int, limit: int) -> list[int]:
    """The held end frame of each displayed caption (text, first frame, end frame), in order;
    ``limit`` is the frame no caption may reach (its part's or the output's end)."""
    ends: list[int] = []
    for index, (text, start, end) in enumerate(captions):
        following = captions[index + 1][1] if index + 1 < len(captions) else limit
        held = held_end(
            text, Fraction(start, rate), Fraction(end, rate), following=Fraction(following, rate),
            rate=rate,
        )  # fmt: skip
        ends.append(max(end, int(held * rate)))
    return ends


def reemits(
    entries: Sequence[tuple[str, int, int]], index: int, before: str, *, rate: int
) -> bool:
    """Whether the entry at ``index`` repeats the page ``before`` (same or shorter text) and
    either is identical to it or grows back past it.

    Paging can re-emit a page unchanged (``えっ?えっ?`` twice, youtube-kvKP_J3zDRc 23:02) or
    restart it from fewer words than it already showed (measured: ``ミニ同士ちびみ`` then
    ``ミニ`` 3 frames later) and grow it on past the earlier text. A short utterance that only
    starts like the page before it (``バカ大変`` after ``バカ大変だよ\n楽しいけど``,
    youtube-jRMSwjjJQ4c 25:31) never grows past it and is its own caption.
    """
    flat, end = entries[index][0].replace("\n", ""), entries[index][2]
    if flat == before:
        return True
    for text, start, stop in entries[index + 1 :]:
        grown = text.replace("\n", "")
        if not 0 <= start - end <= round(CHAIN_GAP * rate) or not grown.startswith(flat):
            return False
        if len(grown) >= len(before) and grown.startswith(before):
            return True
        flat, end = grown, stop
    return False


def reveal_tail(frames: list[int], first: int, end: int, rate: int) -> list[int]:
    """The onsets, compressed so the finished text stays visible before the page ends.

    Speech-timed onsets reach the page's last frame while paging starts the next page within a
    frame or two, so the whole text was on screen for one frame in 365 of 1,652 titles (11/3).
    The reveal keeps its shape and finishes ``REVEAL_TAIL`` early instead; a page shorter than two
    tails keeps its speech onsets, since no tail would be readable there.
    """
    if not frames:
        return frames
    full = math.ceil(REVEAL_TAIL * rate)
    if end - first <= 2 * full:
        return frames
    tail = min(full, max((end - first) // 3, 1))
    limit = max(end - 1 - tail, first)
    span = frames[-1] - frames[0]
    if frames[-1] <= limit or span <= 0:
        return frames
    room = limit - frames[0]
    if room <= 0:
        return [frames[0]] * len(frames)
    return [frames[0] + round((frame - frames[0]) * room / span) for frame in frames]
