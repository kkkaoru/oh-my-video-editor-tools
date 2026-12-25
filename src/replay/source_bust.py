"""A wide source recomposed for the portrait canvas: its centre above the character's bust.

Applied when the recording's ``video-config.json`` orientation asks for the bust layout
(``{"aspect": [9, 16], "follow": "bust", "inset": [x, y, width, height]}``, written by the intake
after ``replay.character_bust`` measured the character's window). The picture is the source's
centre at 9:16, scaled to the 1080x1920 canvas, with the character cut out of that window and
scaled onto the bottom centre: the same composition ``replay.vertical_excerpt`` makes of a finished
delivery, so a recording taken this way and an excerpt cut from one share one framing.

The cut-out is Apple Vision's foreground instance mask (the ``foreground-matte`` tool of the native
package), one mask per sampled instant of the window, held until the next: the character's own
window also carries the stream's chat column and frame art beside her, and a rectangular panel put
that beside her on the portrait canvas. The mask is a measurement of each frame, so a gesture keeps
its shape; the masks are only as dense as ``MATTE_RATE``, which the silhouette's own motion needs
and nothing finer.

The window's scale is the excerpt's own (the canvas width over the centre crop) unless the
character is larger than the reference's: the panel is then held to ``PANEL_SHARE`` of the canvas
width and ``PANEL_HEIGHT_SHARE`` of its height, so a character filling the corner does not cover
the picture it is meant to sit under.

Audio, clocks and captions stay bound to the prepared copy, so a window changed later only changes
the picture: ``relaid`` makes another copy with the same frames for the composition to read.

Every frame keeps its PTS; video is HEVC as in ``source_decodable``, audio is copied or made ALAC
as there. No ``+faststart``: only local tools read this copy.
"""

import functools
import hashlib
import json
import math
import os
import subprocess
import time
from dataclasses import dataclass
from fractions import Fraction
from pathlib import Path

from replay import (
    caption_safe_zone,
    face_columns_sr,
    source_bust_sr,
    source_matte_local,
    source_matte_remote,
    video_config,
)
from replay import source_decodable as decodable
from replay.core import ReplayError
from replay.recordings import record
from replay.repository import root as checkout_root
from replay.source_lead_in import BITRATE, COLOUR, sha256, video_pts, video_stream
from replay.vertical_excerpt import CANVAS, even

DIRECTORY = "source-bust"
RECORD = "bust.json"
# The copy's own pixels: a version bump here says an existing copy must be remade. Adding the
# separated layers beside it does not change the copy, so they are versioned apart.
CODE_VERSION = "bust-v14"
LAYERS_VERSION = "layers-v1"
# The layers kept apart beside the copy: the picture behind her, her cut-out without the picture,
# the mask that cuts her out, and the record that says where each one goes.
LAYERS = "layers"
LAYERS_RECORD = "layers.json"
LAYER_BACKGROUND = "background.mp4"
LAYER_CHARACTER = "character.mp4"
LAYER_ALPHA = "character-alpha.mp4"
# The cut-out and its mask are the panel alone, so their bitrate is the copy's scaled by the share
# of the canvas the panel covers.
PANEL_BITRATE_SHARE = 0.35
IDENTITY = ("source", "sourceSize", "sourceSHA256", "window", "picture", "matte", "codeVersion",
            "fitted", "fill", "output")  # fmt: skip
# The panel's largest size on the canvas, as shares of its width and height.
PANEL_SHARE = 0.62
PANEL_HEIGHT_SHARE = 0.46
# Default game-screen layout (``picture: "screen"``, user 2026-12-14): the bust character fills
# the bottom half of the portrait canvas (visible height 50%), enhanced to high quality before
# compositing, with the full-width game screen placed above her below the top title margin.
SCREEN_PANEL_HEIGHT_SHARE = 0.50
# The screen band starts at the top of the caption safe zone and ends at the middle of the canvas,
# clear of the enlarged character below it (user, 2026-12-19).
SCREEN_TOP_MARGIN = caption_safe_zone.VERTICAL
# The screen band is cut short so the bottom-right character is never drawn twice: the cut keeps
# the largest of these parts of the measured picture (user, 2026-12-19).
MIN_SHORT_SHARE = 0.25
# Share of the panel that hangs past the canvas's bottom edge. A bust window is measured from her
# face, so its last tenth is the page she stands on — a decorated page's border, or the table under
# her — and a panel flush with the edge would draw that band across the whole canvas.
OVERHANG = 0.10
ASPECT = (9, 16)
# Masks per second of source: the silhouette moves far slower than the picture, and every mask is
# one Vision pass over one decoded frame.
MATTE_RATE = 5
# How much of a bust window's height the matte reads above it, so a silhouette that crosses the
# window's top edge is not cut flat.
HEADROOM_SHARE = 0.25
# How much of a bust window's width the matte reads to its left, so the corner character's hair
# is measured whole: the top screen band is cut at the silhouette's left edge (user, 2026-12-19).
SIDE_SHARE = 0.75
# The page's rows the picture measurement may report at its bottom edge, and how close to the
# page's colour a row has to be to be one of them.
PAGE_ROWS = 8
# How many columns a row is sampled at when the page's rows are measured, and how far along the
# line from the picture's colour to the page's a row has to be to count as the page.
ROW_SAMPLES = 64
PAGE_SHARE = 0.5
# A line at the copy's bottom edge is much brighter than the frame above it and flatter than it.
LINE_BRIGHTNESS = 1.6
LINE_OFFSET = 12.0
LINE_FLATNESS = 0.6
MATTE = "foreground-matte"
PICTURE = "source-picture"
# What fills the canvas above and below the picture when it is fitted rather than cropped
# (``picture: "screen"``): the picture itself, blurred. The fill is made at a quarter of the
# canvas and scaled back up, which is where the blur comes from: a heavy Gaussian at full size
# costs as much as the copy's own encode.
BLUR_DIVISOR = 4
BLUR_SIGMA = 12
FILL = "blur"
SCREEN = "screen"
MASKS = "masks"
MASKS_BOUNDS = "masks-bounds.json"
# The shared model service stops answering after about ten thousand masks. A run that stops is
# restarted this many times before the copy gives up, resuming from the masks it already wrote.
RESTARTS = 4
# Runs of one recording read at once: one run reads about four masks a second whatever the others
# do, so the stretches share the machine's cores instead of waiting for one another.
MOST_RUNS = 8
# A stretch that reads for longer than this is a stuck run, not a slow one.
SPAN_SECONDS = 6 * 60 * 60
RESTART_PAUSE = 12.0
MASKS_RECORD = "masks.json"


@dataclass(frozen=True, slots=True)
class Placement:
    """Where the source's picture and its character's window land on the portrait canvas."""

    crop: tuple[int, int, int, int]  # x, y, width, height of the picture's 9:16 crop
    inset: tuple[int, int, int, int]  # x, y, width, height of the framed character
    window: tuple[int, int, int, int]  # the measured window the character sits inside
    placed: tuple[int, int, int, int]  # x, y, width, height on the canvas
    # Where the picture lands on the canvas and what is left above and below it: the bars a fitted
    # picture sits between, all zero when the crop fills the canvas.
    picture: tuple[int, int, int, int] = (0, 0, 0, 0)
    bars: tuple[int, int] = (0, 0)


def fits(edit_root: Path) -> bool:
    """Whether the picture is fitted with bars above and below instead of cropped to 9:16.

    The default keeps the largest 9:16 crop of the measured picture. ``"picture": "screen"`` keeps
    the whole measured rectangle: the game screen itself, uncropped, at the canvas width, with
    ``BARS`` filling the canvas above and below it.
    """
    present, orientation = video_config.setting(edit_root, "orientation")
    if not present or not isinstance(orientation, dict):
        return False
    return orientation.get("picture") == SCREEN


def intent(edit_root: Path) -> tuple[int, int, int, int] | None:
    """The recording's measured character window, or None for any other orientation."""
    present, orientation = video_config.setting(edit_root, "orientation")
    if not present or not isinstance(orientation, dict) or orientation.get("follow") != "bust":
        return None
    inset = orientation.get("inset")
    if not isinstance(inset, list) or len(inset) != 4:
        raise ReplayError(
            "A bust orientation needs the window the intake measured:"
            ' {"aspect": [9, 16], "follow": "bust", "inset": [x, y, width, height]}'
        )
    x, y, width, height = (int(str(value)) for value in inset)
    return (x, y, width, height)


