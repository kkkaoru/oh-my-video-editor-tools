"""Every caption defect a delivery's own files can show, each with the detector that finds it.

A delivery's captions come from three files that can disagree: the plan the pipeline paged, the
edits the Viewer saved beside it, and the SRT written with the movie. These detectors read only
those files, so every class of defect stays checkable at once, on the delivery itself
(2026-12-13, ``youtube-FDBz5R8uqpk``: the edit that merged two lines stopped at the second line's
start, leaving 1.4 s of the speech it replaced with no caption, and the SRT still said the words
from before the edit).
"""

import argparse
import json
from bisect import bisect_right
from collections.abc import Iterable, Sequence
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

from replay import caption_plan
from replay.caption_edits import keyed
from replay.caption_style_defaults import MAX_CAPTION_LINES, REFERENCE_FONT_SIZE
from replay.clip import read_srt
from replay.core import ReplayError

# A line may not open or close on a mark that only joins what follows or precedes it.
CLOSING = "、。，．）)」』】〉》”’"
OPENING = "（(「『【〈《“‘"


@dataclass(frozen=True, slots=True)
class Finding:
    """One defect: what it is, the frames it covers, the words and the measurement."""

    kind: str
    start: int
    end: int
    text: str
    detail: str

    def __str__(self) -> str:
        return f"{self.kind} {self.start}-{self.end} {self.text!r} {self.detail}"


def spanned(title: dict[str, Any]) -> tuple[int, int]:
    """A title's first and last frame."""
    return int(title["startFrame"]), int(title["endFrame"])


def applied(plan: dict[str, Any], edits: dict[str, Any]) -> list[dict[str, Any]]:
    """The titles the saved edits show, exactly as saved: no repair, so a hole stays visible.

    ``newText`` and ``parts`` are the Viewer's own corrections, so they are applied here as
    ``pipeline_completion.plan_srt`` applies them: reading only removals made 8 corrected pages
    look stale against the sidecar written from them (2026-12-13).
    """
    shown = {spanned(title): dict(title) for title in plan["titles"]}
    added: list[dict[str, Any]] = []
    for edit in edits.get("titles") or []:
        start, said = int(edit["startFrame"]), keyed(edit["text"])
        hit = next(
            (
                span
                for span, title in shown.items()
                if keyed(title["text"]) == said and (span[0] == start or span[1] > start)
            ),
            None,
        )
        if hit is None:
            continue
        title = shown[hit]
        if edit.get("removed"):
            shown.pop(hit)
        elif edit.get("parts"):
            shown.pop(hit)
            added += [
                {
                    "startFrame": piece["startFrame"],
                    "endFrame": piece["endFrame"],
                    "text": piece["text"],
                }
                for piece in edit["parts"]
            ]
        elif edit.get("newText") is not None:
            shown[hit] = {**title, "text": str(edit["newText"])}
    added += [
        {
            "startFrame": piece["startFrame"],
            "endFrame": piece["endFrame"],
            "text": piece["text"],
        }
        for piece in edits.get("added") or []
    ]
    return sorted([*shown.values(), *added], key=spanned)


def merged(spans: Iterable[tuple[int, int]]) -> list[tuple[int, int]]:
    """The spans with the ones that touch joined, in order."""
    joined: list[tuple[int, int]] = []
    for start, end in sorted(spans):
        if joined and start <= joined[-1][1]:
            joined[-1] = (joined[-1][0], max(joined[-1][1], end))
        else:
            joined.append((start, end))
    return joined


def uncovered(spans: Sequence[tuple[int, int]], start: int, end: int) -> int | None:
    """The first frame of `start`..`end` no span covers, or None when they all are.

    `spans` are sorted and disjoint (from `merged`), so their ends ascend and one bisect per
    covered run is enough; rebuilding the ends inside the loop made a 6,500-page audit quadratic.
    """
    ends = [one[1] for one in spans]
    frame = start
    while frame < end:
        index = bisect_right(ends, frame)
        if index == len(spans):
            return frame
        covered_from, covered_to = spans[index]
        if covered_from > frame:
            return frame
        frame = covered_to
    return None


