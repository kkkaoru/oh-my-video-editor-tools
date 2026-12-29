"""A delivery's caption plan: the style-20 titles a player draws live over the delivery movie.

``<movie stem>.captions.json`` beside the delivery movie is the one contract the web viewer and
the Mac TranscriptViewer read (``docs/caption-plan.md``). It is built only from a recording's
pipeline evidence, never inferred:

- the titles and style of every caption part, read from its finished ``.moti`` by the pinned
  native renderer's ``--inspect`` (``captions.json`` ``nativeRender``), with each part's
  ``offsetFrame`` added so every frame is on the delivery clock;
- the delivery's canvas, rate and frame count (ffprobe), which must equal the compose plan's
  frames and every part's canvas;
- ``burned``: whether the compose requests laid each part's alpha movie over the delivery, at
  exactly that part's offset (every part or none);
- the nameplate of the recording's ``layout.speaker``: its pinned icon is copied beside the plan.

    python -m replay.caption_plan build WORK-DIR DELIVERY-MOVIE

``WORK-DIR`` is ``edits/work/recordings/<recording>/<recording>``; the movie must be the one the
recording's ``publish`` or ``youtube-master`` step recorded. A plan already beside the movie is
kept when identical and refused when it differs.
"""

import argparse
import hashlib
import json
import math
import os
import re
import subprocess
import time
from collections import Counter
from collections.abc import Callable, Mapping, Sequence
from concurrent.futures import ThreadPoolExecutor
from fractions import Fraction
from pathlib import Path

import regex

from replay import (
    caption_display_hold,
    caption_layout,
    caption_render_native,
    caption_safe_zone,
    video_config,
)
from replay.caption_timing import FULL_STOPS, TERMINAL_MARKS
from replay.core import ReplayError, write_private_text
from replay.recordings import record

VERSION = 1
CLOCK = "delivery"
SUFFIX = ".captions.json"
CHAIN_TOLERANCE = (
    1  # frames: a placed cue's seconds round to the frame its title starts on or before
)
STYLE_KEYS = frozenset(
    {"fontName", "fontSize", "faceGrow", "keyline", "whiteBorder", "rim", "shadowOpacity",
     "shadowOffsetY", "shadowSigma", "gradientTop", "gradientBottom", "topLocation",
     "bottomLocation", "outputGamma"}
)  # fmt: skip
TITLE_KEYS = frozenset({"text", "startFrame", "endFrame", "x", "y", "graphemeFrames"})
TITLE_OPTIONAL = frozenset({"style", "alignment", "speaker", "droppedMark"})
PLAN_KEYS = frozenset(
    {"version", "clock", "movie", "burned", "width", "height", "rate", "frames", "style",
     "titles", "nameplate"}
)  # fmt: skip
NAMEPLATE_KEYS = frozenset(
    {"burned", "icon", "iconSha256", "iconX", "iconY", "iconSize", "ringWidth", "ringColour",
     "name", "nameFont", "nameFontSha256", "nameFontVariation", "nameSize", "nameColour",
     "nameStrokeWidth", "nameStrokeColour", "nameX", "nameY", "nameAnchor"}
)  # fmt: skip
SAFE_SIDE_KEYS = frozenset({"safeLeft", "safeRight"})  # margins, both or neither
SAFE_VERTICAL_KEYS = frozenset({"safeTop", "safeBottom"})  # likewise; optional
# Speech says about 7-10 morae a second; a page revealing more than this in one second is a
# flash, not a reveal. Same ceiling ``caption_revision`` closes words up to.
SPEECH_GRAPHEMES_PER_SECOND = 20
# A page showing fewer graphemes than this cannot read as a flash however it is timed.
MINIMUM_FLASH_GRAPHEMES = 5
# A single frame showing this many graphemes at once is the same flash: 「よかった」 in full.
MINIMUM_FLASH_COLLISION = 3
SAFE_KEYS = SAFE_SIDE_KEYS | SAFE_VERTICAL_KEYS
# The caption logic that wrote the plan (``replay.caption_revision``); absent means 0.
REVISION_KEY, REVISION = "captionRevision", 45
# The user's ground truth for pages the pipeline misheard, as ``restated`` recorded it.
RESTATEMENTS_KEY = "restatements"
RESTATEMENT_KEYS = frozenset({"asr", "text", "startFrame"})

HELD_SILENCE_SECONDS = 0.5  # a page may not hold one grapheme across a longer silence
STALL_RATIO = 3  # nor hold one grapheme this many times longer than the page's own typical one
PRESET_SUFFIX = ".subtitle-preset.json"  # a Viewer's subtitle preset, beside the movie
PRESET_EXTRA_KEYS = frozenset({"whiteBorderColor", "rimColor"})
WHITE, BLACK = "#FFFFFF", "#000000"
SPEAKERS_VERSION = 2  # several speakers (``docs/caption-plan.md`` "Multiple speakers")
SPEAKER_KEYS = frozenset({"id", "name", "colorTop", "colorBottom", "laneX"})
SPEAKER_ICON_KEYS = frozenset({"icon", "iconSha256"})
ICON_BOX = "iconBox"  # [x, y, width, height]: draw the icon file as it is there (rows of captions)
# Motion x of the speaker's face when it is not over its lane: aboveFace's bands use it.
FACE_LANE = "faceLaneX"
SPEAKER_OPTIONS = SPEAKER_ICON_KEYS | {ICON_BOX, FACE_LANE}
# [[startFrame, endFrame], ...] in order: frames where the speakers' icons are not drawn (a clip's
# footage from another movie); version 2 only
ICONS_HIDDEN = "iconsHidden"
# [{"speaker", "box": [x, y, width, height], "startFrame", "endFrame"}, ...]: the speakers' icons
# drawn only there and then, instead of for the whole movie (titles in moving slots); version 2
ICON_SPANS = "iconSpans"
ICON_SPAN_KEYS = frozenset({"speaker", "box", "startFrame", "endFrame"})
UNASSIGNED = "unassigned"  # reserved: the titles without a speaker
COLOUR = re.compile(r"#[0-9A-Fa-f]{6}")

Run = Callable[[Sequence[str]], str]