def headroom(
    picture: tuple[int, int, int, int], inset: tuple[int, int, int, int]
) -> tuple[int, int, int, int]:
    """The window the matte reads: `inset` raised to take in what reaches above her face.

    A bust window is measured from her face, so hair, ears and a ribbon's loop cross its top edge:
    a mask that stops at the edge cuts them flat, and the panel draws that cut. The room above the
    window inside the picture bounds how far it can be raised.
    """
    x, y, width, height = inset
    room = y - picture[1]
    raise_by = min(round(height * HEADROOM_SHARE), room)
    # The mask movie encodes yuv420p, which needs even dimensions; one pixel more or less of
    # headroom keeps the raised window even without moving its bottom edge.
    if (height + raise_by) % 2 and raise_by < room:
        raise_by += 1
    if (height + raise_by) % 2:
        raise_by -= 1
    if raise_by < 2:
        return (x, y, even(width), even(height))
    return (x, y - raise_by, even(width), height + raise_by)


def reading_window(
    picture: tuple[int, int, int, int], inset: tuple[int, int, int, int]
) -> tuple[int, int, int, int]:
    """The window the matte reads: ``inset`` raised for headroom and widened to the left.

    The top screen band is cut at the measured silhouette's left edge so the corner character is
    never drawn twice. A window measured from her face can start inside her hair, which would put
    that edge inside her and leave part of her in the band; reading to the left inside the picture
    measures her whole silhouette. Her right side sits at the frame edge in the corner layout, so
    the window is not widened there."""
    x, y, width, height = headroom(picture, inset)
    room = x - picture[0]
    extra = min(round(inset[2] * SIDE_SHARE), room)
    if (width + extra) % 2 and extra < room:
        extra += 1
    if (width + extra) % 2:
        extra -= 1
    if extra < 2:
        return (x, y, width, height)
    return (x - extra, y, width + extra, height)


def inside(
    picture: tuple[int, int, int, int], aspect: tuple[int, int]
) -> tuple[int, int, int, int]:
    """The largest `aspect` rectangle centred in `picture`, as x, y, width, height."""
    x, y, width, height = picture
    aspect_width, aspect_height = aspect
    crop_height = even(height)
    crop_width = even(crop_height * aspect_width / aspect_height)
    if crop_width > width:
        crop_width = even(width)
        crop_height = even(crop_width * aspect_height / aspect_width)
    if crop_width < 2 or crop_height < 2:
        raise ReplayError("The picture is too small for the portrait canvas")
    return (
        even(x + (width - crop_width) / 2),
        even(y + (height - crop_height) / 2),
        crop_width,
        crop_height,
    )