def holes(plan: dict[str, Any], edits: dict[str, Any]) -> list[Finding]:
    """Frames a merge edit dropped: speech an added piece replaced but stopped short of.

    A run of removed titles a piece only partly covers lost the rest of its speech; a run no piece
    touches is the author's deletion, not a defect (2026-12-13: 13 deletions beside one merge were
    reported as holes).
    """
    added = [
        (int(piece["startFrame"]), int(piece["endFrame"])) for piece in edits.get("added") or []
    ]
    gone = {keyed(edit["text"]) for edit in edits.get("titles") or []}
    replaced = [
        run
        for run in merged(
            spanned(title) for title in plan["titles"] if keyed(title["text"]) in gone
        )
        if any(piece_start < run[1] and run[0] < piece_end for piece_start, piece_end in added)
    ]
    spans = merged(spanned(title) for title in applied(plan, edits))
    found = []
    for title in plan["titles"]:
        start, end = spanned(title)
        if not any(run_start < end and start < run_end for run_start, run_end in replaced):
            continue
        lost = uncovered(spans, start, end)
        if lost is not None:
            found.append(
                Finding("edit-hole", start, end, str(title["text"]), f"frame {lost} has no caption")
            )
    return found


def overlaps(titles: Iterable[dict[str, Any]]) -> list[Finding]:
    """Two captions on screen at once, which the plan never pages."""
    found = []
    shown = sorted(titles, key=spanned)
    for one, other in zip(shown, shown[1:], strict=False):
        if spanned(other)[0] < spanned(one)[1]:
            found.append(
                Finding(
                    "overlap",
                    spanned(other)[0],
                    spanned(one)[1],
                    f"{one['text']} / {other['text']}",
                    "both show at once",
                )
            )
    return found


def repeated(titles: Sequence[dict[str, Any]]) -> list[Finding]:
    """A title showing words the title before it already showed: one page paged twice.

    A page that grows across a hold re-emits its text from its start, so the words before the
    hold show again (2026-12-14, ``youtube-Admr9GwV4ks`` 5:40.678: ``なったから`` then
    ``なったから、たまに出るかも``). ``overlaps`` misses it: the two titles are contiguous in
    time, so only the words are shown twice. A single grapheme is not a repeat: an interjection
    that a following page happens to start with is not the same word said twice.
    """
    found = []
    shown = sorted(titles, key=spanned)
    for one, other in zip(shown, shown[1:], strict=False):
        before, after = keyed(str(one["text"])), keyed(str(other["text"]))
        if not before or not after.startswith(before) or len(before) < 2 and before != after:
            continue
        start, end = spanned(other)
        found.append(
            Finding(
                "repeat",
                start,
                end,
                str(other["text"]),
                f"shows {str(one['text'])!r} again from {spanned(one)[0]}",
            )
        )
    return found


def stale(
    cues: Sequence[dict[str, Any]], titles: Sequence[dict[str, Any]], rate: int
) -> list[Finding]:
    """SRT cues whose words no caption draws: an export older than the edits.

    ``pipeline_completion.plan_srt`` writes the sidecar from the plan with the edits applied and
    leaves a removed page out, so a cue for one is stale too. A cue covering several parts of a
    split page is compared with their join: a substring would pass a cue the edit replaced
    (2026-12-13).
    """
    drawn = {keyed(title["text"]) for title in titles}
    found = []
    for cue in cues:
        start = round(float(cue["start"]) * rate)
        end = round(float(cue["end"]) * rate)
        over = [title for title in titles if spanned(title)[0] < end and start < spanned(title)[1]]
        if keyed(cue["text"]) not in drawn | {keyed("".join(str(title["text"]) for title in over))}:
            found.append(
                Finding("stale-srt", start, end, str(cue["text"]), f"cue at {cue['start']:.3f} s")
            )
    return found