def sha256(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def read_json(path: Path) -> dict[str, object]:
    return record(json.loads(path.read_text(encoding="utf-8")))


def rows(value: object, name: str) -> list[dict[str, object]]:
    if not isinstance(value, list):
        raise ReplayError(f"{name} must be a list")
    return [record(item) for item in value]


def integer(value: object, name: str) -> int:
    if type(value) is not int:
        raise ReplayError(f"{name} must be an integer")
    return value


def real(value: object, name: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise ReplayError(f"{name} must be a finite number")
    return float(value)


def graphemes(text: str) -> int:
    """Extended grapheme clusters, as Swift's ``String.count`` (a line break counts as one)."""
    return len(regex.findall(r"\X", text))


def style(value: object) -> dict[str, object]:
    data = record(value)
    if set(data) != STYLE_KEYS:
        raise ReplayError(f"A caption style has exactly {', '.join(sorted(STYLE_KEYS))}")
    for key in STYLE_KEYS - {"fontName", "gradientTop", "gradientBottom"}:
        real(data[key], key)
    for key in ("fontName", "gradientTop", "gradientBottom"):
        if not isinstance(data[key], str) or not data[key]:
            raise ReplayError(f"Caption style {key} must be a string")
    return data


def dressed(value: object, fill: object) -> dict[str, object]:
    """A validated style; with a recording's ``fill`` (``video-config.json`` captions.fill) its
    face is that one colour instead of the gradient. Its edges and shadow stay."""
    data = style(value)
    if fill is None:
        return data
    if not isinstance(fill, str) or COLOUR.fullmatch(fill) is None:
        raise ReplayError("A caption fill must be a #RRGGBB colour")
    return {**data, "gradientTop": fill, "gradientBottom": fill}


def preset_style(movie: Path) -> dict[str, object] | None:
    """The style a Viewer's subtitle preset stores beside ``movie``
    (``<stem>.subtitle-preset.json``), validated like a plan style; None when the movie names no
    preset (style 20 is drawn). The preset is the user's explicit choice, so it replaces the
    recording's style and its ``video-config.json`` fill (user, 2026-11-23)."""
    path = movie.with_name(f"{movie.stem}{PRESET_SUFFIX}")
    if not path.exists():
        return None
    data = read_json(path)
    if data.get("version") != 1:
        raise ReplayError(f"{path.name} is not a version-1 subtitle preset")
    if not isinstance(data.get("preset"), str) or not data["preset"]:
        raise ReplayError(f"{path.name} names no preset")
    chosen = data.get("style")
    if isinstance(chosen, dict):
        # The Viewer's style also carries two optional edge colours a plan has no key for; the
        # preset is the person's choice, so they are dropped rather than refused.
        chosen = {key: value for key, value in chosen.items() if key not in PRESET_EXTRA_KEYS}
    return style(chosen)


def title(value: object) -> dict[str, object]:
    """A title as ``MotionCaptionTitle.validate()`` accepts it."""
    data = record(value)
    if not TITLE_KEYS <= set(data) <= TITLE_KEYS | TITLE_OPTIONAL:
        raise ReplayError(f"A caption title has {', '.join(sorted(TITLE_KEYS))}")
    text, start, end = data["text"], data["startFrame"], data["endFrame"]
    if not isinstance(text, str) or not text:
        raise ReplayError("A caption title needs text")
    # An SRT ends a block at a blank line, so a title carrying one writes an index-less block
    # and the Viewer rejects the whole file, dropping the delivery for its unedited original
    # (2026-12-12: 「こぽこファームに\n\nひとりで」).
    if any(not line.strip() for line in text.split("\n")):
        raise ReplayError(f"Caption title {text!r} carries a blank line")
    start, end = integer(start, "startFrame"), integer(end, "endFrame")
    onsets = [integer(item, "graphemeFrames") for item in rows_of(data["graphemeFrames"])]
    if not 0 <= start < end:
        raise ReplayError(f"Caption title {text!r} has an empty or negative span")
    if len(onsets) != graphemes(text):
        raise ReplayError(f"Caption title {text!r} needs one onset frame per grapheme")
    if not all(start <= item < end for item in onsets) or onsets != sorted(onsets):
        raise ReplayError(f"Caption title {text!r} has onsets outside its span or out of order")
    real(data["x"], "x")
    real(data["y"], "y")
    if "style" in data:
        style(data["style"])
    if data.get("alignment", "left") != "left":
        raise ReplayError("A caption title's alignment is left or absent (centred)")
    if data.get("speaker") is not None and not isinstance(data["speaker"], str):
        raise ReplayError("A caption title's speaker is a name or null")
    return data


def rows_of(value: object) -> list[object]:
    if not isinstance(value, list):
        raise ReplayError("graphemeFrames must be a list")
    return value


def nameplate(value: object) -> dict[str, object] | None:
    if value is None:
        return None
    data = record(value)
    if set(data) != NAMEPLATE_KEYS or not isinstance(data["burned"], bool):
        raise ReplayError(f"A nameplate has exactly {', '.join(sorted(NAMEPLATE_KEYS))}")
    icon = data["icon"]
    if not isinstance(icon, str) or not icon or Path(icon).name != icon:
        raise ReplayError("The nameplate icon is a file name beside the plan")
    for key in ("iconX", "iconY", "iconSize", "ringWidth", "nameSize", "nameStrokeWidth"):
        integer(data[key], key)
    real(data["nameX"], "nameX")
    real(data["nameY"], "nameY")
    return data


def icon_box(value: object) -> list[int]:
    """A speaker icon's ``[x, y, width, height]`` in canvas pixels, origin top left."""
    if (
        not isinstance(value, list)
        or len(value) != 4
        or not all(type(item) is int and item >= 0 for item in value)
        or min(value[2:]) < 1
    ):
        raise ReplayError("An iconBox or icon is [x, y, width, height] in whole pixels")
    return value


def speakers(value: object) -> list[dict[str, object]]:
    """A version-2 speaker table: at least two speakers in lane order, unique ids."""
    table = rows(value, "speakers")
    for item in table:
        if (
            not SPEAKER_KEYS <= set(item) <= SPEAKER_KEYS | SPEAKER_OPTIONS
            or len(set(item) & SPEAKER_ICON_KEYS) == 1
            or ICON_BOX in item
            and "icon" not in item
        ):
            raise ReplayError(
                f"A speaker has {', '.join(sorted(SPEAKER_KEYS))} (+ icon, iconSha256, iconBox, "
                "faceLaneX)"
            )
        if ICON_BOX in item:
            icon_box(item[ICON_BOX])
        for key in ("id", "name", *(set(item) & SPEAKER_ICON_KEYS)):
            if not isinstance(item[key], str) or not str(item[key]).strip():
                raise ReplayError(f"A speaker's {key} must be a non-empty string")
        if (
            item["id"] == UNASSIGNED
            or "icon" in item
            and Path(str(item["icon"])).name != item["icon"]
        ):
            raise ReplayError(f"Speaker {item['id']!r}: a reserved id or an icon path")
        if not all(COLOUR.fullmatch(str(item[key])) for key in ("colorTop", "colorBottom")):
            raise ReplayError(f"Speaker {item['id']!r} colours are #RRGGBB")
        real(item["laneX"], "laneX")
        real(item.get(FACE_LANE, 0), FACE_LANE)
    ids = [item["id"] for item in table]
    if len(ids) < SPEAKERS_VERSION or len(set(ids)) != len(ids):
        raise ReplayError("A version-2 plan has at least two speakers with unique ids")
    return table


def safe_margins(plan: Mapping[str, object]) -> None:
    """Refuse margins that come alone or leave no part of the frame."""
    given = set(plan) & SAFE_KEYS
    if not given:
        return
    for pair in (SAFE_SIDE_KEYS, SAFE_VERTICAL_KEYS):
        if given & pair and given & pair != pair:
            raise ReplayError(f"A plan's {', '.join(sorted(pair))} come together")
    left = integer(plan.get("safeLeft", 0), "safeLeft")
    right = integer(plan.get("safeRight", 0), "safeRight")
    if left < 0 or right < 0 or left + right >= integer(plan["width"], "width"):
        raise ReplayError("A plan's margins must leave part of its width")
    top = integer(plan.get("safeTop", 0), "safeTop")
    bottom = integer(plan.get("safeBottom", 0), "safeBottom")
    if given & SAFE_VERTICAL_KEYS and (
        top < 0 or bottom < 0 or top + bottom >= integer(plan["height"], "height")
    ):
        raise ReplayError("A plan's margins must leave part of its height")


def margins(width: int, height: int) -> dict[str, object]:
    """The plan keys of this frame size's margins."""
    left, right = caption_safe_zone.safe_zone(width, height)
    top, bottom = caption_safe_zone.safe_vertical(height)
    return {"safeLeft": left, "safeRight": right, "safeTop": top, "safeBottom": bottom}


def validate(value: object) -> dict[str, object]:
    """A version-1 or version-2 plan, refused unless every title fits the delivery in display
    order: version 1's titles never overlap; version 2's start in order, one speaker's titles
    never overlap, and unassigned titles may (readers stack them)."""
    plan = record(value)
    version = plan.get("version")
    keys = PLAN_KEYS | ({"speakers"} if version == SPEAKERS_VERSION else set())
    if (
        set(plan) - SAFE_KEYS - {REVISION_KEY, ICONS_HIDDEN, ICON_SPANS, RESTATEMENTS_KEY} != keys
        or (ICONS_HIDDEN in plan or ICON_SPANS in plan)
        and version != SPEAKERS_VERSION
        or version not in (VERSION, SPEAKERS_VERSION)
        or plan["clock"] != CLOCK
    ):
        raise ReplayError(f"A caption plan has exactly {', '.join(sorted(keys))}, version 1 or 2")
    if not isinstance(plan["movie"], str) or Path(plan["movie"]).name != plan["movie"]:
        raise ReplayError("The plan's movie is the delivery's file name")
    if not isinstance(plan["burned"], bool):
        raise ReplayError("burned must be true or false")
    if integer(plan.get(REVISION_KEY, 0), REVISION_KEY) < 0:
        raise ReplayError("A plan's captionRevision cannot be negative")
    for item in rows(plan.get(RESTATEMENTS_KEY, []), RESTATEMENTS_KEY):
        if set(item) != RESTATEMENT_KEYS or not all(
            isinstance(item[key], str) for key in ("asr", "text")
        ):
            raise ReplayError(f"A restatement is exactly {', '.join(sorted(RESTATEMENT_KEYS))}")
        integer(item["startFrame"], "startFrame")
    for key in ("width", "height", "rate", "frames"):
        if integer(plan[key], key) <= 0:
            raise ReplayError(f"The plan's {key} must be positive")
    safe_margins(plan)
    style(plan["style"])
    table = speakers(plan["speakers"]) if "speakers" in plan else []
    ids = {str(item["id"]) for item in table}
    ends: dict[object, int] = {}  # per speaker (version 1: one lane), the last title's end
    first = 0
    for item in rows(plan["titles"], "titles"):
        title(item)
        start, end = int(str(item["startFrame"])), int(str(item["endFrame"]))
        lane = item.get("speaker") if ids else None
        if lane is not None and lane not in ids:
            raise ReplayError(f"Caption title {item['text']!r} names an unknown speaker")
        stacked = ids and lane is None
        if (
            start < first
            or not stacked
            and start < ends.get(lane, 0)
            or end > int(str(plan["frames"]))
        ):
            raise ReplayError(f"Caption title {item['text']!r} overlaps another or the end")
        first = start if ids else end
        if not stacked:
            ends[lane] = end
    nameplate(plan["nameplate"])
    icons_hidden(plan.get(ICONS_HIDDEN, []), int(str(plan["frames"])))
    iconic = {str(item["id"]) for item in table if "icon" in item}
    icon_spans(plan.get(ICON_SPANS, []), iconic, int(str(plan["frames"])))
    return plan


def icon_spans(value: object, iconic: set[str], frames: int) -> list[dict[str, object]]:
    """A plan's ``iconSpans``, refused unless each names a speaker with an icon, a box and frames
    inside the movie."""
    found = rows(value, ICON_SPANS)
    for item in found:
        if set(item) != ICON_SPAN_KEYS or item["speaker"] not in iconic:
            raise ReplayError(
                f"An icon span has exactly {', '.join(sorted(ICON_SPAN_KEYS))}, for a speaker "
                "with an icon"
            )
        icon_box(item["box"])
        start, end = integer(item["startFrame"], ICON_SPANS), integer(item["endFrame"], ICON_SPANS)
        if not 0 <= start < end <= frames:
            raise ReplayError("Icon spans are inside the movie")
    return found


def icons_hidden(value: object, frames: int) -> list[tuple[int, int]]:
    """A plan's ``iconsHidden`` spans, refused unless each is a [start, end] of frames inside the
    movie, after the one before."""
    found: list[tuple[int, int]] = []
    for item in value if isinstance(value, list) else [None]:
        if not (isinstance(item, list) and len(item) == 2):
            raise ReplayError("iconsHidden is a list of [startFrame, endFrame]")
        start, end = integer(item[0], ICONS_HIDDEN), integer(item[1], ICONS_HIDDEN)
        if not (found[-1][1] if found else 0) <= start < end <= frames:
            raise ReplayError("iconsHidden spans are inside the movie, in order")
        found.append((start, end))
    return found


def hide_icons(plan: dict[str, object], spans: list[tuple[int, int]]) -> dict[str, object]:
    """``plan`` (version 2) with no speaker icons over ``spans`` and every title wholly inside one
    centred across the canvas, the room the icons left (user, 2026-11-13)."""
    titles = plan.get("titles")
    centred = [
        {key: item for key, item in title.items() if key != "alignment"} | {"x": 0.0}
        if isinstance(title, dict)
        and any(low <= title["startFrame"] and title["endFrame"] <= high for low, high in spans)
        else title
        for title in (titles if isinstance(titles, list) else [])
    ]
    return validate(plan | {ICONS_HIDDEN: [list(span) for span in spans], "titles": centred})


def recorded_movie(root: Path, movie: Path) -> None:
    """Refuse a movie that is not the one the recording's publication recorded."""
    known: list[Path] = []
    # live-publish: a live-caption sibling's delivery (``replay.live_caption_delivery``).
    for step, key in (
        ("publish", "delivery"),
        ("youtube-master", "master"),
        ("live-publish", "delivery"),
    ):
        receipt = root / "steps" / f"{step}.json"
        if receipt.is_file():
            output = record(read_json(receipt)["outputs"])[key]
            known.append(Path(str(record(output)["path"] if isinstance(output, dict) else output)))
    if movie.resolve() in {path.resolve() for path in known}:
        return
    # A master ``replay.youtube_master`` made outside the pipeline records its delivery beside it.
    proof = movie.parent.parent / "metadata" / "reencode-verification.json"
    if proof.is_file():
        verified = read_json(proof)
        master = Path(str(record(verified["master"])["path"])).resolve()
        source = Path(str(record(verified["delivery"])["path"])).resolve()
        if master == movie.resolve() and source in {path.resolve() for path in known}:
            return
    raise ReplayError(f"{movie} is not a delivery recorded by {root / 'steps'}")


def probed(movie: Path, ffprobe: str) -> tuple[int, int, int, int]:
    """Width, height, integer rate and frame count of the delivery's video stream."""
    done = subprocess.run(
        [ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries",
         "stream=width,height,r_frame_rate,nb_frames,start_time", "-of", "json", str(movie)],
        capture_output=True, text=True, check=True,
    )  # fmt: skip
    stream = rows(read_stream(done.stdout), "streams")
    if len(stream) != 1:
        raise ReplayError(f"{movie} has no single video stream")
    data = stream[0]
    rate = Fraction(str(data["r_frame_rate"]))
    if rate.denominator != 1:
        raise ReplayError(f"{movie} is not at an integer frame rate")
    if Fraction(str(data["start_time"])) != 0:  # players map frame f to f / rate seconds
        raise ReplayError(f"{movie} does not start at time zero")
    return (integer(data["width"], "width"), integer(data["height"], "height"),
            int(rate), int(str(data["nb_frames"])))  # fmt: skip


def read_stream(text: str) -> object:
    return record(json.loads(text)).get("streams")


def recorded_parts(work: Path, root: Path) -> list[dict[str, object]]:
    """The parts the caption-parts step pinned."""
    path = work / "caption-parts-v1" / "parts.json"
    pin = record(record(read_json(root / "steps" / "caption-parts.json")["outputs"])["parts"])
    if sha256(path) != pin["sha256"]:
        raise ReplayError(f"{path} differs from the caption-parts receipt's pin")
    parts = rows(json.loads(path.read_text(encoding="utf-8")), "parts")
    if not parts:
        raise ReplayError("The recording has no caption parts")
    return parts


def unchanged_since_render(root: Path, parts: list[dict[str, object]]) -> None:
    """Refuse burned parts whose ``.moti`` changed after the caption render started (a part
    staged again no longer shows what was burned)."""
    render = root / "steps" / "caption-render.json"
    if not render.is_file():
        return
    started = real(read_json(render)["startedAt"], "startedAt")
    for part in parts:
        if Path(str(part["moti"])).stat().st_mtime > started:
            raise ReplayError(f"{part['name']}: its .moti changed after the caption render")


# Independent native readers of the parts' .moti files run side by side; the order is kept.
INSPECT_WORKERS = 4


def inspected(parts: list[dict[str, object]], binary: Path, run: Run) -> list[dict[str, object]]:
    def inspect_part(part: dict[str, object]) -> dict[str, object]:
        document = record(json.loads(run([str(binary), "--inspect", str(part["moti"])])))
        if document["frames"] != part["frames"]:
            raise ReplayError(f"{part['name']}: its .moti is not the part's length")
        return document

    if len(parts) <= 1:
        return [inspect_part(part) for part in parts]
    with ThreadPoolExecutor(max_workers=min(INSPECT_WORKERS, len(parts))) as pool:
        return list(pool.map(inspect_part, parts))


def burned_layers(work: Path, root: Path, parts: list[dict[str, object]], rate: int) -> bool:
    """Whether compose laid every part's alpha at its offset (none: false; some: refused)."""
    groups_pin = record(record(read_json(root / "steps" / "compose.json")["outputs"])["groups"])
    groups_path = Path(str(groups_pin["path"]))
    if sha256(groups_path) != groups_pin["sha256"]:
        raise ReplayError(f"{groups_path} differs from the compose receipt's pin")
    renders = {str(part["renderDir"]).rstrip("/") + "/": part for part in parts}
    laid: set[str] = set()
    start = 0
    for group in rows(json.loads(groups_path.read_text(encoding="utf-8")), "groups"):
        request = read_json(work / "compose-v1" / "requests" / f"{group['name']}.json")
        for layer in rows(record(request["recipe"]).get("additionalVideo", []), "layers"):
            source = str(layer["sourcePath"])
            part = next((p for prefix, p in renders.items() if source.startswith(prefix)), None)
            if part is None:
                continue  # a nameplate or other full-frame layer
            selection = record(layer["selection"])
            offset = (
                start
                + round(real(layer["offsetSeconds"], "offsetSeconds") * rate)
                - round(real(selection["startSeconds"], "startSeconds") * rate)
            )
            if offset != part["offsetFrame"]:
                raise ReplayError(f"{part['name']} was composed at frame {offset}, not its offset")
            laid.add(str(part["name"]))
        start += integer(group["frames"], "frames")
    if laid and len(laid) != len(parts):
        raise ReplayError("Only some caption parts were composed into the delivery")
    return bool(laid)


def composed_frames(root: Path) -> int:
    outputs = record(read_json(root / "steps" / "compose.json")["outputs"])
    groups = json.loads(Path(str(record(outputs["groups"])["path"])).read_text(encoding="utf-8"))
    return sum(integer(row["frames"], "frames") for row in rows(groups, "groups"))


def speaker_plate(
    root: Path, movie: Path, layout: dict[str, object]
) -> tuple[dict[str, object], Path]:
    """The nameplate parameters ``caption_layout.badge_image`` draws, and its pinned icon."""
    person = record(layout["speaker"])
    icon = caption_layout.pinned(person, "icon")
    if icon.suffix.lower() != ".png":
        raise ReplayError(f"The nameplate icon {icon} is not a PNG")
    font = caption_layout.pinned(person, "font")
    size = round(real(person["iconSize"], "iconSize"))
    left, top = round(real(person["iconX"], "iconX")), round(real(person["iconY"], "iconY"))
    name_size = int(real(person["nameSize"], "nameSize"))  # Pillow's truetype size
    compose = record(read_json(root / "steps" / "compose.json")["outputs"])
    return {
        "burned": "badge" in compose,
        "icon": f"{movie.stem}.nameplate.png",
        "iconSha256": person["iconSha256"],
        "iconX": left, "iconY": top, "iconSize": size,
        "ringWidth": caption_layout.RING, "ringColour": WHITE,
        "name": person["name"],
        "nameFont": font.name, "nameFontSha256": person["fontSha256"],
        "nameFontVariation": caption_layout.FONT_WEIGHT.decode(),
        "nameSize": name_size, "nameColour": WHITE,
        "nameStrokeWidth": max(2, math.ceil(name_size / 8)), "nameStrokeColour": BLACK,
        "nameX": left + size / 2, "nameY": top + size + caption_layout.NAME_GAP,
        "nameAnchor": "mt",
    }, icon  # fmt: skip


def build(
    work: Path, movie: Path, *, run: Run | None = None, reader: dict[str, object] | None = None
) -> tuple[dict[str, object], Path | None]:
    """The validated plan of ``movie`` and the nameplate icon to copy beside it (or None).

    The ``.moti`` reader is the recording's ``nativeRender`` binary; a recording rendered before
    that setting existed needs an explicit ``reader`` (``binary`` and ``binarySha256``).
    """
    root = work.parent
    recorded_movie(root, movie)
    captions = read_json(root / "captions.json")
    if "nativeRender" not in captions and reader is None:
        raise ReplayError("The recording names no native .moti reader; pass --binary")
    native = record(captions.get("nativeRender", reader))
    binary = caption_render_native.verified_binary(
        Path(str(native["binary"])), str(native["binarySha256"])
    )
    parts = recorded_parts(work, root)
    pipeline = read_json(root / "pipeline.json")
    width, height, rate, frames = probed(movie, str(pipeline["ffprobe"]))
    if composed_frames(root) != frames:
        raise ReplayError(f"{movie} is not the compose plan's length")
    end = 0
    for part in parts:
        offset = integer(part["offsetFrame"], "offsetFrame")
        if offset < end:
            raise ReplayError(f"{part['name']} starts before the previous part ends")
        end = offset + integer(part["frames"], "frames")
    if end > frames:
        raise ReplayError("The caption parts run past the delivery")
    documents = inspected(parts, binary, run or caption_render_native.run_checked)
    edit_root = pipeline.get("editRoot")
    fill = None if edit_root is None else video_config.value(Path(str(edit_root)), "fill", None)
    common = dressed(documents[0]["style"], fill)
    titles: list[dict[str, object]] = []
    for part, document in zip(parts, documents, strict=True):
        if (document["width"], document["height"], document["rate"]) != (width, height, rate):
            raise ReplayError(f"{part['name']} is not on the delivery's canvas and rate")
        own = dressed(document["style"], fill)
        offset = int(str(part["offsetFrame"]))
        for item in rows(document["titles"], "titles"):
            shown = title(item)
            onsets = [int(str(at)) + offset for at in rows_of(shown["graphemeFrames"])]
            if int(str(shown["endFrame"])) > int(str(part["frames"])):
                raise ReplayError(f"{part['name']}: a title runs past its part")
            titles.append({
                **shown,
                "startFrame": int(str(shown["startFrame"])) + offset,
                "endFrame": int(str(shown["endFrame"])) + offset,
                "graphemeFrames": onsets,
                **({"style": own} if own != common and "style" not in shown else {}),
                **({"style": dressed(shown["style"], fill)} if "style" in shown else {}),
            })  # fmt: skip
    plate, icon = (None, None)
    layout = captions.get("layout")
    if layout is not None and "speaker" in caption_layout.layout(layout):
        plate, icon = speaker_plate(root, movie, record(layout))
    burned = burned_layers(work, root, parts, rate)
    if burned:
        unchanged_since_render(root, parts)
    plan = validate({
        "version": VERSION, "clock": CLOCK, "movie": movie.name,
        "burned": burned,
        "width": width, "height": height, "rate": rate, "frames": frames,
        "style": common, "titles": titles, "nameplate": plate,
        **margins(width, height),
    })  # fmt: skip
    preset = preset_style(movie)
    if preset is not None:
        plan = validate({**plan, "style": preset})
    return plan, icon


def flat(text: str) -> str:
    return text.replace("\n", "")


def chain_title(
    titles: list[dict[str, object]], start: int, text: str, last: int | None
) -> int | None:
    """The title from the last shown one on that shows a chain: its text leads the title's, it
    starts within ``CHAIN_TOLERANCE`` of the title (or inside the last shown title) and
    before the title ends; the nearest start wins, the later title on a tie (a short repeated
    word is its own title)."""
    found: int | None = None
    for index in range(last or 0, len(titles)):
        title = titles[index]
        begin = int(str(title["startFrame"]))
        if begin - CHAIN_TOLERANCE > start:
            break
        # The current title also shows a later chain growing it (a cue that started a frame late).
        near = abs(begin - start) <= CHAIN_TOLERANCE or index == last and begin <= start
        fits = near and start < int(str(title["endFrame"]))
        if fits and flat(str(title["text"])).startswith(flat(text)):
            nearest = found is None or abs(begin - start) <= abs(
                int(str(titles[found]["startFrame"])) - start
            )
            found = index if nearest else found
    return found


def growing_titles(
    titles: list[dict[str, object]], start: int, text: str, last: int | None
) -> list[int]:
    """Consecutive titles that reveal one chain in steps, or []: the first starts within
    ``CHAIN_TOLERANCE`` of the chain and leads its text, each next one starts within the
    tolerance of the previous end and grows its text, and the last one's text the chain leads.

    A cue's end and the next cue's start can round to frames one apart: the chain stays one
    (``pipeline_completion.chains``) while the plan splits it at that frame (7703929227460037428).
    """
    whole = flat(text)
    for index in range(last or 0, len(titles)):
        begin = int(str(titles[index]["startFrame"]))
        if begin - CHAIN_TOLERANCE > start:
            break
        shown = flat(str(titles[index]["text"]))
        if abs(begin - start) > CHAIN_TOLERANCE or not whole.startswith(shown):
            continue
        run = [index]
        while not shown.startswith(whole) and run[-1] + 1 < len(titles):
            previous, following = titles[run[-1]], titles[run[-1] + 1]
            grown = flat(str(following["text"]))
            gap = int(str(following["startFrame"])) - int(str(previous["endFrame"]))
            if not 0 <= gap <= CHAIN_TOLERANCE or not (
                grown.startswith(shown) and whole.startswith(grown[: len(whole)])
            ):
                break
            run.append(run[-1] + 1)
            shown = grown
        if len(run) > 1 and shown.startswith(whole):
            return run
    return []


def chain_failure(plan: dict[str, object], chains: Sequence[tuple[str, int, int]]) -> str | None:
    """Why the plan does not show the displayed caption chains the SRT was written from, or None.

    Every chain (``pipeline_completion.displayed``: final text and frames) must be shown, in
    order, by one title whose text it leads (a title may show several chains that grow it) or
    by consecutive titles that grow into it, and every title must show at least one chain.
    """
    titles = rows(validate(plan)["titles"], "titles")
    shown: set[int] = set()
    last: int | None = None
    for text, start, _ in chains:
        index = chain_title(titles, start, text, last)
        run = [index] if index is not None else growing_titles(titles, start, text, last)
        if not run:
            return f"no title shows the caption {text!r} at frame {start}"
        shown.update(run)
        last = run[-1]
    if len(shown) != len(titles):
        return f"{len(titles) - len(shown)} titles show no displayed caption"
    return None


def without_full_stops(plan: dict[str, object]) -> dict[str, object]:
    """The plan's titles without their full stops, and no page ending on a comma (user).

    A caption carries no full stop (user, 2026-12-09), and a page's own first and last shown
    characters carry neither a full stop nor a comma (user, 2026-12-11), on whichever line they
    sit. A mark is not spoken and never begins or ends a phrase, so a page leading with one was
    broken mid-phrase: 「、そこは」 kept the comma of 「本はしないかな、そこは」 with the words
    after the break. A title carries one onset per grapheme, so each dropped mark loses its onset.
    """
    titles: list[dict[str, object]] = []
    for item in rows(validate(plan)["titles"], "titles"):
        text = str(item["text"])
        pairs = list(zip(regex.findall(r"\X", text), rows_of(item["graphemeFrames"]), strict=True))
        kept = [(cluster, at) for cluster, at in pairs if cluster not in FULL_STOPS]
        dropped = ""
        while kept and (kept[-1][0] in TERMINAL_MARKS or not kept[-1][0].strip()):
            dropped = kept[-1][0] if kept[-1][0] in TERMINAL_MARKS else dropped
            kept.pop()
        while kept and (kept[0][0] in TERMINAL_MARKS or not kept[0][0].strip()):
            kept.pop(0)
        bare = "".join(cluster for cluster, _ in kept)
        if not kept:
            continue  # a page of nothing but marks says nothing and is dropped, not left bare
        if bare == text:
            titles.append(item)
        else:
            # A dropped leading mark cannot open the page: its first shown grapheme does. The
            # dropped trailing mark stays as evidence of the clause boundary the mark voiced, so
            # the break after this page is not re-read as inside a word (break_findings).
            titles.append({
                **item,
                "text": bare,
                "graphemeFrames": [at for _, at in kept],
                **({} if not dropped else {"droppedMark": dropped}),
                **({"startFrame": kept[0][1]} if kept[0][0] != pairs[0][0] else {}),
            })  # fmt: skip
    # An opening quote belongs with the words it opens, never alone at a page end during a
    # pause. Move trailing opening marks to the next page.
    opening = frozenset("「『（([｛")
    for index in range(len(titles) - 1):
        item = titles[index]
        pairs = list(
            zip(regex.findall(r"\X", str(item["text"])), rows_of(item["graphemeFrames"]), strict=True)
        )
        moved: list[tuple[str, object]] = []
        while pairs and (pairs[-1][0] in opening or not pairs[-1][0].strip()):
            moved.insert(0, pairs.pop())
        if not moved or not pairs:
            continue
        following = titles[index + 1]
        next_pairs = list(
            zip(
                regex.findall(r"\X", str(following["text"])),
                rows_of(following["graphemeFrames"]),
                strict=True,
            )
        )
        start_next = int(str(following["startFrame"]))
        titles[index] = {
            **item,
            "text": "".join(cluster for cluster, _ in pairs),
            "graphemeFrames": [at for _, at in pairs],
        }
        titles[index + 1] = {
            **following,
            "text": "".join(cluster for cluster, _ in moved) + str(following["text"]),
            "graphemeFrames": [start_next] * len(moved)
            + [int(str(at)) for _, at in next_pairs],
        }
    return validate({**plan, "titles": titles})


def fastest_reveal(frames: Sequence[int], rate: int) -> int:
    """The most graphemes this page shows inside any one second of it.

    A page's average hides a burst: 26 graphemes over 128 frames average 6 a second, yet 21 of
    them arrive inside 0.9 s. Only the busiest window tells a viewer's page from a flash.
    """
    return max((sum(1 for other in frames if at <= other < at + rate) for at in frames), default=0)


def burst_run(onsets: Sequence[int]) -> int:
    """The longest run of graphemes that each arrive one frame after the last."""
    best = run = 1 if onsets else 0
    for earlier, later in zip(onsets, onsets[1:], strict=False):
        run = run + 1 if later - earlier <= 1 else 1
        best = max(best, run)
    return best


def collision(onsets: Sequence[int]) -> int:
    """The most graphemes that arrive on one and the same frame."""
    return max(Counter(onsets).values(), default=0)


def flashes(onsets: Sequence[int], *, page_frames: int, needed: int | None = None) -> bool:
    """Whether a page with room to spread its text instead drops a line in one instant.

    Two shapes, both the same to a viewer. Several graphemes landing on one frame is always wrong:
    a page showing 「よかった」 whole, then holding it. A burst of consecutive frames is wrong only
    when the page had the room to reveal them at a speech rate (26 graphemes over 128 frames, yet
    な and ん each held a kana for 1.6 s and the remaining 21 arrived one frame apart, one flash at
    00:30.593). A page shorter than that room is dense by necessity: six graphemes in six frames
    arrive one per frame, the fastest correct reveal it has, so it is not reported.
    """
    if page_frames < len(onsets):
        return False
    if collision(onsets) >= MINIMUM_FLASH_COLLISION:
        return True
    room = max(len(onsets), needed or 0)
    if page_frames < room:
        return False
    return burst_run(onsets) >= MINIMUM_FLASH_GRAPHEMES


def spaced_page(
    onsets: Sequence[int],
    *,
    start: int,
    end: int,
    following: int,
    previous_end: int,
    needed: int,
) -> tuple[int, int, list[int]] | None:
    """The page and its graphemes one frame apart, or None when the page cannot hold them.

    Each grapheme keeps its measured onset and is pushed one frame later only when it would
    collide with the one before, so a page whose clocks agree keeps its real timing. The page's
    window is never widened: `pipeline_completion.plan_srt` derives the published SRT from
    `startFrame`/`endFrame`, so growing it here would disagree with the pinned sidecar. A page
    too short for its own graphemes at a speech rate is left as measured and returns None.
    """
    span = end - start
    if span < len(onsets):
        return None
    spaced: list[int] = []
    for onset in onsets:
        spaced.append(max(onset, spaced[-1] + 1) if spaced else onset)
    candidates = [spaced]
    # The graphemes arrive late in the page, so there is no room after them: keep the last one
    # where it is measured and place the earlier ones before it, as the page shows its text from
    # its start anyway.
    backward: list[int] = []
    for onset in reversed(onsets):
        backward.append(min(onset, backward[-1] - 1) if backward else onset)
    backward.reverse()
    candidates.append(backward)
    # Spread evenly between the measured first and last onsets so the trailing gap to the next
    # page stays as measured; spreading over the whole span pushed the last grapheme into it.
    first, last = onsets[0], onsets[-1]
    if len(onsets) > 1 and last > first:
        candidates.append(
            [
                first + round(slot * (last - first) / (len(onsets) - 1))
                for slot in range(len(onsets))
            ]
        )
    candidates.append([start + (slot * span) // len(onsets) for slot in range(len(onsets))])
    for candidate in candidates:
        if all(start <= frame < end for frame in candidate) and not flashes(
            candidate, page_frames=span, needed=needed
        ):
            return start, end, candidate
    return None


def crammed_pages(
    plan: dict[str, object], *, ceiling: int = SPEECH_GRAPHEMES_PER_SECOND
) -> list[dict[str, object]]:
    """Every page a viewer sees as a flash rather than a reveal (user, 2026-12-11).

    The places are found by calculation from the plan alone, not by eye. ``fixable`` says whether
    ``respace_crammed`` can give every grapheme its own frame; a page too short even for that is
    left as measured and stays reported here rather than hidden.
    """
    validated = validate(plan)
    rate = integer(validated["rate"], "rate")
    total = integer(validated["frames"], "frames")
    titles = rows(validated["titles"], "titles")
    found: list[dict[str, object]] = []
    for index, title in enumerate(titles):
        onsets = [integer(frame, "graphemeFrames") for frame in rows_of(title["graphemeFrames"])]
        start = integer(title["startFrame"], "startFrame")
        end = integer(title["endFrame"], "endFrame")
        needed = math.ceil(len(onsets) * rate / ceiling)
        if not flashes(onsets, page_frames=end - start, needed=needed):
            continue
        following = (
            integer(titles[index + 1]["startFrame"], "startFrame")
            if index + 1 < len(titles)
            else total
        )
        previous_end = integer(titles[index - 1]["endFrame"], "endFrame") if index else 0
        result = spaced_page(
            onsets,
            start=start,
            end=end,
            following=following,
            previous_end=previous_end,
            needed=needed,
        )
        found.append(
            {
                "index": index,
                "text": title["text"],
                "startFrame": start,
                "seconds": round(start / rate, 3),
                "graphemesPerSecond": fastest_reveal(onsets, rate),
                "graphemes": len(onsets),
                "pageFrames": end - start,
                "burstRun": burst_run(onsets),
                "fixable": result is not None and result[2] != list(onsets),
            }
        )
    return found


def leading_marks(plan: dict[str, object]) -> list[dict[str, object]]:
    """Every page whose first shown character is a full stop or a comma.

    A mark is not spoken and never begins a phrase, so a page leading with one was broken in the
    middle of the phrase it belongs to: the mark stayed with the words after the break instead of
    the words before it, and the page shows a fragment (「、そこは」 for 「本はしないかな、そこは」,
    user 2026-12-11). A page holding only marks is the same fault.
    """
    validated = validate(plan)
    rate = integer(validated["rate"], "rate")
    found: list[dict[str, object]] = []
    for index, title in enumerate(rows(validated["titles"], "titles")):
        shown = str(title["text"]).replace("\n", "").lstrip()
        if shown and shown[0] in TERMINAL_MARKS:
            start = integer(title["startFrame"], "startFrame")
            found.append(
                {
                    "index": index,
                    "text": title["text"],
                    "startFrame": start,
                    "seconds": round(start / rate, 3),
                    "mark": shown[0],
                }
            )
    return found


def stalled_hold(onsets: Sequence[int], *, shortest: float, rate: int) -> int | None:
    """Where a page's reveal stalls, or ``None`` when its words arrive in step.

    A page read at a slow even pace is right: 「のねん」 at 1.4 s a kana is slow speech, not a
    fault. The fault is one grapheme outliving its neighbours: 「コンテンツを」 held コ for 1.300 s
    and then flashed the other five inside 0.4 s, so the words did not track the voice at all
    (user, 2026-12-11). So a stall is a gap that is both long in absolute terms and a multiple of
    the page's own typical gap, with words still waiting behind it.
    """
    gaps = [b - a for a, b in zip(onsets, onsets[1:], strict=False)]
    if len(gaps) < 2:
        return None
    typical = sorted(gaps)[len(gaps) // 2]
    floor = math.ceil(shortest * rate)
    for position, gap in enumerate(gaps):
        if gap >= floor and gap >= STALL_RATIO * max(typical, 1) and len(gaps) - position >= 2:
            return position
    return None


def stalled_pages(
    plan: dict[str, object], *, shortest: float = HELD_SILENCE_SECONDS
) -> list[dict[str, object]]:
    """Every page whose words do not arrive in step with the voice.

    Measured from the plan's own onsets, so it is found without the audio and also where no
    digital silence exists. See :func:`stalled_hold` for why slowness alone is not a fault.
    """
    validated = validate(plan)
    rate = integer(validated["rate"], "rate")
    found: list[dict[str, object]] = []
    for index, title in enumerate(rows(validated["titles"], "titles")):
        onsets = [integer(frame, "graphemeFrames") for frame in rows_of(title["graphemeFrames"])]
        position = stalled_hold(onsets, shortest=shortest, rate=rate)
        if position is None:
            continue
        start = integer(title["startFrame"], "startFrame")
        found.append(
            {
                "index": index,
                "text": title["text"],
                "startFrame": start,
                "seconds": round(start / rate, 3),
                "grapheme": str(title["text"]).replace("\n", "")[position:][:1],
                "graphemeAt": round(onsets[position] / rate, 3),
                "heldSeconds": round((onsets[position + 1] - onsets[position]) / rate, 3),
                "unshown": len(onsets) - position - 1,
            }
        )
    return found


def ending_marks(plan: dict[str, object]) -> list[dict[str, object]]:
    """Every page whose last shown character is a full stop or a comma (user, 2026-12-11)."""
    validated = validate(plan)
    rate = integer(validated["rate"], "rate")
    found: list[dict[str, object]] = []
    for index, title in enumerate(rows(validated["titles"], "titles")):
        shown = str(title["text"]).replace("\n", "").rstrip()
        if shown and shown[-1] in TERMINAL_MARKS:
            start = integer(title["startFrame"], "startFrame")
            found.append(
                {
                    "index": index,
                    "text": title["text"],
                    "startFrame": start,
                    "seconds": round(start / rate, 3),
                    "mark": shown[-1],
                }
            )
    return found


def short_pages(plan: dict[str, object]) -> list[dict[str, object]]:
    """Every page shown for less than the minimum display time (5/6 s: EBU 1052F, Netflix).

    Fast speech and a page that opens right after it can leave a page on screen for a single
    frame (measured 2026-12-22: 90 pages under 5/6 s in a delivered plan, one 'えっ?' at 0.03 s).
    """
    validated = validate(plan)
    rate = integer(validated["rate"], "rate")
    minimum = float(caption_display_hold.MIN_DISPLAY)
    found: list[dict[str, object]] = []
    for index, title in enumerate(rows(validated["titles"], "titles")):
        start = integer(title["startFrame"], "startFrame")
        end = integer(title["endFrame"], "endFrame")
        seconds = (end - start) / rate
        if seconds + 1e-9 < minimum:
            found.append(
                {
                    "index": index,
                    "text": title["text"],
                    "startFrame": start,
                    "endFrame": end,
                    "seconds": round(seconds, 3),
                    "minimumSeconds": round(minimum, 3),
                }
            )
    return found


def fast_pages(plan: dict[str, object]) -> list[dict[str, object]]:
    """Every page that meets the minimum display but is still shorter than its text needs to read
    at the fast reading ceiling (``caption_display_hold.required``; 12 cps). Fast speech can leave
    a readable-length page too quick to read (measured 2026-12-23: 37 pages)."""
    validated = validate(plan)
    rate = integer(validated["rate"], "rate")
    minimum = float(caption_display_hold.MIN_DISPLAY)
    found: list[dict[str, object]] = []
    for index, title in enumerate(rows(validated["titles"], "titles")):
        start = integer(title["startFrame"], "startFrame")
        end = integer(title["endFrame"], "endFrame")
        seconds = (end - start) / rate
        if seconds + 1e-9 < minimum:
            continue  # already a short page
        text = str(title["text"])
        count = len("".join(text.split()))
        if seconds * 12.0 >= 2 * count + 1:
            continue  # at most two morae per grapheme: clearly enough time, skip the analyzer
        needed = float(
            caption_display_hold.required(text, Fraction(start, rate), Fraction(end, rate))
        )
        if seconds + 1e-9 < needed:
            found.append(
                {
                    "index": index,
                    "text": text,
                    "startFrame": start,
                    "endFrame": end,
                    "seconds": round(seconds, 3),
                    "requiredSeconds": round(needed, 3),
                }
            )
    return found


def held_span(
    onsets: Sequence[int],
    position: int,
    silences: Sequence[tuple[float, float]],
    *,
    rate: int,
    shortest: float = HELD_SILENCE_SECONDS,
) -> tuple[float, float] | None:
    """The silence a page's grapheme at ``position`` is shown across, if any.

    The grapheme's own onset is measured speech and is kept; the silence means the next grapheme
    was placed too late, not that this one arrived too early.
    """
    low, high = onsets[position] / rate, onsets[position + 1] / rate
    return next(
        (
            (start, end)
            for start, end in silences
            if end - start >= shortest and low < start and high > end
        ),
        None,
    )


def held_pages(
    plan: dict[str, object],
    silences: Sequence[tuple[float, float]],
    *,
    shortest: float = HELD_SILENCE_SECONDS,
) -> list[dict[str, object]]:
    """Every page that shows one grapheme while nothing is said (user, 2026-12-11).

    The places are found by calculation from the plan's own clock and the delivery's measured
    silences, never by eye. A page holding a grapheme across a whole silence begins before its
    words are spoken, which a viewer hears as a caption that arrives too early; the same hold
    splits a repeated run, so this one check names both faults.
    """
    validated = validate(plan)
    rate = integer(validated["rate"], "rate")
    found: list[dict[str, object]] = []
    for index, title in enumerate(rows(validated["titles"], "titles")):
        onsets = [integer(frame, "graphemeFrames") for frame in rows_of(title["graphemeFrames"])]
        shown = str(title["text"]).replace("\n", "")
        for position in range(len(onsets) - 1):
            hit = held_span(onsets, position, silences, rate=rate, shortest=shortest)
            if hit is None:
                continue
            found.append(
                {
                    "index": index,
                    "text": title["text"],
                    "grapheme": shown[position : position + 1],
                    "heldSeconds": round((onsets[position + 1] - onsets[position]) / rate, 3),
                    "silenceSeconds": round(hit[1] - hit[0], 3),
                    "silenceStart": round(hit[0], 3),
                    "silenceEnd": round(hit[1], 3),
                    "seconds": round(onsets[0] / rate, 3),
                }
            )
            break
    return found


def restated(plan: dict[str, object], *, at: float, text: str, start: float) -> dict[str, object]:
    """``plan`` with the page nearest ``at`` seconds showing ``text`` from ``start`` seconds.

    An explicit correction, not a measurement: the words and their clock are the user's ground
    truth for a page the pipeline misheard (user, 2026-12-11). The page keeps its place, style and
    end, and its graphemes are spread evenly from ``start`` so a viewer still sees them in order.
    """
    validated = validate(plan)
    rate = integer(validated["rate"], "rate")
    titles = rows(validated["titles"], "titles")
    if not titles:
        raise ReplayError("A plan with no titles has no page to restate")
    target = min(
        range(len(titles)),
        key=lambda index: abs(integer(titles[index]["startFrame"], "startFrame") / rate - at),
    )
    page = titles[target]
    end = integer(page["endFrame"], "endFrame")
    first = round(start * rate)
    count = graphemes(text.replace("\n", ""))
    if count < 1 or first < 0 or first >= end:
        raise ReplayError(f"{text!r} from {start}s does not fit before frame {end}")
    span = end - 1 - first
    if count == 1:
        onsets = [first]
    else:
        onsets = [first + span * position // (count - 1) for position in range(count)]
    titles[target] = {**page, "text": text, "startFrame": first, "graphemeFrames": onsets}
    current = integer(validated.get(REVISION_KEY, 0), REVISION_KEY)
    # Recorded so the words the gate compares against the transcription carry this correction too:
    # without it a restated page can never match the ASR it deliberately disagrees with.
    earlier = rows(validated.get(RESTATEMENTS_KEY, []), RESTATEMENTS_KEY)
    restated_page = {"asr": str(page["text"]), "text": text, "startFrame": first}
    return validate(
        {
            **validated,
            "titles": titles,
            RESTATEMENTS_KEY: [*earlier, restated_page],
            REVISION_KEY: max(current, REVISION) + 1,
        }
    )


def respace_crammed(
    plan: dict[str, object], *, ceiling: int = SPEECH_GRAPHEMES_PER_SECOND
) -> dict[str, object]:
    """Give every grapheme of a crammed page a frame of its own, keeping its measured clock.

    The clocks on such a page agree about where a grapheme begins and disagree only about how
    many share one frame, so each keeps its own onset and is pushed one frame later only when it
    would collide with the one before. A page too short to hold its graphemes at a speech rate
    grows into the silence before the next page, then into the gap behind it, and never overlaps
    either neighbour. A page that still cannot hold them is left exactly as measured.
    """
    validated = validate(plan)
    rate = integer(validated["rate"], "rate")
    total = integer(validated["frames"], "frames")
    titles = rows(validated["titles"], "titles")
    for index, title in enumerate(titles):
        onsets = [integer(frame, "graphemeFrames") for frame in rows_of(title["graphemeFrames"])]
        count = len(onsets)
        start, end = (
            integer(title["startFrame"], "startFrame"),
            integer(title["endFrame"], "endFrame"),
        )
        needed = math.ceil(count * rate / ceiling)
        if count < 2 or not flashes(onsets, page_frames=end - start, needed=needed):
            continue
        following = (
            integer(titles[index + 1]["startFrame"], "startFrame")
            if index + 1 < len(titles)
            else total
        )
        previous_end = integer(titles[index - 1]["endFrame"], "endFrame") if index else 0
        result = spaced_page(
            onsets,
            start=start,
            end=end,
            following=following,
            previous_end=previous_end,
            needed=needed,
        )
        if result is None:
            continue
        title["startFrame"], title["endFrame"], title["graphemeFrames"] = result
    return validate({**validated, "titles": titles})


def respace_held(
    plan: dict[str, object],
    silences: Sequence[tuple[float, float]],
    *,
    shortest: float = HELD_SILENCE_SECONDS,
) -> dict[str, object]:
    """Stop a page from showing a grapheme across a silence before the next one appears.

    「まだもっと」 stood on も from 671.0 s across the pause at 671.337-671.909 s, so っ arrived
    0.9 s after も was said (user, 2026-12-11). The measured onsets up to the grapheme the pause
    interrupts are kept, the graphemes after it begin when the pause ends and are spread evenly to
    the page's measured last onset. Text, start and end are untouched, so no page moves or
    overlaps a neighbour, and a page already in step is left alone.
    """
    validated = validate(plan)
    rate = integer(validated["rate"], "rate")
    titles = rows(validated["titles"], "titles")
    for title in titles:
        onsets = [integer(frame, "graphemeFrames") for frame in rows_of(title["graphemeFrames"])]
        position = next(
            (
                index
                for index in range(len(onsets) - 1)
                if held_span(onsets, index, silences, rate=rate, shortest=shortest) is not None
            ),
            None,
        )
        if position is None:
            continue
        hit = held_span(onsets, position, silences, rate=rate, shortest=shortest)
        if hit is None:  # pragma: no cover - the same lookup just found it
            continue
        rest = onsets[position + 1 :]
        first = min(int(hit[1] * rate), rest[-1])
        last, steps = rest[-1], len(rest) - 1
        if steps == 0:
            rest = [first]
        else:
            spread = max(1, round((last - first) / steps))
            rest = [min(first + spread * step, last) for step in range(steps)] + [last]
        title["graphemeFrames"] = onsets[: position + 1] + rest
    return validate({**validated, "titles": titles})


def respace_stalled(
    plan: dict[str, object], *, shortest: float = HELD_SILENCE_SECONDS
) -> dict[str, object]:
    """Stop a page from holding one grapheme while the rest of its words wait.

    「コンテンツを」 began at 1996.367 and held only コ until 1997.667, then flashed the other five
    inside 0.4 s while the next utterance had already started (user, 2026-12-11). The first and
    last onsets are the measured speech and are kept; the words between them are spread evenly, so
    no grapheme is held longer than the page's own average. Text, start and end are untouched, so
    a page never moves or overlaps a neighbour, and a page already in step is left alone.
    """
    validated = validate(plan)
    rate = integer(validated["rate"], "rate")
    titles = rows(validated["titles"], "titles")
    for title in titles:
        onsets = [integer(frame, "graphemeFrames") for frame in rows_of(title["graphemeFrames"])]
        if stalled_hold(onsets, shortest=shortest, rate=rate) is None:
            continue
        first, last, steps = onsets[0], onsets[-1], len(onsets) - 1
        spread = max(1, round((last - first) / steps))
        title["graphemeFrames"] = [min(first + spread * step, last) for step in range(steps)] + [
            last
        ]
    return validate({**validated, "titles": titles})


def started_with_first_grapheme(plan: dict[str, object]) -> dict[str, object]:
    """Start a page when its first grapheme appears, never before it.

    ``MotionCaptionTitle.visible(at:)`` counts no grapheme as visible before its own onset, so
    frames between ``startFrame`` and the first onset draw an empty page — a blank where the plan
    says a caption is on (measured 2026-12-13: 25 pages of ``youtube-FDBz5R8uqpk``, up to 0.6 s).
    Only ``startFrame`` moves, later, so no page can overlap the one before it.
    """
    validated = validate(plan)
    titles = rows(validated["titles"], "titles")
    for title in titles:
        onsets = [integer(frame, "graphemeFrames") for frame in rows_of(title["graphemeFrames"])]
        if onsets and onsets[0] > integer(title["startFrame"], "startFrame"):
            title["startFrame"] = onsets[0]
    return validate({**validated, "titles": titles})


# Bracket marks frame the words they enclose rather than being said themselves, so they appear
# on the onset of the grapheme before them instead of getting a frame of their own
# (user, 2026-12-20).
BRACKETS = frozenset("()（）[]［］{}｛｝「」『』【】〔〕〈〉《》")


def bracket_onsets(plan: dict[str, object]) -> dict[str, object]:
    """Every bracket grapheme on the onset of the grapheme before it (user, 2026-12-20)."""
    validated = validate(plan)
    titles = rows(validated["titles"], "titles")
    for title in titles:
        marks = regex.findall(r"\X", str(title["text"]))
        onsets = [integer(frame, "graphemeFrames") for frame in rows_of(title["graphemeFrames"])]
        if len(marks) != len(onsets):
            continue
        for index, mark in enumerate(marks):
            if mark not in BRACKETS:
                continue
            before = next(
                (onsets[at] for at in range(index - 1, -1, -1) if marks[at] != "\n"), None
            )
            if before is not None:
                onsets[index] = before
        title["graphemeFrames"] = onsets
    return validate({**validated, "titles": titles})


def publish_once(target: Path, data: bytes) -> None:
    """Create ``target`` (0600) atomically; an identical one is kept, a different one refused."""
    if target.exists():
        if target.read_bytes() != data:
            raise ReplayError(f"{target} exists with other content; inspect it")
        return
    staged = target.with_name(f".{target.name}.partial")
    with staged.open("xb") as stream:
        os.fchmod(stream.fileno(), 0o600)
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    try:
        os.link(staged, target)  # never replaces an existing file
    finally:
        staged.unlink()


def write(
    plan: dict[str, object], delivery_dir: Path, icon: Path | None = None, *, replace: bool = False
) -> Path:
    """Write the plan beside its movie, with its nameplate icon verified by SHA-256.

    ``replace`` retires a differing plan beside the same movie aside first: a redo of placement
    rebuilds the plan for an unchanged movie, so the older plan is stale, not another delivery's.
    """
    validate(plan)
    plate = nameplate(plan["nameplate"])
    if (plate is None) != (icon is None):
        raise ReplayError("A nameplate plan needs its icon, and only it")
    if plate is not None and icon is not None:
        data = icon.read_bytes()
        if hashlib.sha256(data).hexdigest() != plate["iconSha256"]:
            raise ReplayError(f"{icon} is not the nameplate's icon")
        publish_once(delivery_dir / str(plate["icon"]), data)
    target = delivery_dir / f"{Path(str(plan['movie'])).stem}{SUFFIX}"
    text = json.dumps(plan, ensure_ascii=False, indent=1, allow_nan=False) + "\n"
    if replace and target.is_file() and target.read_bytes() != text.encode("utf-8"):
        target.rename(target.with_name(f"{target.name}.superseded-{time.time_ns()}"))
    publish_once(target, text.encode("utf-8"))
    return target


def distinct(onsets: list[int], last: int) -> list[int]:
    """The onsets with each grapheme on its own frame, when the page has the room for it.

    ``voiced_onsets`` spreads evenly over voiced time, so a fragmented voice can land several
    graphemes on one frame even when the page spans enough frames to show them in sequence. The
    run is shifted forward, then pulled back from the end so it stays inside the page.
    """
    if len(onsets) < 2 or onsets[-1] - onsets[0] < len(onsets) - 1:
        return onsets
    for index in range(1, len(onsets)):
        onsets[index] = max(onsets[index], onsets[index - 1] + 1)
    if onsets[-1] > last - 1:
        onsets[-1] = last - 1
        for index in range(len(onsets) - 2, -1, -1):
            onsets[index] = min(onsets[index], onsets[index + 1] - 1)
    return onsets


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    built = commands.add_parser("build")
    built.add_argument("work", type=Path)
    built.add_argument("movie", type=Path)
    built.add_argument("--binary", type=Path, help="reader for a recording without nativeRender")
    built.add_argument("--binary-sha256")
    stripped = commands.add_parser("strip-full-stops")
    stripped.add_argument("plans", type=Path, nargs="+")
    audit = commands.add_parser(
        "audit",
        help="list every page a viewer sees as a flash, ends on a mark or holds across silence",
    )
    audit.add_argument("plan", type=Path)
    audit.add_argument("--movie", type=Path, help="delivery to measure silences from")
    restate = commands.add_parser("restate", help="show a corrected page from its spoken start")
    restate.add_argument("plan", type=Path)
    restate.add_argument(
        "--at", type=float, required=True, help="the page's current start, seconds"
    )
    restate.add_argument("--text", required=True)
    restate.add_argument("--start", type=float, required=True, help="the spoken start, seconds")
    restate.add_argument("--dry-run", action="store_true")
    fixed = commands.add_parser("fix", help="strip ending marks and re-space crammed pages")
    fixed.add_argument("plan", type=Path)
    fixed.add_argument("--movie", type=Path, help="delivery to measure silences from")
    fixed.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)
    if args.command == "audit":
        plan = record(json.loads(args.plan.read_text(encoding="utf-8")))
        crammed = crammed_pages(plan)
        marks = ending_marks(plan)
        leading = leading_marks(plan)
        stalled = stalled_pages(plan)
        short = short_pages(plan)
        fast = fast_pages(plan)
        # A page held across a silence is found from the delivery's own audio, so the movie is
        # measured rather than assumed; a plan whose movie is absent reports the check as unrun.
        from replay import caption_revision  # noqa: PLC0415 - caption_revision imports this module

        movie = args.movie or args.plan.parent / str(validate(plan)["movie"])
        silences = (
            caption_revision.silent_spans("ffmpeg", movie, caption_revision.VOICE_NOISE)
            if movie.is_file()
            else []
        )
        held = held_pages(plan, silences) if movie.is_file() else []
        rate = integer(plan["rate"], "rate")
        silence = (
            [
                {
                    "frame": frame,
                    "seconds": round(frame / rate, 3),
                    "detail": detail,
                }
                for frame, _, detail in caption_revision.silence_findings(plan, silences)
            ]
            if movie.is_file()
            else []
        )
        end_silences = (
            caption_revision.silent_spans(
                "ffmpeg", movie, caption_revision.VOICE_NOISE, shortest=0.05
            )
            if movie.is_file()
            else []
        )
        silent_ends = (
            [
                {"frame": frame, "seconds": round(frame / rate, 3), "detail": detail}
                for frame, _, detail in caption_revision.trailing_silence_findings(
                    plan, end_silences
                )
            ]
            if movie.is_file()
            else []
        )
        report = {
            "plan": str(args.plan),
            "rate": rate,
            "titles": len(rows(validate(plan)["titles"], "titles")),
            "heldChecked": movie.is_file(),
            "crammed": crammed,
            "endingMarks": marks,
            "leadingMarks": leading,
            "stalled": stalled,
            "short": short,
            "fast": fast,
            "silence": silence,
            "silenceCount": len(silence),
            "silentEnds": silent_ends,
            "silentEndsCount": len(silent_ends),
            "held": held,
        }
        print(json.dumps(report, ensure_ascii=False, indent=1))
        blocked = [item for item in crammed if item["fixable"]]
        return (
            0
            if not blocked
            and not marks
            and not leading
            and not stalled
            and not short
            and not fast
            and not silence
            and not silent_ends
            and not held
            else 1
        )
    if args.command == "restate":
        original = args.plan.read_text(encoding="utf-8")
        plan = restated(record(json.loads(original)), at=args.at, text=args.text, start=args.start)
        text = json.dumps(plan, ensure_ascii=False, indent=1, allow_nan=False) + "\n"
        written = not args.dry_run and text != original
        if written:
            write_private_text(args.plan, text)
        print(
            json.dumps({"plan": str(args.plan), "written": written}, ensure_ascii=False, indent=1)
        )
        return 0
    if args.command == "fix":
        original = args.plan.read_text(encoding="utf-8")
        plan = started_with_first_grapheme(
            respace_stalled(respace_crammed(without_full_stops(record(json.loads(original)))))
        )
        movie = args.movie or args.plan.parent / str(validate(plan)["movie"])
        if movie.is_file():
            from replay import caption_revision  # noqa: PLC0415 - it imports this module

            plan = respace_held(plan, caption_revision.silent_spans("ffmpeg", movie))
        text = json.dumps(plan, ensure_ascii=False, indent=1, allow_nan=False) + "\n"
        remaining = (
            [item for item in crammed_pages(plan) if item["fixable"]]
            + ending_marks(plan)
            + leading_marks(plan)
            + stalled_pages(plan)
            + (
                held_pages(plan, caption_revision.silent_spans("ffmpeg", movie))
                if movie.is_file()
                else []
            )
        )
        written = not args.dry_run and text != original
        if written:
            write_private_text(args.plan, text)
        print(
            json.dumps(
                {"plan": str(args.plan), "written": written, "remaining": remaining},
                ensure_ascii=False,
                indent=1,
            )
        )
        return 0 if not remaining else 1
    if args.command == "strip-full-stops":
        for path in args.plans:
            plan = without_full_stops(record(json.loads(path.read_text(encoding="utf-8"))))
            text = json.dumps(plan, ensure_ascii=False, indent=1, allow_nan=False) + "\n"
            if text != path.read_text(encoding="utf-8"):
                write_private_text(path, text)
            print(path)
        return 0
    reader: dict[str, object] | None = None if args.binary is None else {
        "binary": str(args.binary), "binarySha256": str(args.binary_sha256)
    }  # fmt: skip
    plan, icon = build(args.work.resolve(), args.movie.resolve(), reader=reader)
    print(write(plan, args.movie.resolve().parent, icon))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