def placement(
    picture: tuple[int, int, int, int],
    size: tuple[int, int],
    inset: tuple[int, int, int, int],
    box: tuple[int, int, int, int] | None = None,
    *,
    screen: bool = False,
    center_x: int | None = None,
) -> Placement:
    """The picture's 9:16 crop and the character's place on the canvas, from the source's size.

    ``screen`` keeps the measured rectangle whole instead of cropping it to 9:16: it is fitted to
    the canvas width and centred, and ``BARS`` fill the canvas above and below it. The character
    is then framed by the canvas rather than by the picture's scale, so she keeps the size she has
    in the crop layout whatever shape the game screen is.

    ``box`` is where her silhouette actually is inside ``inset``, measured from the masks. A window
    is measured from her face, so it carries margin on every side; framing the panel by the window
    would leave her small in the middle of the canvas, while the box makes her span it the same way
    in every recording. Without a box the window itself is framed.

    """
    width, height = size
    x, y, inset_width, inset_height = inset
    window_x, window_y, window_width, window_height = inset
    if x < 0 or y < 0 or inset_width < 2 or inset_height < 2:
        raise ReplayError("The bust window is not inside the source frame")
    if x + inset_width > width or y + inset_height > height:
        raise ReplayError("The bust window lies outside the source frame")
    box_left: int | None = None
    silhouette_center: int | None = None
    if box is not None:
        box_x, box_y, box_width, box_height = box
        box_left = box_x
        if (
            box_width < 2
            or box_height < 2
            or box_x < 0
            or box_y < 0
            or box_x + box_width > inset_width
            or box_y + box_height > inset_height
        ):
            raise ReplayError("The measured character does not fit her window")
        if center_x is not None:
            if not 0 <= center_x <= inset_width:
                raise ReplayError("The measured character's centre is outside her window")
            silhouette_center = center_x - box_x
        x, y, inset_width, inset_height = (
            x + box_x,
            y + box_y,
            even(box_width),
            even(box_height),
        )
    if (
        picture[0] < 0
        or picture[1] < 0
        or picture[2] < 2
        or picture[3] < 2
        or picture[0] + picture[2] > width
        or picture[1] + picture[3] > height
    ):
        raise ReplayError("The measured picture is not inside the source frame")
    crop = (
        (even(picture[0]), even(picture[1]), even(picture[2]), even(picture[3]))
        if screen
        else inside(picture, ASPECT)
    )
    if screen:
        if box_left == 0:
            raise ReplayError(
                "The measured character reaches the reading window's left edge, so the top screen"
                " band cannot be cut clear of her: the window needs more room to her left"
            )
        # Game-screen default layout (user, 2026-12-19): the bottom-right character's own corner
        # is enlarged to fill the bottom half of the canvas, and the game screen — cut short to
        # exclude her corner — sits at the top over the blurred background.
        crop = shortened(crop, (x, y, inset_width, inset_height))
        if (
            crop[0] < x + inset_width
            and x < crop[0] + crop[2]
            and crop[1] < y + inset_height
            and y < crop[1] + crop[3]
        ):
            raise ReplayError(
                "The top screen band still overlaps the bottom-right character: the cut has to"
                " exclude her corner"
            )
        target_height = (SCREEN_PANEL_HEIGHT_SHARE * CANVAS[1]) / (1.0 - OVERHANG)
        # Framed by height alone: a narrower silhouette never scales past the middle line, so she
        # always starts at y=960 as in the approved preview (user, 2026-12-19).
        scale = target_height / inset_height
    else:
        # The excerpt's scale, held to the panel's largest share of the canvas.
        scale = min(
            PANEL_SHARE * CANVAS[0] / inset_width,
            PANEL_HEIGHT_SHARE * CANVAS[1] / inset_height,
            CANVAS[0] / crop[2],
        )
    placed_width, placed_height = even(inset_width * scale), even(inset_height * scale)
    # The cut-out keeps her own silhouette, so it sits flush with the canvas edge she is cut by
    # (the excerpt's 48-pixel margin is what a rectangular panel needed under its border). The
    # window's last rows are the page she stands on, so the panel starts a little below the edge:
    # what hangs past the canvas is that page, not her.
    overhang = round(placed_height * OVERHANG)
    if placed_height > CANVAS[1]:
        raise ReplayError("The bust window is too large for the bottom of the portrait canvas")
    if not screen and placed_height > CANVAS[1] // 2:
        raise ReplayError("The bust window is too large for the bottom of the portrait canvas")
    placed_y = CANVAS[1] - placed_height + overhang
    if screen:
        placed_y = max(0, min(placed_y, CANVAS[1] // 2))
    # Centre her measured silhouette, not her clipped box: the corner layout cuts her at the
    # source's right edge, so centring the box leaves her visibly right of the canvas centre.
    placed_x = even((CANVAS[0] - placed_width) / 2)
    if silhouette_center is not None:
        placed_x = even(CANVAS[0] / 2 - silhouette_center * placed_width / max(inset_width, 1))
    placed_rect = (placed_x, placed_y, placed_width, placed_height)
    fitted = fitted_picture(crop, above_y=placed_y) if screen else (0, 0, CANVAS[0], CANVAS[1])
    if screen:
        band_top = screen_band_top()
        if fitted[1] < band_top:
            raise ReplayError(
                f"The top screen band starts at {fitted[1]}, inside the upper safe zone"
                f" ({band_top})"
            )
        if (
            fitted[0] < placed_rect[0] + placed_rect[2]
            and placed_rect[0] < fitted[0] + fitted[2]
            and fitted[1] < placed_y + placed_height
            and placed_y < fitted[1] + fitted[3]
        ):
            raise ReplayError("The top screen band overlaps the bottom-right character")
    return Placement(
        crop=crop,
        inset=(x, y, inset_width, inset_height),
        placed=placed_rect,
        window=(window_x, window_y, window_width, window_height),
        picture=fitted,
        bars=(fitted[1], CANVAS[1] - fitted[1] - fitted[3]) if screen else (0, 0),
    )  # fmt: skip


def shortened(
    picture: tuple[int, int, int, int], character: tuple[int, int, int, int]
) -> tuple[int, int, int, int]:
    """The picture cut short so the bottom-right ``character`` box is not drawn inside it.

    A recording lays the character over the game screen's bottom-right corner. The canvas carries
    her in its own bottom half, so the screen band must not show her again: the picture is cut
    on its right at her left edge, or on its bottom at her top edge, or both, whichever part is
    largest; when every cut is small the cut still excludes her corner (user, 2026-12-19)."""
    px, py, pw, ph = picture
    cx, cy, cw, ch = character
    if cw < 2 or ch < 2 or cx >= px + pw or cy >= py + ph:
        return picture
    # Rounded down to the even pixel: a cut rounded up would keep one column or row of her.
    right = 2 * (min(pw, max(0, cx - px)) // 2)
    bottom = 2 * (min(ph, max(0, cy - py)) // 2)
    candidates = [
        rect
        for rect in (
            (px, py, right, ph) if right >= 2 else None,
            (px, py, pw, bottom) if bottom >= 2 else None,
            (px, py, right, bottom) if right >= 2 and bottom >= 2 else None,
        )
        if rect is not None
    ]
    if not candidates:
        return picture
    best = max(candidates, key=lambda rect: rect[2] * rect[3])
    if best[2] * best[3] < MIN_SHORT_SHARE * pw * ph:
        # The corner cannot be cut off without losing the screen: keep the widest part that does.
        best = max(candidates, key=lambda rect: rect[2] * rect[3])
    return best


def screen_band_top() -> int:
    """The top of the upper caption safe zone, where the top screen band begins."""
    return round(CANVAS[1] * SCREEN_TOP_MARGIN)


def fitted_picture(
    crop: tuple[int, int, int, int], *, above_y: int | None = None
) -> tuple[int, int, int, int]:
    """The canvas rectangle a whole measured picture fills: full canvas width, placed at the top
    of the upper safe zone when ``above_y`` is given (the character's top), so it stays below
    the safe zone and above her, or centred vertically otherwise."""
    _, _, crop_width, crop_height = crop
    if above_y is None:
        scale = min(CANVAS[0] / crop_width, CANVAS[1] / crop_height)
        placed_width, placed_height = even(crop_width * scale), even(crop_height * scale)
        placed_y = even((CANVAS[1] - placed_height) / 2)
    else:
        top_margin = screen_band_top()
        scale = min(CANVAS[0] / crop_width, max(0, above_y - top_margin) / crop_height)
        # Rounded down to the even pixel: a band rounded up would cross into the character's top.
        placed_width = 2 * int(crop_width * scale / 2)
        placed_height = 2 * int(crop_height * scale / 2)
        placed_y = top_margin
    return (
        even((CANVAS[0] - placed_width) / 2),
        placed_y,
        placed_width,
        placed_height,
    )


def ending(frames: int | None) -> str:
    """The trim that stops the resampled masks at the source's last frame, or nothing."""
    return "" if frames is None else f"trim=end_frame={int(frames)},"


def background(shape: Placement) -> str:
    """The picture on the canvas: the crop filling it, or the whole screen over a blurred copy.

    The room the fitted picture leaves above and below is the picture itself, enlarged to the
    canvas and blurred, so the canvas is never a flat bar (user, 2026-12-05)."""
    crop_x, crop_y, crop_w, crop_h = shape.crop
    placed_x, placed_y, placed_w, placed_h = shape.picture
    cropped = f"crop={crop_w}:{crop_h}:{crop_x}:{crop_y}"
    if shape.bars == (0, 0) and shape.picture == (0, 0, CANVAS[0], CANVAS[1]):
        return f"{cropped},scale={CANVAS[0]}:{CANVAS[1]}:flags=lanczos,setsar=1"
    fill_w, fill_h = even(CANVAS[0] / BLUR_DIVISOR), even(CANVAS[1] / BLUR_DIVISOR)
    return (
        f"{cropped},split=2[sharp][fill];"
        f"[fill]scale={fill_w}:{fill_h}:force_original_aspect_ratio=increase,"
        f"crop={fill_w}:{fill_h},gblur=sigma={BLUR_SIGMA},"
        f"scale={CANVAS[0]}:{CANVAS[1]}:flags=bicubic,setsar=1[blurred];"
        f"[sharp]scale={placed_w}:{placed_h}:flags=lanczos,setsar=1[main];"
        f"[blurred][main]overlay={placed_x}:{placed_y}"
    )


def graph(
    shape: Placement,
    fps: str,
    *,
    frames: int | None = None,
    enhanced_character: bool = False,
) -> str:
    """The filter graph: the picture/background, the cut-out character over its bottom.

    When ``enhanced_character`` is true, input ``[2:v]`` supplies the pre-enhanced character crop
    (from ``replay.source_bust_sr``) at ``placed_w x placed_h`` instead of Lanczos-scaling from
    ``[0:v]``.

    The masks arrive at ``MATTE_RATE`` per second and are resampled to the source's own ``fps``
    before they are merged as the window's alpha, so a mask is held until the next one rather than
    drifting. ``frames`` is the source's own frame count: the masks' last frame covers the whole
    of the source's final ``1/MATTE_RATE`` seconds, so resampled they can outlast it, and an
    overlay whose second input is longer than the first repeats the first's last frame to the end
    of the second — one or two frames the source never had."""
    x, y, width, height = shape.inset
    placed_x, placed_y, placed_w, placed_h = shape.placed
    # The masks cover the measured window; the panel frames her silhouette inside it.
    mask_x, mask_y = x - shape.window[0], y - shape.window[1]
    if enhanced_character:
        prefix = (
            f"[0:v]{background(shape)}[bg];"
            f"[2:v]scale={placed_w}:{placed_h}:flags=lanczos,setsar=1,"
            f"{ending(frames)}setpts=PTS-STARTPTS[window];"
        )
    else:
        prefix = (
            f"[0:v]split=2[a][b];"
            f"[a]{background(shape)}[bg];"
            f"[b]crop={width}:{height}:{x}:{y},"
            f"scale={placed_w}:{placed_h}:flags=lanczos,setsar=1[window];"
        )
    return (
        f"{prefix}"
        f"[1:v]format=gray,crop={width}:{height}:{mask_x}:{mask_y},"
        f"scale={placed_w}:{placed_h}:flags=bicubic,lut=y='if(gte(val,128),255,0)',"
        f"fps={fps},{ending(frames)}setpts=PTS-STARTPTS[mask];"
        f"[window][mask]alphamerge[cut];"
        f"[bg][cut]overlay={placed_x}:{placed_y}:eof_action=repeat,format=yuv420p[v]"
    )


def layers_graph(
    shape: Placement,
    fps: str,
    *,
    composite: bool = True,
    frames: int | None = None,
    enhanced_character: bool = False,
) -> str:
    """The same composition as ``graph``, but with each part left on its own output.

    ``[bg]`` is the picture the canvas is filled with, ``[char]`` her cut-out over black at the
    panel's size, and ``[alpha]`` the grey mask that cuts her out. A viewer lays the two over each
    other; ``composite`` adds the copy the pipeline reads, so both stay in step."""
    x, y, width, height = shape.inset
    placed_x, placed_y, placed_w, placed_h = shape.placed
    mask_x, mask_y = x - shape.window[0], y - shape.window[1]
    if enhanced_character:
        source_split = ""
        picture = f"[0:v]{background(shape)}"
        window = (
            f"[2:v]scale={placed_w}:{placed_h}:flags=lanczos,setsar=1,"
            f"{ending(frames)}setpts=PTS-STARTPTS[window];"
        )
    else:
        source_split = "[0:v]split=2[a][b];"
        picture = f"[a]{background(shape)}"
        window = (
            f"[b]crop={width}:{height}:{x}:{y},"
            f"scale={placed_w}:{placed_h}:flags=lanczos,setsar=1[window];"
        )
    mask = (
        f"[1:v]format=gray,crop={width}:{height}:{mask_x}:{mask_y},"
        f"scale={placed_w}:{placed_h}:flags=bicubic,lut=y='if(gte(val,128),255,0)',"
        f"fps={fps},{ending(frames)}setpts=PTS-STARTPTS,format=gray[mask];"
    )
    if not composite:
        return (
            f"{source_split}"
            f"{picture}[bg];"
            f"{window}"
            f"{mask}"
            f"[mask]split=2[alpha][maskmix];"
            f"[window][maskmix]alphamerge[cut];"
            f"[cut]format=yuv420p[char]"
        )
    return (
        f"{source_split}"
        f"{picture}[bga];"
        f"[bga]split=2[bg][bgmix];"
        f"{window}"
        f"{mask}"
        f"[mask]split=2[alpha][maskmix];"
        f"[window][maskmix]alphamerge[cut];"
        f"[cut]split=2[charmix][cutmix];"
        f"[charmix]format=yuv420p[char];"
        f"[bgmix][cutmix]overlay={placed_x}:{placed_y}:eof_action=repeat,format=yuv420p[v]"
    )


def masks_input(masks: Path, rate: int) -> list[str]:
    """FFmpeg input arguments for either a single matte movie (``masks.mp4``) or a PNG directory."""
    if masks.is_file():
        return ["-i", str(masks)]
    return ["-framerate", str(rate), "-start_number", "0", "-i", str(masks / "mask-%05d.png")]


@functools.lru_cache(maxsize=4)
def hardware_hevc_available(ffmpeg: str) -> bool:
    """Whether hardware ``hevc_videotoolbox`` can open a compression session right now."""
    try:
        result = subprocess.run(
            [
                ffmpeg,
                "-v",
                "error",
                "-nostdin",
                "-f",
                "lavfi",
                "-i",
                "color=c=black:s=64x64:r=30:d=0.1",
                "-frames:v",
                "1",
                "-c:v",
                "hevc_videotoolbox",
                "-b:v",
                "2M",
                "-f",
                "null",
                "-",
            ],
            capture_output=True,
            check=False,
            stdin=subprocess.DEVNULL,
            timeout=15,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return result.returncode == 0


def video_encoder(ffmpeg: str, bitrate: str) -> list[str]:
    """Hardware HEVC when VideoToolbox is available, else fast QuickTime-compatible libx264."""
    if hardware_hevc_available(ffmpeg):
        return ["-c:v", "hevc_videotoolbox", "-b:v", bitrate, "-tag:v", "hvc1"]
    return [
        "-c:v",
        "libx264",
        "-crf",
        "16",
        "-preset",
        "veryfast",
        "-pix_fmt",
        "yuv420p",
        "-tag:v",
        "avc1",
    ]


def render_command(
    source: Path,
    output: Path,
    shape: Placement,
    stream: dict[str, object],
    audio: dict[str, object],
    *,
    ffmpeg: str,
    masks: Path,
    rate: int = MATTE_RATE,
    frames: int | None = None,
    character: Path | None = None,
) -> list[str]:
    colour = [
        argument
        for key, option in COLOUR
        if isinstance(stream.get(key), str) and stream[key] != "unknown"
        for argument in (option, str(stream[key]))
    ]
    audio_codec = (
        ["-c:a", "copy"]
        if audio.get("codec_name") in decodable.AUDIO_CODECS
        else ["-c:a", "alac", "-sample_fmt", "s32p"]
    )
    return [
        ffmpeg, "-v", "error", "-nostdin", "-i", str(source),
        *masks_input(masks, rate),
        *(["-i", str(character)] if character is not None else []),
        "-filter_complex",
        graph(
            shape,
            str(stream["r_frame_rate"]),
            frames=frames,
            enhanced_character=character is not None,
        ),
        "-map", "[v]", "-map", "0:a", "-fps_mode", "passthrough",
        "-enc_time_base", str(Fraction(str(stream["time_base"]))),
        *video_encoder(ffmpeg, BITRATE),
        *colour, *audio_codec, str(output),
    ]  # fmt: skip


def scaled_bitrate(bitrate: str, share: float) -> str:
    """Scale an FFmpeg bitrate literal (``10M`` or ``10000k``) to kilobits per second."""
    if bitrate.endswith("M"):
        return f"{float(bitrate[:-1]) * 1000 * share:.0f}k"
    if bitrate.endswith("k"):
        return f"{float(bitrate[:-1]) * share:.0f}k"
    return bitrate


def layers_command(
    source: Path,
    directory: Path,
    shape: Placement,
    stream: dict[str, object],
    audio: dict[str, object],
    *,
    ffmpeg: str,
    masks: Path,
    copy: Path | None,
    rate: int = MATTE_RATE,
    frames: int | None = None,
    character: Path | None = None,
) -> list[str]:
    """The copy, its two layers and the mask, all from one decode of the source.

    Without ``copy`` only the layers are written: a recording whose stages already ran keeps the
    copy it has."""
    colour = [
        argument
        for key, option in COLOUR
        if isinstance(stream.get(key), str) and stream[key] != "unknown"
        for argument in (option, str(stream[key]))
    ]
    audio_codec = (
        ["-c:a", "copy"]
        if audio.get("codec_name") in decodable.AUDIO_CODECS
        else ["-c:a", "alac", "-sample_fmt", "s32p"]
    )
    frame_rate = str(stream["r_frame_rate"])
    time_base = str(Fraction(str(stream["time_base"])))
    timing = ["-fps_mode", "passthrough", "-enc_time_base", time_base]
    panel = scaled_bitrate(BITRATE, PANEL_BITRATE_SHARE)
    return [
        ffmpeg, "-v", "error", "-nostdin", "-i", str(source),
        *masks_input(masks, rate),
        *(["-i", str(character)] if character is not None else []),
        "-filter_complex",
        layers_graph(
            shape,
            frame_rate,
            composite=copy is not None,
            frames=frames,
            enhanced_character=character is not None,
        ),
        *(
            ["-map", "[v]", "-map", "0:a", *timing,
             *video_encoder(ffmpeg, BITRATE),
             *colour, *audio_codec, str(copy)]  # fmt: skip
            if copy is not None
            else []
        ),
        "-map", "[bg]", *timing,
        *video_encoder(ffmpeg, BITRATE),
        *colour, str(directory / LAYER_BACKGROUND),
        "-map", "[char]", *timing,
        *video_encoder(ffmpeg, panel),
        *colour, str(directory / LAYER_CHARACTER),
        "-map", "[alpha]", *timing,
        *video_encoder(ffmpeg, "2500k"),
        "-pix_fmt", "yuv420p", str(directory / LAYER_ALPHA),
    ]  # fmt: skip


def layers_record(shape: Placement, stream: dict[str, object]) -> dict[str, object]:
    """What a viewer reads to lay the two over each other on the canvas."""
    placed_x, placed_y, placed_w, placed_h = shape.placed
    return {
        "version": 1,
        "codeVersion": LAYERS_VERSION,
        "canvas": [CANVAS[0], CANVAS[1]],
        "rate": str(stream["r_frame_rate"]),
        "audio": LAYER_BACKGROUND,
        "layers": [
            {
                "role": "background",
                "path": LAYER_BACKGROUND,
                "offset": [0, 0],
                "size": [CANVAS[0], CANVAS[1]],
            },
            {
                "role": "character",
                "path": LAYER_CHARACTER,
                "alpha": LAYER_ALPHA,
                "offset": [placed_x, placed_y],
                "size": [placed_w, placed_h],
            },
        ],
    }


def matte_tool(native: str) -> str:
    """The native package's foreground-matte tool, beside the native binary the pipeline pins."""
    tool = Path(native).parent / MATTE
    if not tool.is_file():
        raise ReplayError(
            f"The native package's {MATTE} is not beside {native}; build it with"
            " bash scripts/native-swift.sh build -c release"
        )
    return str(tool)


def picture_tool(native: str) -> str:
    """The native package's source-picture tool, beside the native binary the pipeline pins."""
    tool = Path(native).parent / PICTURE
    if not tool.is_file():
        raise ReplayError(
            f"The native package's {PICTURE} is not beside {native}; build it with"
            " bash scripts/native-swift.sh build -c release"
        )
    return str(tool)


def picture_for(source: Path, directory: Path, *, tool: str) -> tuple[int, int, int, int]:
    """The source's picture rectangle: the game the portrait canvas carries, not its page."""
    request = directory / "picture-request.json"
    request.write_text(json.dumps({"path": str(source.resolve())}), encoding="utf-8")
    try:
        result = subprocess.run(
            [tool, str(request)],
            capture_output=True,
            text=True,
            check=True,
            stdin=subprocess.DEVNULL,
        )
    finally:
        request.unlink(missing_ok=True)
    found = record(json.loads(result.stdout)).get("rect")
    if not isinstance(found, list) or len(found) != 4:
        raise ReplayError("The picture measurement returned no rectangle")
    return (int(str(found[0])), int(str(found[1])), int(str(found[2])), int(str(found[3])))


Colour = tuple[float, float, float]


def row_means(rows: list[list[Colour]]) -> list[Colour]:
    """Each row's average colour across its width."""
    return [
        (
            sum(pixel[0] for pixel in row) / len(row),
            sum(pixel[1] for pixel in row) / len(row),
            sum(pixel[2] for pixel in row) / len(row),
        )
        for row in rows
    ]


def row_spread(rows: list[list[Colour]]) -> list[float]:
    """Each row's brightness spread across its width: a page is flat, a game's picture is not."""
    return [
        max(sum(pixel) / 3 for pixel in row) - min(sum(pixel) / 3 for pixel in row) for row in rows
    ]


def row_flatness(rows: list[list[Colour]]) -> list[float]:
    """Each row's brightness range between its 10th and 90th percentile: a page is flat."""
    flat: list[float] = []
    for row in rows:
        values = sorted(sum(pixel) / 3 for pixel in row)
        count = len(values)
        flat.append(values[int(count * 0.9)] - values[int(count * 0.1)])
    return flat


def row_stats(rows: list[list[Colour]]) -> tuple[Colour, float]:
    """The mean colour and flatness of a block of rows."""
    means = row_means(rows)
    count = max(1, len(means))
    mean: Colour = (
        sum(row[0] for row in means) / count,
        sum(row[1] for row in means) / count,
        sum(row[2] for row in means) / count,
    )
    return mean, sum(row_flatness(rows)) / count


def page_edges(rows: list[list[Colour]], outer: list[list[Colour]]) -> tuple[int, int]:
    """The page's rows at the picture's top and bottom edges: ``(top, bottom)``.

    The page is the frame the game is drawn on, and the rectangle a change measurement reports
    reaches rows into it — at the top as well as the bottom (c0004, 2026-12-19). The page's own
    rows beside the picture say what it looks like: a row is page when its colour is closer to
    the page's than to the picture's middle and it is as flat as the page is. The picture is
    the longest run of rows that are not page, read against its own middle because its edge
    rows can be page throughout.
    """
    height = len(rows)
    if height < 8 or not outer:
        return 0, 0
    picture_mean, picture_flat = row_stats(rows[height // 4 : height // 4 + max(8, height // 2)])
    page_mean, page_flat = row_stats(outer)
    axis = [page_mean[channel] - picture_mean[channel] for channel in range(3)]
    length = sum(value * value for value in axis)
    if length < 400:
        return 0, 0
    limit = page_flat + 0.35 * (picture_flat - page_flat)
    means = row_means(rows)
    flat = row_flatness(rows)
    start = stop = 0
    run = 0
    for index in range(height):
        offset = [means[index][channel] - picture_mean[channel] for channel in range(3)]
        share = sum(offset[channel] * axis[channel] for channel in range(3)) / length
        page_like = share >= PAGE_SHARE and flat[index] <= limit
        run = 0 if page_like else run + 1
        if run > stop - start:
            start, stop = index + 1 - run, index + 1
    if stop - start < height // 2:
        return 0, 0
    top = start if start >= 3 else 0
    bottom = height - stop if height - stop >= 3 else 0
    if top + bottom > height // 2:
        return 0, 0
    return top, bottom


def probe_rows(
    source: Path,
    x: int,
    y: int,
    width: int,
    count: int,
    *,
    ffmpeg: str,
    seconds: float,
) -> list[list[Colour]]:
    """``count`` rows of ``source`` from (x, y), each sampled at ``ROW_SAMPLES`` columns."""
    result = subprocess.run(
        [
            ffmpeg, "-v", "error", "-nostdin", "-ss", str(seconds), "-i", str(source),
            "-vf", f"crop={even(width)}:{count}:{even(x)}:{even(y)},"
            f"scale={ROW_SAMPLES}:{count}:flags=area",
            "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "-",
        ],
        capture_output=True,
        check=True,
    )  # fmt: skip
    data = result.stdout
    return [
        [
            (
                float(data[offset + column * 3]),
                float(data[offset + column * 3 + 1]),
                float(data[offset + column * 3 + 2]),
            )
            for column in range(ROW_SAMPLES)
        ]
        for offset in range(0, len(data), ROW_SAMPLES * 3)
    ]


def trimmed_picture(
    source: Path,
    picture: tuple[int, int, int, int],
    *,
    ffmpeg: str,
    frame_height: int,
    seconds: float = 1.0,
) -> tuple[int, int, int, int]:
    """The picture without the page rows above and below it."""
    x, y, width, height = picture
    if y < 1 or frame_height <= y + height:
        return picture
    rows = probe_rows(source, x, y, width, height, ffmpeg=ffmpeg, seconds=seconds)
    outer = probe_rows(source, x, 0, width, y, ffmpeg=ffmpeg, seconds=seconds)
    outer += probe_rows(
        source, x, y + height, width, frame_height - y - height, ffmpeg=ffmpeg, seconds=seconds
    )
    if len(rows) != height or not outer:
        return picture
    top, bottom = page_edges(rows, outer)
    return (x, even(y + top), width, even(height - top - bottom))


def bottom_line(
    output: Path,
    *,
    ffmpeg: str,
    panel: tuple[int, int, int, int],
    probe: int = 16,
    above: int = 24,
) -> int:
    """How many rows at the copy's bottom edge are a line rather than the picture.

    The background carries the game's picture beside her panel, so a band that runs along the
    copy's bottom edge — the page's own rows scaled with it — shows as a bright, flat strip at
    both sides of her. The rows `above` it are the frame it would sit on: a row is a line when it
    is much brighter than those and flatter than they are.
    """
    x, _, width, _ = panel
    left, right = min(x, CANVAS[0] - x - width), max(0, min(x, CANVAS[0] - x - width))
    columns = min(left, right)
    if columns < 8:
        return 0
    result = subprocess.run(
        [
            ffmpeg, "-v", "error", "-nostdin", "-sseof", "-0.5", "-i", str(output),
            "-vf", f"crop={CANVAS[0]}:{probe + above}:0:{CANVAS[1] - probe - above},"
            f"scale={ROW_SAMPLES}:{probe + above}:flags=area",
            "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "-",
        ],
        capture_output=True,
        check=True,
    )  # fmt: skip
    data = result.stdout
    rows: list[list[Colour]] = [
        [
            (
                float(data[offset + column * 3]),
                float(data[offset + column * 3 + 1]),
                float(data[offset + column * 3 + 2]),
            )
            for column in range(ROW_SAMPLES)
        ]
        for offset in range(0, len(data), ROW_SAMPLES * 3)
    ]
    if len(rows) != probe + above:
        return 0
    edge = max(2, ROW_SAMPLES * columns // CANVAS[0])
    sides = [row[:edge] + row[-edge:] for row in rows]
    luma = [sum(sum(pixel) / 3 for pixel in row) / len(row) for row in sides]
    # The frame above the band is the reference; the band itself is a step brighter than it and
    # runs to the copy's edge, so every row of it is brighter than the row above.
    reference = sorted(luma[:above])[above // 2]
    count = 0
    for index in range(len(rows) - 1, above - 1, -1):
        if luma[index] < reference * LINE_BRIGHTNESS + LINE_OFFSET:
            break
        if luma[index] < luma[index - 1]:
            break
        count += 1
    return count


def frame_size(source: Path, ffprobe: str) -> tuple[int, int]:
    """The source's display frame size, which bounds the picture inside it."""
    result = subprocess.run(
        [ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height",
         "-of", "json", str(source)],
        capture_output=True, text=True, check=True,
    )  # fmt: skip
    found = record(json.loads(result.stdout)).get("streams")
    if not isinstance(found, list) or not found or not isinstance(found[0], dict):
        raise ReplayError("The source reports no frame size")
    first = record(found[0])
    return (int(str(first["width"])), int(str(first["height"])))


def seconds_of(source: Path, ffprobe: str) -> float:
    """The source's duration, which is how many masks the copy needs to cover it."""
    result = subprocess.run(
        [ffprobe, "-v", "error", "-show_entries", "format=duration", "-of", "json", str(source)],
        capture_output=True,
        text=True,
        check=True,
    )
    found = record(json.loads(result.stdout)).get("format")
    if not isinstance(found, dict) or not isinstance(record(found).get("duration"), str):
        raise ReplayError("The source reports no duration")
    return float(str(record(found)["duration"]))


@dataclass(frozen=True, slots=True)
class Masks:
    """The window's masks (PNG directory or single ``masks.mp4``) and silhouette bounding box."""

    directory: Path
    bounds: tuple[int, int, int, int]  # x, y, width, height in window pixels
    rate: int = MATTE_RATE  # masks per second; anime-segmentation reads them denser
    count: int | None = None  # recorded mask count (avoids globbing when masks is a single movie)
    tool: str = MATTE
    center_x: int | None = None  # silhouette median centre in window pixels

    @property
    def cut(self) -> bool:
        """Whether her silhouette reaches the reading window's top edge, and is cut there."""
        return self.bounds[1] <= 0


def restart_service() -> None:
    """Restart the shared foreground-model service.

    The service stops answering after about ten thousand inferences — every later request is
    cancelled — and nothing in this process recovers it. The restart is passwordless by a sudoers
    entry for exactly this command, so an unattended recording heals itself instead of stopping.
    """
    subprocess.run(
        ["sudo", "-n", "/usr/bin/killall", "-9", "modelmanagerd"],
        capture_output=True,
        check=False,
        stdin=subprocess.DEVNULL,
    )
    time.sleep(RESTART_PAUSE)


def spans_of(total: int) -> list[tuple[int, int]]:
    """The stretches of the sequence read at once: the model answers several runs together.

    One run reads about four masks a second; several runs of the same recording each read at that
    rate, so the recording is split into as many stretches as the machine has cores to carry.
    """
    shares = max(1, min(MOST_RUNS, (os.cpu_count() or 2) // 2))
    shares = min(shares, total)
    size = -(-total // shares)
    return [(index, min(size, total - index)) for index in range(0, total, size)]


def missing_span(masks: Path, span: tuple[int, int]) -> tuple[int, int] | None:
    """Where a stretch still needs masks, or None when it has them all."""
    start, count = span
    made = 0
    while made < count and (masks / f"mask-{start + made:05d}.png").is_file():
        made += 1
    if made == count:
        return None
    return start + made, count - made


def read_spans(
    matte: str,
    source: Path,
    masks: Path,
    inset: tuple[int, int, int, int],
    spans: list[tuple[int, int]],
    directory: Path,
) -> list[tuple[int, int]]:
    """Read the stretches at once, each run keeping its own union beside the masks it wrote."""
    running: list[tuple[tuple[int, int], subprocess.Popen[str], Path]] = []
    for span in spans:
        needed = missing_span(masks, span)
        if needed is None:
            continue
        request = directory / f"matte-request-{span[0]:05d}.json"
        request.write_text(
            json.dumps(
                {
                    "path": str(source.resolve()),
                    "crop": {"x": inset[0], "y": inset[1], "width": inset[2], "height": inset[3]},
                    "rate": MATTE_RATE,
                    "directory": str(masks.resolve()),
                    "prefix": "mask",
                    "start": needed[0],
                    "count": needed[1],
                    "bounds": f"masks-bounds-{span[0]:05d}.json",
                }
            ),
            encoding="utf-8",
        )
        running.append((span, start_run(matte, request), request))
    failed: list[tuple[int, int]] = []
    for span, process, request in running:
        try:
            process.communicate(timeout=SPAN_SECONDS)
        except subprocess.TimeoutExpired:
            process.kill()
            process.communicate()
        request.unlink(missing_ok=True)
        if process.returncode != 0 or missing_span(masks, span) is not None:
            failed.append(span)
    return failed


def start_run(matte: str, request: Path) -> subprocess.Popen[str]:
    """Start one run of the matte tool over its stretch of the sequence."""
    return subprocess.Popen(
        [matte, str(request)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        stdin=subprocess.DEVNULL,
    )


def merge_bounds(masks: Path, spans: list[tuple[int, int]]) -> None:
    """One union over every stretch: the panel is framed by where she is over the whole source."""
    left = top = 10**9
    right = bottom = -1
    width = height = 0
    earlier = masks / MASKS_BOUNDS
    if earlier.is_file():
        found = record(json.loads(earlier.read_text(encoding="utf-8")))
        box = found.get("bounds")
        if isinstance(box, list) and len(box) == 4:
            width = int(str(found.get("width") or 0))
            height = int(str(found.get("height") or 0))
            x, y, w, h = (int(str(value)) for value in box)
            left, top, right, bottom = x, y, x + w, y + h
    for span in spans:
        path = masks / f"masks-bounds-{span[0]:05d}.json"
        if not path.is_file():
            continue
        found = record(json.loads(path.read_text(encoding="utf-8")))
        box = found.get("bounds")
        if not isinstance(box, list) or len(box) != 4:
            continue
        width = max(width, int(str(found.get("width") or 0)))
        height = max(height, int(str(found.get("height") or 0)))
        x, y, w, h = (int(str(value)) for value in box)
        left, top = min(left, x), min(top, y)
        right, bottom = max(right, x + w), max(bottom, y + h)
    if right < 0:
        raise ReplayError("The foreground matte did not report where the character is")
    for span in spans:
        (masks / f"masks-bounds-{span[0]:05d}.json").unlink(missing_ok=True)
    (masks / MASKS_BOUNDS).write_text(
        json.dumps(
            {"width": width, "height": height, "bounds": [left, top, right - left, bottom - top]}
        ),
        encoding="utf-8",
    )


def bounds_of(masks: Path) -> tuple[int, int, int, int]:
    """The union the runs left behind."""
    found = record(json.loads((masks / MASKS_BOUNDS).read_text(encoding="utf-8")))
    box = found.get("bounds")
    if not isinstance(box, list) or len(box) != 4:
        raise ReplayError("The foreground matte did not report where the character is")
    x, y, w, h = (int(str(value)) for value in box)
    return x, y, w, h


def extended(
    masks: Path, receipt: Path, recorded: dict[str, object], needed: int, made: int
) -> int:
    """Hold the last silhouette for the fraction of a frame the rate leaves uncovered.

    A rate that does not divide the duration ends the sequence a fraction of a frame before the
    picture, and the copy's frame gate then throws its last frame away ("moved a source frame",
    found 2026-12-06). The last mask is repeated for that fraction — the same picture the cut-out
    would have drawn — and the receipt follows the sequence.
    """
    last = masks / f"mask-{made - 1:05d}.png"
    if made < 1 or needed <= made or needed - made > MATTE_RATE or not last.is_file():
        return made
    held = last.read_bytes()
    for index in range(made, needed):
        (masks / f"mask-{index:05d}.png").write_bytes(held)
    recorded["count"] = needed
    receipt.write_text(json.dumps(recorded, indent=1) + "\n", encoding="utf-8")
    return needed


MATTE_HOSTS = "MATTE-HOSTS-v1.json"
"""The hosts a matte may be read on, beside the pipeline's defaults.

A game-screen recording is read by ``source_matte_remote`` at fifteen masks a second when this file
names a host, and by the model service at five when it does not: the pattern then runs on a new
recording without anyone choosing a window, a density or a machine (user, 2026-12-06)."""


def chosen_host() -> source_matte_remote.Host | None:
    """The first host the checkout's matte configuration names, else the model service."""
    found = checkout_root() / "edits" / "work" / "recording-pipeline" / MATTE_HOSTS
    if not found.is_file():
        return None
    named = record(json.loads(found.read_text(encoding="utf-8"))).get("hosts")
    if not isinstance(named, list) or not named:
        return None
    first = named[0]
    if not isinstance(first, dict):
        raise ReplayError(f"{MATTE_HOSTS} names a host as an object, not {first!r}")
    return source_matte_remote.Host(
        alias=str(first["alias"]),
        workspace=str(first["workspace"]),
        model=str(first["model"]),
        checkpoint=str(first["checkpoint"]),
        ffmpeg=str(first["ffmpeg"]),
        batch=int(str(first.get("batch", source_matte_remote.BATCH))),
        python=str(first.get("python", "python3")),
        windows=bool(first.get("windows", False)),
    )


# A PNG mask directory this large (tens of thousands of tiny files) hammers external SSDs when read
# beside a simultaneous video encode; pack it once sequentially into ``masks.mp4`` first.
PACK_PNG_THRESHOLD = 1000


def pack_png_masks(
    directory: Path,
    masks: Path,
    receipt: Path,
    recorded: dict[str, object],
    *,
    rate: int,
    ffmpeg: str,
) -> Path:
    """Pack an existing PNG mask sequence into one sequential ``masks.mp4`` and retire the PNGs."""
    target = directory / source_matte_local.MASKS_MOVIE
    partial = directory / f"partial-{source_matte_local.MASKS_MOVIE}"
    partial.unlink(missing_ok=True)
    subprocess.run(
        [
            ffmpeg,
            "-v",
            "error",
            "-nostdin",
            "-y",
            "-framerate",
            str(rate),
            "-start_number",
            "0",
            "-i",
            str(masks / "mask-%05d.png"),
            "-c:v",
            "libx264",
            "-crf",
            source_matte_local.MASK_CRF,
            "-preset",
            source_matte_local.MASK_PRESET,
            "-pix_fmt",
            "yuv420p",
            "-movflags",
            "+faststart",
            str(partial),
        ],
        check=True,
        stdin=subprocess.DEVNULL,
    )
    partial.replace(target)
    updated = {**recorded, "movie": source_matte_local.MASKS_MOVIE}
    receipt.write_text(json.dumps(updated, indent=1) + "\n", encoding="utf-8")
    for old in list(masks.glob("mask-*.png")) + list(masks.glob("masks-bounds*.json")):
        old.unlink()
    masks.rmdir()
    return target


def chosen_local_model() -> Path | None:
    """The checkout's pinned local anime-seg model directory when ready on Apple Silicon MPS."""
    checkout = checkout_root()
    if source_matte_local.available(checkout):
        return checkout / source_matte_local.MODEL_DIR
    return None


def chosen_sr_runtime() -> tuple[Path, Path] | None:
    """The checkout's local character super-resolution Python runtime and pinned model weights."""
    return source_bust_sr.available(checkout_root())


def masks_for(
    source: Path,
    directory: Path,
    inset: tuple[int, int, int, int],
    *,
    matte: str,
    ffmpeg: str = "ffmpeg",
    ffprobe: str = "ffprobe",
    remote: source_matte_remote.Host | None = None,
    local_model: Path | None = None,
) -> Masks:
    """The window's foreground masks for the whole source, made once.

    A run that stopped early — killed with the pipeline, or a decoder that gave out — leaves a
    prefix of the sequence, and a copy composed from a prefix holds the last mask still for the
    rest of the recording. Only a sequence whose receipt says it reached the source's end is
    reused; anything else is remade.

    ``local_model`` runs the pinned anime-segmentation model locally on Apple Silicon MPS into one
    sequential ``masks.mp4`` at fifteen masks a second (no Colab, no 95,000-file PNG directory).
    ``remote`` reads the sequence on another machine (``source_matte_remote``) when explicitly
    configured. Both are skipped when a valid sequence matching this window is already beside the
    copy.
    """
    masks = directory / MASKS
    receipt = directory / MASKS_RECORD
    if receipt.is_file():
        recorded = record(json.loads(receipt.read_text(encoding="utf-8")))
        bounds = recorded.get("bounds")
        held = recorded.get("rate")
        rate = held if isinstance(held, int) and held >= 1 else MATTE_RATE
        movie_name = recorded.get("movie")
        if (
            isinstance(movie_name, str)
            and (directory / movie_name).is_file()
            and recorded.get("window") == list(inset)
            and isinstance(held, int)
            and rate == held
            and recorded.get("sourceSize") == source.stat().st_size
            and isinstance(recorded.get("count"), int)
            and isinstance(recorded.get("seconds"), (int, float))
            and int(str(recorded["count"])) >= int(float(str(recorded["seconds"])) * rate) - 1
            and isinstance(bounds, list)
            and len(bounds) == 4
        ):
            box = [int(str(value)) for value in bounds]
            backend = recorded.get("backend")
            tool = str(backend) if isinstance(backend, str) and backend else MATTE
            local_backend = tool.startswith("local-anime-seg-mps")
            if (
                local_backend
                and tool != source_matte_local.BACKEND
                and not isinstance(recorded.get("centerX"), int)
            ):
                # A receipt from older matte code: the saved masks themselves are stale (they can
                # still carry a screen blob inside the window), so they are read again. One that
                # records her measured centre was already re-measured from a reused movie.
                tool = ""
            if tool:
                held_center = recorded.get("centerX")
                center_x = (
                    int(str(held_center))
                    if isinstance(held_center, int) and not isinstance(held_center, bool)
                    else None
                )
                return Masks(
                    directory / movie_name,
                    (box[0], box[1], box[2], box[3]),
                    rate,
                    count=int(str(recorded["count"])),
                    tool=tool,
                    center_x=center_x,
                )
    if masks.is_dir() and receipt.is_file():
        recorded = record(json.loads(receipt.read_text(encoding="utf-8")))
        made = len(list(masks.glob("mask-*.png")))
        bounds = recorded.get("bounds")
        held = recorded.get("rate")
        rate = held if isinstance(held, int) and held >= 1 else MATTE_RATE
        if isinstance(recorded.get("seconds"), float):
            made = extended(
                masks,
                receipt,
                recorded,
                math.ceil(float(str(recorded["seconds"])) * rate),
                made,
            )
        if (
            recorded.get("window") == list(inset)
            and isinstance(held, int)
            and rate == held
            and recorded.get("sourceSize") == source.stat().st_size
            and recorded.get("count") == made
            and isinstance(recorded.get("seconds"), float)
            and made >= int(float(str(recorded["seconds"])) * rate) - 1
            and isinstance(bounds, list)
            and len(bounds) == 4
        ):
            box = [int(str(value)) for value in bounds]
            if made >= PACK_PNG_THRESHOLD:
                packed = pack_png_masks(
                    directory, masks, receipt, recorded, rate=rate, ffmpeg=ffmpeg
                )
                return Masks(packed, (box[0], box[1], box[2], box[3]), rate, count=made)
            return Masks(masks, (box[0], box[1], box[2], box[3]), rate, count=made)
    if remote is not None:
        read = source_matte_remote.read(
            remote, source, directory, inset, seconds=seconds_of(source, ffprobe)
        )
        return Masks(read.directory, read.bounds, read.rate, count=read.count)
    if local_model is not None:
        cached = source_matte_local.reuse(
            directory,
            source,
            inset,
            seconds=seconds_of(source, ffprobe),
            ffmpeg=ffmpeg,
        )
        if cached is not None:
            return Masks(
                cached.path,
                cached.bounds,
                cached.rate,
                count=cached.count,
                tool=source_matte_local.BACKEND,
                center_x=cached.center_x,
            )
        local = source_matte_local.read(
            source,
            directory,
            inset,
            seconds=seconds_of(source, ffprobe),
            ffmpeg=ffmpeg,
            ffprobe=ffprobe,
            model_dir=local_model,
        )
        return Masks(
            local.path,
            local.bounds,
            local.rate,
            count=local.count,
            tool=source_matte_local.BACKEND,
            center_x=local.center_x,
        )
    masks.mkdir(mode=0o700, parents=True, exist_ok=True)
    # A sequence read at another density is not this one: the copy would play it at the wrong
    # speed, and her silhouette would run ahead of the picture. It is not replayed, and it is not
    # deleted either — an hour of another host's work is not a cache to drop on the way past
    # (user, 2026-12-06: 87,440 masks were thrown away here). The copy stops and names both
    # readings so the window can be put right.
    if receipt.is_file():
        held = record(json.loads(receipt.read_text(encoding="utf-8")))
        if held.get("rate") != MATTE_RATE:
            raise ReplayError(
                f"The foreground matte in {masks} was read {held.get('rate')} times a second for"
                f" {held.get('window')}; this copy reads {MATTE_RATE} for {list(inset)}. Move it"
                " aside or read it again at this rate and window"
            )
    duration = seconds_of(source, ffprobe)
    total = int(round(duration * MATTE_RATE))
    if total < 1:
        raise ReplayError("The source is too short to read a silhouette from")
    # A run the model service stopped leaves a prefix of masks and the union it reached. The masks
    # it made are kept and only the rest is inferred, so an interrupted two-hour recording does not
    # start over.
    if not list(masks.glob("mask-*.png")) or not (masks / MASKS_BOUNDS).is_file():
        for old in list(masks.glob("mask-*.png")) + list(masks.glob("masks-bounds-*.json")):
            old.unlink()
    spans = spans_of(total)
    for attempt in range(RESTARTS + 1):
        pending = [span for span in spans if missing_span(masks, span) is not None]
        if not pending:
            break
        failed = read_spans(matte, source, masks, inset, pending, directory)
        if not failed or attempt == RESTARTS:
            break
        restart_service()
    left = [span for span in spans if missing_span(masks, span) is not None]
    if left:
        raise ReplayError(
            f"The foreground matte stopped after {len(list(masks.glob('mask-*.png')))} masks of"
            f" {total}: the shared model service was restarted {RESTARTS} times; the masks it"
            " wrote are kept, and the next run resumes from them"
        )
    merge_bounds(masks, spans)
    count = len(list(masks.glob("mask-*.png")))
    if count < total - 1:
        raise ReplayError(
            f"The foreground matte stopped after {count} masks; the copy would freeze her"
        )
    box = list(bounds_of(masks))
    receipt.write_text(
        json.dumps(
            {
                "window": list(inset),
                "rate": MATTE_RATE,
                "sourceSize": source.stat().st_size,
                "seconds": duration,
                "count": count,
                "bounds": box,
            },
            indent=1,
        )
        + "\n",
        encoding="utf-8",
    )
    return Masks(masks, (box[0], box[1], box[2], box[3]), count=count)


def prepared(
    source: Path,
    directory: Path,
    inset: tuple[int, int, int, int],
    *,
    ffmpeg: str,
    ffprobe: str,
    native: str,
    fitted: bool = False,
    remote: source_matte_remote.Host | None = None,
    layers: bool = True,
    local_model: Path | None = None,
    sr_runtime: tuple[Path, Path] | None = None,
) -> Path:
    """The verified bust copy of ``source``, made once: a later window makes another copy.

    ``local_model`` runs the pinned anime-segmentation model locally on Apple Silicon MPS into one
    sequential ``masks.mp4`` at fifteen masks a second (no Colab dependency). ``remote`` names a
    remote matte host when explicitly configured; otherwise the model service reads five a second.

    ``fitted`` keeps the measured screen whole between bars instead of cropping it to 9:16, so a
    recording whose intent changed that way needs another copy and the record says which one it
    holds."""
    if directory.resolve() == source.resolve().parent:
        raise ReplayError("The bust copy needs a directory apart from its source")
    output, receipt = directory / source.name, directory / RECORD
    # The masks say how densely they were read, and the copy is cut at that rate: local MPS
    # anime-segmentation and remote hosts read denser than the model service's five a second.
    rate = source_matte_local.RATE if (remote is None and local_model is not None) else MATTE_RATE
    tool = source_matte_local.BACKEND if (remote is None and local_model is not None) else MATTE
    recorded_masks = directory / MASKS_RECORD
    if recorded_masks.is_file():
        mask_data = record(json.loads(recorded_masks.read_text(encoding="utf-8")))
        found_rate = mask_data.get("rate")
        if isinstance(found_rate, int) and not isinstance(found_rate, bool) and found_rate >= 1:
            rate = found_rate
        found_backend = mask_data.get("backend")
        tool = str(found_backend) if isinstance(found_backend, str) and found_backend else MATTE
    elif receipt.is_file():
        # The copy remembers the density it was cut at. Its masks are retired once it holds them,
        # so reading the default here made every later run call a fifteen-a-second copy a five and
        # rebuild thirty-four minutes of video for nothing (found 2026-12-06, six times).
        held = record(json.loads(receipt.read_text(encoding="utf-8"))).get("matte")
        if isinstance(held, dict):
            kept = held.get("rate")
            if isinstance(kept, int) and not isinstance(kept, bool) and kept >= 1:
                rate = kept
            kept_tool = held.get("tool")
            if isinstance(kept_tool, str) and kept_tool:
                tool = kept_tool
    if receipt.exists():
        recorded = record(json.loads(receipt.read_text(encoding="utf-8")))
        picture = recorded.get("picture")
        if not isinstance(picture, list) or len(picture) != 4:
            raise ReplayError("The bust copy no longer matches its record; remove it to redo")
    else:
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        measured = picture_for(source, directory, tool=picture_tool(native))
        # The page's rows reach into the measurement's edges only once the stream has
        # started; one sample near the beginning can miss them, so three are read and the
        # smallest picture is kept.
        length = seconds_of(source, ffprobe)
        frame_height = frame_size(source, ffprobe)[1]
        samples = [
            trimmed_picture(
                source, measured, ffmpeg=ffmpeg, frame_height=frame_height, seconds=at
            )
            for at in (length * 0.25, length * 0.5, length * 0.75)
        ]
        top = max(item[1] for item in samples)
        bottom = min(item[1] + item[3] for item in samples)
        picture = [measured[0], top, measured[2], bottom - top]
    expected = {
        "source": str(source),
        "sourceSize": source.stat().st_size,
        "sourceSHA256": sha256(source),
        "window": list(inset),
        "picture": picture,
        "matte": {"rate": rate, "tool": tool},
        "codeVersion": CODE_VERSION,
        "fitted": fitted,
        "fill": FILL if fitted else None,
        "output": str(output),
    }
    if receipt.exists():
        if {key: recorded.get(key) for key in IDENTITY} != {
            key: expected[key] for key in IDENTITY
        } or recorded.get("outputSHA256") != sha256(output):
            raise ReplayError("The bust copy no longer matches its record; remove it to redo")
        seconds, wrote = recorded.get("seconds"), recorded.get("masks")
        if isinstance(seconds, bool) or not isinstance(seconds, (int, float)):
            seconds = seconds_of(source, ffprobe)
        if not isinstance(wrote, int) or wrote < int(seconds * rate) - 1:
            raise ReplayError("The bust copy no longer matches its record; remove it to redo")
        return output
    stream = video_stream(source, ffprobe)
    _, audio = decodable.streams(source, ffprobe)
    found = frame_size(source, ffprobe)
    pts = video_pts(source, ffprobe)
    measured = (
        int(str(picture[0])),
        int(str(picture[1])),
        int(str(picture[2])),
        int(str(picture[3])),
    )
    reading = reading_window(measured, inset)
    masks = masks_for(
        source,
        directory,
        reading,
        matte=matte_tool(native),
        ffmpeg=ffmpeg,
        ffprobe=ffprobe,
        remote=remote,
        local_model=local_model,
    )
    edge_band = None
    if (directory / MASKS_RECORD).is_file():
        held_band = record(json.loads((directory / MASKS_RECORD).read_text(encoding="utf-8"))).get(
            "edgeBand"
        )
        if isinstance(held_band, dict):
            edge_band = held_band
    # Her silhouette, not the window, frames the panel: a window is measured from her face and
    # carries margin on every side, which would leave her small in the middle of the canvas. The
    # reading window is the one the masks were measured in, so her box is inside it.
    shape = placement(
        measured, found, reading, box=masks.bounds, screen=fitted, center_x=masks.center_x
    )
    character_sr_path: Path | None = None
    character_sr_meta: dict[str, object] | None = None
    if fitted and sr_runtime is not None:
        character_sr_path = source_bust_sr.enhance_character(
            source,
            directory,
            shape.inset,
            (shape.placed[2], shape.placed[3]),
            stream,
            frames=len(pts),
            ffmpeg=ffmpeg,
            python=sr_runtime[0],
            model=sr_runtime[1],
            checkout=checkout_root(),
        )
        character_sr_meta = {
            "model": sr_runtime[1].name,
            "sha256": face_columns_sr.MODEL_SHA256,
            "crop": list(shape.inset),
            "size": [shape.placed[2], shape.placed[3]],
        }
    partial = directory / f"partial-{output.name}"
    partial.unlink(missing_ok=True)
    layer_directory = directory / LAYERS
    if layers:
        layer_directory.mkdir(mode=0o700, exist_ok=True)
        # An interrupted encode leaves partial layer files that make ffmpeg refuse retries.
        for stale in (LAYER_BACKGROUND, LAYER_CHARACTER, LAYER_ALPHA, LAYERS_RECORD):
            (layer_directory / stale).unlink(missing_ok=True)
        command = layers_command(
            source,
            layer_directory,
            shape,
            stream,
            audio,
            ffmpeg=ffmpeg,
            masks=masks.directory,
            copy=partial,
            rate=masks.rate,
            frames=len(pts),
            character=character_sr_path,
        )
    else:
        command = render_command(
            source,
            partial,
            shape,
            stream,
            audio,
            ffmpeg=ffmpeg,
            masks=masks.directory,
            rate=masks.rate,
            frames=len(pts),
            character=character_sr_path,
        )
    subprocess.run(command, check=True)
    if video_pts(partial, ffprobe) != pts:
        raise ReplayError("The bust copy moved a source frame; it is not used")
    line = bottom_line(partial, ffmpeg=ffmpeg, panel=shape.placed)
    if line:
        raise ReplayError(
            f"The bust copy draws a {line}-row line along its bottom edge; the picture's page"
            " rows were not all taken off it"
        )
    partial.rename(output)
    if layers:
        (layer_directory / LAYERS_RECORD).write_text(
            json.dumps(layers_record(shape, stream), indent=1) + "\n", encoding="utf-8"
        )
    mask_count = (
        masks.count if masks.count is not None else len(list(masks.directory.glob("mask-*.png")))
    )
    receipt.write_text(
        json.dumps({**expected,
                    "matte": {"rate": masks.rate, "tool": masks.tool},
                    "edgeBand": edge_band,
                    "crop": list(shape.crop), "placed": list(shape.placed),
                    "screenRect": list(shape.picture),
                    "screenCharacter": False,
                    "box": list(masks.bounds),
                    "reading": list(reading),
                    "characterSR": character_sr_meta,
                    "frames": len(pts), "seconds": seconds_of(source, ffprobe),
                    "masks": mask_count,
                    "outputSHA256": sha256(output)}, indent=2) + "\n",
        encoding="utf-8",
    )  # fmt: skip
    # The masks and pre-enhanced character stream are regenerable intermediates: retire them once
    # the verified bust copy is safely in place.
    if character_sr_path is not None:
        character_sr_path.unlink(missing_ok=True)
        (directory / source_bust_sr.RECORD).unlink(missing_ok=True)
    if masks.directory.is_file():
        masks.directory.unlink(missing_ok=True)
    else:
        for old in list(masks.directory.glob("mask-*.png")) + list(
            masks.directory.glob("masks-bounds*.json")
        ):
            old.unlink()
        masks.directory.rmdir()
    (directory / MASKS_RECORD).unlink(missing_ok=True)
    return output


def relaid(
    inset: tuple[int, int, int, int],
    source: Path,
    directory: Path,
    *,
    ffmpeg: str,
    ffprobe: str,
    native: str,
    fitted: bool = False,
    remote: source_matte_remote.Host | None = None,
    layers: bool = True,
    local_model: Path | None = None,
    sr_runtime: tuple[Path, Path] | None = None,
) -> Path:
    """The picture to compose the recording from: ``source``, or a copy carrying ``inset``'s
    window when it changed after ``directory``'s copy was prepared."""
    if not (directory / RECORD).is_file():
        return prepared(
            source,
            directory,
            inset,
            ffmpeg=ffmpeg,
            ffprobe=ffprobe,
            native=native,
            fitted=fitted,
            remote=remote,
            layers=layers,
            local_model=local_model,
            sr_runtime=sr_runtime,
        )
    original = record(json.loads((directory / RECORD).read_text(encoding="utf-8")))
    if (
        original.get("window") == list(inset)
        and original.get("codeVersion") == CODE_VERSION
        and bool(original.get("fitted")) == fitted
    ):
        return source
    # The new copy is made from the recording's own original, never from a copy of it: a copy
    # already carries one window, and re-cutting it would compound the crop.
    digest = hashlib.sha256(
        json.dumps([list(inset), fitted, FILL if fitted else None, CODE_VERSION]).encode()
    ).hexdigest()[:12]
    return prepared(
        Path(str(original["source"])),
        directory / f"layout-{digest}",
        inset,
        ffmpeg=ffmpeg,
        ffprobe=ffprobe,
        native=native,
        fitted=fitted,
        remote=remote,
        layers=layers,
        local_model=local_model,
        sr_runtime=sr_runtime,
    )