def broken(titles: Sequence[dict[str, Any]]) -> list[Finding]:
    """A line that opens on a joining mark, or a block of more lines than the style pages into.

    A line closing on ``、`` is right: Japanese does not open a line with one. Reading speed is
    ``replay.caption_plan audit``, whose flash definition this module does not restate: a page
    too short to spread its graphemes is dense by necessity and not a defect.
    """
    found = []
    for title in titles:
        start, end = spanned(title)
        lines = str(title["text"]).split("\n")
        if len(lines) > MAX_CAPTION_LINES:
            found.append(Finding("line-break", start, end, str(title["text"]), "too many lines"))
            continue
        for line in lines:
            if not line:
                found.append(
                    Finding(
                        "line-break",
                        start,
                        end,
                        str(title["text"]),
                        "a blank line is drawn a whole line tall, so the lines around it are "
                        "pushed a line apart",
                    )
                )
                break
            if line[0] in CLOSING:
                found.append(
                    Finding("line-break", start, end, str(title["text"]), f"line {line!r}")
                )
                break
    return found


def rewrapped(plan: dict[str, Any]) -> list[Finding]:
    """A planned line wider than the safe zone at the face the Viewer draws, so it is broken again.

    The Viewer draws a preset at the plan's own ``style.fontSize`` (the preset brings the look, the
    plan the face), so the plan's breaks are what the safe zone gets and a line that fits is never
    split. A line wider than the safe zone at that face cannot be drawn as planned: the renderer
    must break it or the text runs off screen, and the break lands where the plan never chose.
    That is the plan's own overflow, not the Viewer's (2026-12-14: ``ポストカードね`` lost `ね` to
    a face mismatch, which this detector would have flagged and which drawing at the plan's face
    removed; a run-on repeat like ``ファンボックス`` four times is what remains here).
    """
    style = plan.get("style") or {}
    if "width" not in plan:
        return []
    face = float(style.get("fontSize") or REFERENCE_FONT_SIZE)
    width = float(plan["width"])
    room = width - float(plan.get("safeLeft") or 0) - float(plan.get("safeRight") or 0)
    found = []
    for title in plan.get("titles") or []:
        start, end = spanned(title)
        for line in str(title["text"]).split("\n"):
            used = sum(_em(character) for character in line) * face
            if used <= room:
                continue
            found.append(
                Finding(
                    "overflow",
                    start,
                    end,
                    str(title["text"]),
                    f"line {line!r} is {used:.0f} px at the plan's {face:.2f} pt face, wider "
                    f"than the {room:.0f} px safe zone it wrapped for, so the renderer must "
                    "break it where the plan did not",
                )
            )
            break
    return found


def _em(character: str) -> float:
    """One character's width in ems, the model the plan and the Viewer both wrap with."""
    if character.isascii():
        return 0.6
    return 0.5 if "\uff61" <= character <= "\uffdc" else 1.0


def late(titles: Iterable[dict[str, Any]], rate: int) -> list[Finding]:
    """A page that starts before its first grapheme: nothing is drawn until the words arrive.

    ``MotionCaptionTitle.visible(at:)`` counts no grapheme as visible before its own onset, so the
    frames between ``startFrame`` and the first onset show an empty page — a blank where the plan
    says a caption is on (measured 2026-12-13: 25 pages of ``youtube-FDBz5R8uqpk``, up to 0.6 s).
    """
    found = []
    for title in titles:
        onsets = title.get("graphemeFrames") or []
        start, end = spanned(title)
        if not onsets or int(onsets[0]) <= start:
            continue
        blank = (int(onsets[0]) - start) / max(rate, 1)
        found.append(
            Finding(
                "late-onset",
                start,
                end,
                str(title["text"]),
                f"first grapheme at {int(onsets[0])}, {blank:.2f} s drawn blank",
            )
        )
    return found


def flattened(cues: Sequence[dict[str, Any]], titles: Sequence[dict[str, Any]]) -> list[Finding]:
    """A page the plan breaks into lines that the SRT beside the movie writes on one line.

    A break is the plan's, never something a reader guesses: the Viewer draws the SRT's own lines,
    so a cue that dropped the break shows different lines from the ones paged (user, 2026-12-13).
    """
    said = {keyed(cue["text"]): cue for cue in cues}
    found = []
    for title in titles:
        text = str(title["text"])
        if "\n" not in text:
            continue
        cue = said.get(keyed(text))
        if cue is None or "\n" in str(cue["text"]):
            continue
        start, end = spanned(title)
        found.append(
            Finding(
                "flattened-break",
                start,
                end,
                text,
                f"its cue at {cue['start']:.3f} s has one line",
            )
        )
    return found


def reveal(plan: dict[str, Any]) -> list[Finding]:
    """Pages whose words flash, stall, or start/end on a mark (reveal animation defects).

    Only a plan carrying grapheme onsets can be measured; a partial plan (a test fixture or an
    edit stub) is left alone rather than refused.
    """
    titles = plan.get("titles")
    if not isinstance(titles, list) or not titles:
        return []
    if not isinstance(titles[0], dict) or "graphemeFrames" not in titles[0]:
        return []
    try:
        validated = caption_plan.validate(plan)
    except ReplayError:
        return []
    rows = caption_plan.rows(validated["titles"], "titles")
    found: list[Finding] = []
    for item in caption_plan.crammed_pages(validated):
        if not item["fixable"]:
            continue
        title = rows[int(item["index"])]
        start, end = int(title["startFrame"]), int(title["endFrame"])
        found.append(
            Finding(
                "flash-reveal",
                start,
                end,
                str(item["text"]),
                f"{item['graphemesPerSecond']} graphemes/s, burst {item['burstRun']}",
            )
        )
    for item in caption_plan.stalled_pages(validated):
        title = rows[int(item["index"])]
        found.append(
            Finding(
                "stalled-reveal",
                int(title["startFrame"]),
                int(title["endFrame"]),
                str(item["text"]),
                f"{item['grapheme']} held {item['heldSeconds']} s, {item['unshown']} behind",
            )
        )
    for item in caption_plan.leading_marks(validated):
        title = rows[int(item["index"])]
        found.append(
            Finding(
                "leading-mark",
                int(title["startFrame"]),
                int(title["endFrame"]),
                str(item["text"]),
                f"starts on {item['mark']}",
            )
        )
    for item in caption_plan.ending_marks(validated):
        title = rows[int(item["index"])]
        found.append(
            Finding(
                "ending-mark",
                int(title["startFrame"]),
                int(title["endFrame"]),
                str(item["text"]),
                f"ends on {item['mark']}",
            )
        )
    return found


def audited(
    plan: dict[str, Any], edits: dict[str, Any], cues: Sequence[dict[str, Any]]
) -> list[Finding]:
    """Every defect these three files can show."""
    shown = applied(plan, edits)
    return [
        *holes(plan, edits),
        *overlaps(shown),
        *repeated(shown),
        *stale(cues, shown, int(plan["rate"])),
        *flattened(cues, shown),
        *broken(shown),
        *rewrapped(plan),
        *late(shown, int(plan["rate"])),
        *reveal(plan),
    ]


def beside(movie: Path) -> tuple[Path, Path, Path]:
    """The plan, the edits and the SRT written beside `movie`."""
    stem = movie.with_suffix("")
    return (
        stem.with_suffix(".captions.json"),
        stem.with_suffix(".caption-edits.json"),
        stem.with_suffix(".srt"),
    )


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("movie", type=Path)
    parser.add_argument("--json", action="store_true", help="print the findings as JSON")
    args = parser.parse_args(argv)
    plan_path, edits_path, srt_path = beside(args.movie)
    plan = json.loads(plan_path.read_text())
    edits = json.loads(edits_path.read_text()) if edits_path.exists() else {}
    cues = read_srt(srt_path.read_text()) if srt_path.exists() else []
    found = audited(plan, edits, cues)
    if args.json:
        print(json.dumps([asdict(finding) for finding in found], ensure_ascii=False))
    else:
        for kind in sorted({finding.kind for finding in found}):
            named = [finding for finding in found if finding.kind == kind]
            print(f"{kind}: {len(named)}")
            for finding in named[:10]:
                print(f"  {finding}")
    return 1 if found else 0


if __name__ == "__main__":
    raise SystemExit(main())
