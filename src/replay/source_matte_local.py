"""Local Apple Silicon (MPS) anime-segmentation matting into a single sequential matte movie.

Replaces remote Colab matting (user, 2026-12-12: do not depend on Colab; make video processing
much faster) and eliminates head/edge cutout flicker (user, 2026-12-12): runs the pinned
``isnetis.ckpt`` (Apache-2.0 ``ISNetDIS``) locally on Apple Silicon MPS in bfloat16 with zero
network transfer and zero 95,000-file PNG directory thrashing.

Key efficiencies and stability improvements:
- Window-focused decode and inference: crops directly to the character's reading window via FFmpeg
  and scales to ``IMG_SIZE`` (512 px), giving ~2x higher effective resolution on fine hair/ahoge
  than full-frame 1024 px inference, keeping unrelated full-screen flashes from destabilizing
  the silhouette, and running at ~35–60 fps raw on Apple Silicon MPS.
- Static background prior: pre-samples evenly-spaced frames from the source to identify pixels with
  consistent low-variance background color; suppresses transient backdrop leaks (e.g., when a dark
  scene transition next to the character window flips salient-object attention) without affecting
  moving character pixels or animated backgrounds.
- Streaming temporal stabilization on raw float32 probabilities before steepening: a centered
  temporal median removes frame dropouts/pops without blurring edges, followed by a
  motion-adaptive EMA that locks static hair/crown edges solid while tracking fast movement without
  ghosting, plus a connected-component filter that drops small detached background/chat artifacts.
- Streams the cropped 8-bit grey masks directly into one sequential ``masks.mp4`` file and tracks
  the silhouette bounding box on the fly in one pass.
"""

from __future__ import annotations

import contextlib
import hashlib
import importlib.util
import json
import queue
import shutil
import subprocess
import sys
import threading
import time
from collections import deque
from collections.abc import Callable, Iterator, Sequence
from dataclasses import dataclass, field
from pathlib import Path

import cv2
import numpy as np
from numpy.typing import NDArray

from replay.core import ReplayError
from replay.recordings import record

MODEL_DIR = Path("edits/models/anime-seg")
RECORD = "ACQUISITION-RECORD.json"
RATE = 15
IMG_SIZE = 1024
BLACK = 0.44
WHITE = 0.56
EDGE_BAND_LIMIT = 1.8
BATCH = 4
MASK_LEVEL = 128
DIFF_SIZE = 64
REUSE_MEAN_DIFF = 1.0
REUSE_P99_DIFF = 8.0
MAX_REUSE = 10
TEMPORAL_RADIUS = 1  # 3-frame centered median eliminates frame spikes/dropouts with minimal lag
EMA_MIN_ALPHA = 0.25  # static pixels damp strongly; moving pixels track immediately
MOTION_LOW = 4.0
MOTION_HIGH = 20.0
BG_SAMPLES = 24
BG_MIN_SAMPLES = 6
BG_PROB_THRESHOLD = 0.15
BG_MAX_MAD = 12.0
BG_DIFF_LOW = 14.0
BG_DIFF_HIGH = 28.0
COMPONENT_MASK_LEVEL = 25
COMPONENT_KEEP_SHARE = 0.15
# A region must reach within this share of the window's height of the lowest opaque row to be her.
BOTTOM_REACH = 0.10
# A mask filling this share of the window is an irregular full-window frame (a promo card or a
# mid-screen scene), not the corner character: it must not widen her silhouette box.
FULL_WINDOW_SHARE = 0.6
MASKS_MOVIE = "masks.mp4"
MASKS_RECORD = "masks.json"
BACKEND = "local-anime-seg-mps-v7"
MASK_CRF = "0"
MASK_PRESET = "veryfast"

Predict = Callable[[NDArray[np.float32]], NDArray[np.float32]]


@dataclass(frozen=True, slots=True)
class LocalMatte:
    """The single-file matte movie and the union bounding box her silhouette fills inside it."""

    path: Path
    bounds: tuple[int, int, int, int]
    rate: int = RATE
    count: int = 0
    inferred: int = 0
    reused: int = 0
    # Seconds where the silhouette touches the window's left or top edge, so a band cut at that
    # edge can hide the frames where the character reaches past it.
    touches: dict[str, list[list[float]]] = field(default_factory=dict)
    # The silhouette's median horizontal centre in window pixels: her box is clipped at the
    # source frame's right edge, so centring the box leaves her right of the canvas centre.
    center_x: int | None = None


@dataclass(frozen=True, slots=True)
class BackgroundModel:
    """Per-pixel static background color and validity mask at the scaled window resolution."""

    rgb: NDArray[np.float32]  # (H, W, 3) float32 in [0, 255]
    valid: NDArray[np.bool_]  # (H, W) bool


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def mps_available() -> bool:
    """Whether PyTorch MPS is usable in this environment."""
    try:
        import torch  # noqa: PLC0415
    except ImportError:
        return False
    return bool(torch.backends.mps.is_available())


def verified_model_paths(model_dir: Path) -> tuple[Path, Path]:
    """Return ``(model_script, checkpoint)`` after verifying both against ``ACQUISITION-RECORD``."""
    record_path = model_dir / RECORD
    if not record_path.is_file():
        raise ReplayError(f"Local anime-seg acquisition record missing: {record_path}")
    data = record(json.loads(record_path.read_text(encoding="utf-8")))
    files = record(data.get("files"))
    resolved: list[Path] = []
    for key in ("model", "checkpoint"):
        entry = record(files.get(key))
        raw_path = entry.get("path")
        expected_sha = entry.get("sha256")
        expected_bytes = entry.get("bytes")
        if (
            not isinstance(raw_path, str)
            or not isinstance(expected_sha, str)
            or not isinstance(expected_bytes, int)
        ):
            raise ReplayError(f"Malformed {key} entry in {record_path}")
        candidate = Path(raw_path)
        if not candidate.is_absolute():
            candidate = model_dir.parents[2] / candidate
        if not candidate.is_file():
            raise ReplayError(f"Local anime-seg {key} file missing: {candidate}")
        actual_bytes = candidate.stat().st_size
        if actual_bytes != expected_bytes or sha256_file(candidate) != expected_sha:
            raise ReplayError(
                f"Local anime-seg {key} file hash or size mismatch at {candidate}; refusing to load"
            )
        resolved.append(candidate)
    return resolved[0], resolved[1]


def available(checkout: Path) -> bool:
    """Whether the pinned local anime-seg checkpoint and Apple Silicon MPS are ready."""
    model_dir = checkout / MODEL_DIR
    if not (model_dir / RECORD).is_file():
        return False
    return mps_available()


def scaled_frame_size(source_size: tuple[int, int], img_size: int) -> tuple[int, int]:
    """The aspect-preserving ``(width, height)`` fitted inside ``img_size x img_size``."""
    width, height = source_size
    if width < 2 or height < 2 or img_size < 16:
        raise ReplayError(f"Invalid frame size {source_size} or model size {img_size}")
    if height > width:
        return max(2, int(img_size * width / height)), img_size
    return img_size, max(2, int(img_size * height / width))


def scaled_window_box(
    source_size: tuple[int, int],
    window: tuple[int, int, int, int],
    scaled: tuple[int, int],
) -> tuple[int, int, int, int]:
    """Map ``window`` in source pixels to ``(x0, y0, x1, y1)`` in ``scaled`` frame pixels."""
    src_w, src_h = source_size
    sc_w, sc_h = scaled
    wx, wy, ww, wh = window
    x0 = max(0, min(sc_w - 1, int(round(wx * sc_w / src_w))))
    y0 = max(0, min(sc_h - 1, int(round(wy * sc_h / src_h))))
    x1 = max(x0 + 1, min(sc_w, int(round((wx + ww) * sc_w / src_w))))
    y1 = max(y0 + 1, min(sc_h, int(round((wy + wh) * sc_h / src_h))))
    return (x0, y0, x1, y1)


def prepare_batch(frames: Sequence[NDArray[np.uint8]], img_size: int) -> NDArray[np.float32]:
    """Letterbox scaled RGB uint8 frames into ``(N, 3, img_size, img_size)`` float32 ``[0, 1]``."""
    if not frames:
        raise ReplayError("Cannot prepare an empty frame batch")
    height, width = frames[0].shape[:2]
    top = (img_size - height) // 2
    left = (img_size - width) // 2
    canvas = np.zeros((len(frames), img_size, img_size, 3), dtype=np.float32)
    scale = np.float32(1.0 / 255.0)
    for index, frame in enumerate(frames):
        canvas[index, top : top + height, left : left + width, :] = frame * scale
    return np.ascontiguousarray(np.transpose(canvas, (0, 3, 1, 2)))


def steepened(mask: NDArray[np.float32], black: float, white: float) -> NDArray[np.float32]:
    """Cut the soft matte ramp at ``black`` and ``white`` so the pale backdrop drops cleanly."""
    if white <= black:
        raise ReplayError(f"white ({white}) must exceed black ({black})")
    return np.asarray(
        np.clip((mask - np.float32(black)) / np.float32(white - black), 0.0, 1.0),
        dtype=np.float32,
    )


def unpad_prediction(
    prediction: NDArray[np.float32],
    scaled: tuple[int, int],
    img_size: int,
) -> NDArray[np.float32]:
    """Remove letterbox padding from a single ``ISNetDIS`` probability map."""
    plane = prediction
    while plane.ndim > 2:
        plane = plane[0]
    sc_w, sc_h = scaled
    top = (img_size - sc_h) // 2
    left = (img_size - sc_w) // 2
    return np.asarray(plane[top : top + sc_h, left : left + sc_w], dtype=np.float32)


def extract_window_mask(
    prediction: NDArray[np.float32],
    scaled: tuple[int, int],
    scaled_box: tuple[int, int, int, int],
    window_size: tuple[int, int],
    img_size: int,
    *,
    black: float = BLACK,
    white: float = WHITE,
) -> NDArray[np.uint8]:
    """Crop the window out of an unpadded prediction, resize to ``window_size``, and steepen."""
    unpadded = unpad_prediction(prediction, scaled, img_size)
    x0, y0, x1, y1 = scaled_box
    cropped = unpadded[y0:y1, x0:x1]
    win_w, win_h = window_size
    resized = cv2.resize(cropped, (win_w, win_h), interpolation=cv2.INTER_LINEAR).astype(np.float32)
    leveled = steepened(resized, black, white)
    return np.round(leveled * np.float32(255.0)).astype(np.uint8)


def build_background_model(
    frames: Sequence[NDArray[np.uint8]],
    probs: Sequence[NDArray[np.float32]],
    *,
    prob_threshold: float = BG_PROB_THRESHOLD,
    max_mad: float = BG_MAX_MAD,
) -> BackgroundModel | None:
    """Estimate static background RGB and validity mask from sampled window frames and probs."""
    if len(frames) < BG_MIN_SAMPLES or len(frames) != len(probs):
        return None
    height, width = frames[0].shape[:2]
    rgb_stack = np.stack(frames, axis=0).astype(np.float32)  # (N, H, W, 3)
    prob_stack = np.stack(probs, axis=0)  # (N, H, W)
    bg_sel = prob_stack < np.float32(prob_threshold)
    min_count = max(4, len(frames) // 3)
    candidate = bg_sel.sum(axis=0) >= min_count
    if not bool(candidate.any()):
        return None

    bg_rgb = np.zeros((height, width, 3), dtype=np.float32)
    valid = np.zeros((height, width), dtype=bool)
    ys, xs = np.nonzero(candidate)
    # Vectorized over only candidate pixels so non-background pixels never trigger NaN warnings.
    sel_cols = bg_sel[:, ys, xs]  # (N, K)
    rgb_cols = rgb_stack[:, ys, xs, :]  # (N, K, 3)
    masked = np.where(sel_cols[..., None], rgb_cols, np.nan)
    med = np.nanmedian(masked, axis=0)  # (K, 3)
    mad = np.nanmedian(np.abs(masked - med[None, :, :]), axis=0).max(axis=1)  # (K,)
    stable = np.isfinite(mad) & (mad < max_mad)
    bg_rgb[ys[stable], xs[stable]] = med[stable]
    valid[ys[stable], xs[stable]] = True
    if not bool(valid.any()):
        return None
    return BackgroundModel(rgb=bg_rgb, valid=valid)


def exterior_mask(prob: NDArray[np.float32], *, threshold: float = 0.55) -> NDArray[np.bool_]:
    """Pixels reachable from the frame border through regions below ``threshold``.

    Restricting static-background suppression to this exterior zone prevents background color
    coincidences (e.g., a white sleeve crossing a white border line) from punching interior holes.
    """
    h, w = prob.shape
    low = (prob < np.float32(threshold)).astype(np.uint8)
    padded = np.zeros((h + 2, w + 2), dtype=np.uint8)
    padded[1 : h + 1, 1 : w + 1] = low
    # Connect all four edges via a 1px border ring so one flood-fill marks every exterior region.
    seed = np.zeros((h + 4, w + 4), dtype=np.uint8)
    border_open = np.pad(low, 1, mode="constant", constant_values=1)
    cv2.floodFill(border_open, seed, (0, 0), 2)
    return np.asarray(border_open[1 : h + 1, 1 : w + 1] == 2, dtype=bool)


def suppress_background(
    frame: NDArray[np.uint8],
    prob: NDArray[np.float32],
    background: BackgroundModel | None,
    *,
    diff_low: float = BG_DIFF_LOW,
    diff_high: float = BG_DIFF_HIGH,
) -> NDArray[np.float32]:
    """Attenuate false-positive leaks on exterior pixels matching the learned static background."""
    if background is None:
        return prob
    diff = np.max(np.abs(frame.astype(np.float32) - background.rgb), axis=2)
    factor = np.clip((diff - np.float32(diff_low)) / np.float32(diff_high - diff_low), 0.0, 1.0)
    # Never punch holes inside confident interior character regions.
    apply_mask = background.valid & exterior_mask(prob, threshold=0.85)
    return np.asarray(np.where(apply_mask, prob * factor, prob), dtype=np.float32)


def edge_band(mask: NDArray[np.uint8]) -> float | None:
    """Mean width in pixels of the semi-transparent boundary band around the silhouette.

    A loose matte shows as a grey fringe between background and foreground; a crisp one has
    almost no pixels between the two levels. Returns None when the mask has no silhouette."""
    soft = ((mask > 32) & (mask < 223)).sum()
    solid = (mask >= MASK_LEVEL).astype(np.uint8)
    contours, _ = cv2.findContours(solid, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_NONE)
    perimeter = sum(cv2.arcLength(contour, True) for contour in contours)
    if perimeter < 20:
        return None
    return float(soft) / float(perimeter)


def fill_interior_holes(mask: NDArray[np.uint8], *, level: int = MASK_LEVEL) -> NDArray[np.uint8]:
    """Fill enclosed dark holes inside a solid foreground silhouette (never alters exterior)."""
    h, w = mask.shape
    binary = (mask >= level).astype(np.uint8)
    inv = np.pad((1 - binary).astype(np.uint8), 1, mode="constant", constant_values=1)
    flood = np.zeros((h + 4, w + 4), dtype=np.uint8)
    cv2.floodFill(inv, flood, (0, 0), 2)
    holes = inv[1 : h + 1, 1 : w + 1] == 1
    if not bool(holes.any()):
        return mask
    filled = mask.copy()
    filled[holes] = 255
    return filled


def guided_refine(
    rgb: NDArray[np.uint8],
    prob: NDArray[np.float32],
    *,
    radius: int = 2,
    eps: float = 1e-4,
) -> NDArray[np.float32]:
    """Fast edge-preserving guided filter snapping alpha matte transitions to RGB ink edges."""
    guide = cv2.cvtColor(rgb, cv2.COLOR_RGB2GRAY).astype(np.float32) / np.float32(255.0)
    ksize = (2 * radius + 1, 2 * radius + 1)
    mean_i = cv2.boxFilter(guide, cv2.CV_32F, ksize)
    mean_p = cv2.boxFilter(prob, cv2.CV_32F, ksize)
    corr_ip = cv2.boxFilter(guide * prob, cv2.CV_32F, ksize)
    cov_ip = corr_ip - mean_i * mean_p
    var_i = cv2.boxFilter(guide * guide, cv2.CV_32F, ksize) - mean_i * mean_i
    a = cov_ip / (var_i + np.float32(eps))
    b = mean_p - a * mean_i
    mean_a = cv2.boxFilter(a, cv2.CV_32F, ksize)
    mean_b = cv2.boxFilter(b, cv2.CV_32F, ksize)
    return np.asarray(np.clip(mean_a * guide + mean_b, 0.0, 1.0), dtype=np.float32)


def keep_main_silhouette(
    mask: NDArray[np.uint8],
    *,
    level: int = COMPONENT_MASK_LEVEL,
    keep_share: float = COMPONENT_KEEP_SHARE,
) -> NDArray[np.uint8]:
    """Keep the character's main connected region(s), dropping tiny detached background islands.

    A window that reaches into the game screen can hold a second large blob (the screen's own
    artwork) above her. She stands on the window's bottom row, so only regions that reach down to
    the deepest opaque row are hers: the screen blob is dropped however large it is.
    """
    binary = (mask > level).astype(np.uint8)
    # Light 3x3 dilation keeps 1px strands (ahoge/hair tips) attached without bridging wide gaps.
    dilated = cv2.dilate(binary, np.ones((3, 3), dtype=np.uint8))
    count, labels, stats, _ = cv2.connectedComponentsWithStats(dilated, connectivity=8)
    if count <= 2:
        return mask
    areas = stats[1:, cv2.CC_STAT_AREA]
    bottoms = stats[1:, cv2.CC_STAT_TOP] + stats[1:, cv2.CC_STAT_HEIGHT]
    cutoff = float(areas.max()) * keep_share
    floor = int(bottoms.max()) - max(1, round(mask.shape[0] * BOTTOM_REACH))
    keep_ids = [
        idx + 1
        for idx, area in enumerate(areas)
        if float(area) >= cutoff and int(bottoms[idx]) >= floor
    ]
    if len(keep_ids) == count - 1:
        return mask
    keep_lut = np.zeros(count, dtype=np.uint8)
    for cid in keep_ids:
        keep_lut[cid] = 1
    return np.asarray(mask * keep_lut[labels], dtype=np.uint8)


def finalize_mask(
    prob: NDArray[np.float32],
    window_size: tuple[int, int],
    *,
    rgb: NDArray[np.uint8] | None = None,
    black: float = BLACK,
    white: float = WHITE,
) -> NDArray[np.uint8]:
    """Refine edges, resize to ``window_size``, steepen, drop stray islands, and fill holes."""
    refined = guided_refine(rgb, prob) if rgb is not None and rgb.shape[:2] == prob.shape else prob
    win_w, win_h = window_size
    resized = (
        refined
        if refined.shape == (win_h, win_w)
        else cv2.resize(refined, (win_w, win_h), interpolation=cv2.INTER_LINEAR).astype(np.float32)
    )
    leveled = steepened(resized, black, white)
    raw_mask = np.round(leveled * np.float32(255.0)).astype(np.uint8)
    return fill_interior_holes(keep_main_silhouette(raw_mask))


class TemporalStabilizer:
    """Streaming centered temporal median + motion-adaptive EMA on raw probability maps.

    Produces exactly one stabilized probability map per pushed frame with zero frame shift:
    the first ``radius`` frames flush once the window fills, and ``finish()`` flushes the tail.
    """

    def __init__(
        self,
        *,
        radius: int = TEMPORAL_RADIUS,
        ema_min: float = EMA_MIN_ALPHA,
        motion_low: float = MOTION_LOW,
        motion_high: float = MOTION_HIGH,
    ) -> None:
        if radius < 0:
            raise ReplayError("Temporal radius must be non-negative")
        self.radius = radius
        self.ema_min = float(ema_min)
        self.motion_low = float(motion_low)
        self.motion_high = float(motion_high)
        self._buf: deque[tuple[NDArray[np.uint8], NDArray[np.float32]]] = deque()
        self._emitted = 0
        self._total = 0
        self._prev_rgb: NDArray[np.float32] | None = None
        self._prev_prob: NDArray[np.float32] | None = None

    def _smooth_at(self, center: int) -> NDArray[np.float32]:
        lo = max(0, center - self.radius)
        hi = min(len(self._buf), center + self.radius + 1)
        if hi - lo == 1:
            med = self._buf[center][1]
        elif hi - lo == 3:
            a, b, c = self._buf[lo][1], self._buf[lo + 1][1], self._buf[lo + 2][1]
            med = np.maximum(np.minimum(a, b), np.minimum(np.maximum(a, b), c))
        else:
            stack = np.stack([self._buf[idx][1] for idx in range(lo, hi)], axis=0)
            med = np.median(stack, axis=0).astype(np.float32)
        rgb_f = self._buf[center][0].astype(np.float32)
        if self._prev_prob is None or self._prev_rgb is None:
            smoothed = med
        else:
            motion = np.max(np.abs(rgb_f - self._prev_rgb), axis=2)
            motion = cv2.boxFilter(motion, -1, (5, 5))
            span = max(1e-3, self.motion_high - self.motion_low)
            alpha = np.clip(
                self.ema_min + (1.0 - self.ema_min) * (motion - self.motion_low) / span,
                self.ema_min,
                1.0,
            ).astype(np.float32)
            smoothed = ((np.float32(1.0) - alpha) * self._prev_prob + alpha * med).astype(
                np.float32
            )
        self._prev_prob = smoothed
        self._prev_rgb = rgb_f
        return smoothed

    def _emit_at(self, center: int) -> tuple[NDArray[np.uint8], NDArray[np.float32]]:
        return (self._buf[center][0], self._smooth_at(center))

    def push_with_frame(
        self, frame: NDArray[np.uint8], prob: NDArray[np.float32]
    ) -> list[tuple[NDArray[np.uint8], NDArray[np.float32]]]:
        """Append one frame and return newly ready ``(rgb, stabilized_prob)`` pairs."""
        self._buf.append((frame, prob))
        self._total += 1
        ready: list[tuple[NDArray[np.uint8], NDArray[np.float32]]] = []
        while self._emitted + self.radius < self._total:
            center = self._emitted - (self._total - len(self._buf))
            ready.append(self._emit_at(center))
            self._emitted += 1
            while len(self._buf) > 2 * self.radius + 1:
                self._buf.popleft()
        return ready

    def finish_with_frame(self) -> list[tuple[NDArray[np.uint8], NDArray[np.float32]]]:
        """Flush the remaining ``<= radius`` tail ``(rgb, stabilized_prob)`` pairs."""
        ready: list[tuple[NDArray[np.uint8], NDArray[np.float32]]] = []
        while self._emitted < self._total:
            center = self._emitted - (self._total - len(self._buf))
            ready.append(self._emit_at(center))
            self._emitted += 1
        self._buf.clear()
        return ready

    def push(
        self, frame: NDArray[np.uint8], prob: NDArray[np.float32]
    ) -> list[NDArray[np.float32]]:
        """Append one frame and return any newly ready stabilized probability maps."""
        return [prob for _, prob in self.push_with_frame(frame, prob)]

    def finish(self) -> list[NDArray[np.float32]]:
        """Flush the remaining ``<= radius`` tail frames at end of stream."""
        return [prob for _, prob in self.finish_with_frame()]


def window_fingerprint(
    frame: NDArray[np.uint8], scaled_box: tuple[int, int, int, int] | None = None
) -> NDArray[np.uint8]:
    """Compact grayscale signature of the character window for motion-adaptive reuse."""
    if scaled_box is not None:
        x0, y0, x1, y1 = scaled_box
        patch = frame[y0:y1, x0:x1]
    else:
        patch = frame
    gray = cv2.cvtColor(patch, cv2.COLOR_RGB2GRAY)
    return np.asarray(
        cv2.resize(gray, (DIFF_SIZE, DIFF_SIZE), interpolation=cv2.INTER_AREA), dtype=np.uint8
    )


def reusable(
    previous: NDArray[np.uint8] | None,
    current: NDArray[np.uint8],
    reused_streak: int,
    *,
    mean_limit: float = REUSE_MEAN_DIFF,
    p99_limit: float = REUSE_P99_DIFF,
    max_reuse: int = MAX_REUSE,
) -> bool:
    """Whether ``current`` is close enough to ``previous`` to reuse the prior raw probability."""
    if previous is None or reused_streak >= max_reuse:
        return False
    diff = np.abs(current.astype(np.int16) - previous.astype(np.int16))
    return float(diff.mean()) < mean_limit and float(np.percentile(diff, 99)) < p99_limit


def frame_bounds(
    mask: NDArray[np.uint8], *, level: int = MASK_LEVEL
) -> tuple[int, int, int, int] | None:
    """Return ``(left, top, right, bottom)`` of opaque pixels in one mask, or ``None`` if empty."""
    opaque = mask >= level
    rows = np.any(opaque, axis=1)
    if not bool(rows.any()):
        return None
    cols = np.any(opaque, axis=0)
    y_indices = np.flatnonzero(rows)
    x_indices = np.flatnonzero(cols)
    return (int(x_indices[0]), int(y_indices[0]), int(x_indices[-1]) + 1, int(y_indices[-1]) + 1)


def touch_spans(touches: Sequence[bool], rate: int) -> list[list[float]]:
    """Merge consecutive masks touching an edge into ``[start, end]`` seconds."""
    spans: list[list[float]] = []
    start: int | None = None
    for index, hit in enumerate(touches):
        if hit and start is None:
            start = index
        elif not hit and start is not None:
            spans.append([round(start / rate, 3), round(index / rate, 3)])
            start = None
    if start is not None:
        spans.append([round(start / rate, 3), round(len(touches) / rate, 3)])
    return spans


def robust_bounds(
    samples: Sequence[tuple[int, int, int, int]],
    *,
    percentile: float = 10.0,
    top_margin: int = 4,
    min_samples: int = 30,
) -> tuple[int, int, int, int] | None:
    """Compute ``(x, y, width, height)`` rejecting brief intro/outro/transition outlier frames.

    A 2-hour stream often includes a 1-2 minute intro graphic or scene transition where the entire
    window lights up; taking a raw min/max union expands ``top`` to 0 and leaves a large empty band
    above the character for the entire recording. For streams with at least ``min_samples`` opaque
    frames, taking the ``percentile`` / ``100 - percentile`` envelope with ``top_margin`` keeps
    normal head motion inside the box while ignoring transient full-window frames. The tenth
    percentile also keeps a wide, off-centre gesture in a tenth of the frames from widening the box
    to the window edge (found 2026-12-19: c0002's box was the whole window, shifting her right).
    """
    if not samples:
        return None
    if len(samples) < min_samples:
        left = min(box[0] for box in samples)
        top = min(box[1] for box in samples)
        right = max(box[2] for box in samples)
        bottom = max(box[3] for box in samples)
    else:
        arr = np.asarray(samples, dtype=np.float64)
        left = max(0, int(np.floor(np.percentile(arr[:, 0], percentile))))
        top = max(0, int(np.floor(np.percentile(arr[:, 1], percentile))) - top_margin)
        right = int(np.ceil(np.percentile(arr[:, 2], 100.0 - percentile)))
        bottom = int(np.ceil(np.percentile(arr[:, 3], 100.0 - percentile)))
    if right - left < 2 or bottom - top < 2:
        return None
    return (left, top, right - left, bottom - top)


def character_bounds(
    mask: NDArray[np.uint8], found: tuple[int, int, int, int] | None
) -> tuple[int, int, int, int] | None:
    """The frame's silhouette box, or None when the mask fills the window (an irregular frame)."""
    if found is None:
        return None
    if float(np.count_nonzero(mask >= MASK_LEVEL)) / mask.size >= FULL_WINDOW_SHARE:
        return None
    return found


def update_bounds(
    bounds: list[int] | None, mask: NDArray[np.uint8], *, level: int = MASK_LEVEL
) -> list[int] | None:
    """Expand ``[left, top, right, bottom]`` to cover every opaque pixel in ``mask``."""
    found = frame_bounds(mask, level=level)
    if found is None:
        return bounds
    left, top, right, bottom = found
    if bounds is None:
        return [left, top, right, bottom]
    return [
        min(bounds[0], left),
        min(bounds[1], top),
        max(bounds[2], right),
        max(bounds[3], bottom),
    ]


def reuse(
    directory: Path,
    source: Path,
    window: tuple[int, int, int, int],
    *,
    seconds: float,
    ffmpeg: str = "ffmpeg",
) -> LocalMatte | None:
    """A local matte movie already read for this source, linked into ``directory``.

    A layout change makes a new directory for the copy; the masks themselves only depend on the
    source and the reading window, so the movie is hard-linked rather than read again. Her bounds
    and centre are measured from the movie under the current rules."""
    receipt = directory / MASKS_RECORD
    if receipt.is_file():
        return None
    for held in sorted(directory.parent.glob("layout-*/" + MASKS_RECORD)):
        if held.parent == directory:
            continue
        try:
            recorded = record(json.loads(held.read_text(encoding="utf-8")))
        except (OSError, ValueError):
            continue
        movie_name = recorded.get("movie")
        movie = held.parent / str(movie_name)
        backend = recorded.get("backend")
        if (
            not isinstance(movie_name, str)
            or not movie.is_file()
            or not isinstance(backend, str)
            or not backend.startswith("local-anime-seg-mps")
            or recorded.get("window") != list(window)
            or recorded.get("sourceSize") != source.stat().st_size
            or not isinstance(recorded.get("seconds"), (int, float))
            or abs(float(str(recorded["seconds"])) - seconds) > 1.0
            or not isinstance(recorded.get("count"), int)
        ):
            continue
        target = directory / MASKS_MOVIE
        target.unlink(missing_ok=True)
        try:
            target.hardlink_to(movie)
        except OSError:
            # Another volume (the deliverables live on the external SSD): copy the ~40 MB movie.
            shutil.copyfile(movie, target)
        box, center_x = measure_movie(target, (window[2], window[3]), ffmpeg=ffmpeg)
        band = recorded.get("edgeBand")
        if isinstance(band, dict) and float(str(band.get("mean", 0.0))) > EDGE_BAND_LIMIT:
            target.unlink(missing_ok=True)
            raise ReplayError(
                f"Local matte edge is too loose: mean soft band {band.get('mean')}px exceeds"
                f" {EDGE_BAND_LIMIT}px"
            )
        written = {
            **recorded,
            "bounds": list(box),
            "centerX": center_x,
            "movie": MASKS_MOVIE,
        }
        receipt.write_text(json.dumps(written, indent=1) + "\n", encoding="utf-8")
        touches = recorded.get("touches")
        return LocalMatte(
            path=target,
            bounds=box,
            rate=int(str(recorded.get("rate") or RATE)),
            count=int(str(recorded["count"])),
            touches=touches if isinstance(touches, dict) else {},
            center_x=center_x,
        )
    return None


def measure_movie(
    movie: Path, window_size: tuple[int, int], *, ffmpeg: str = "ffmpeg"
) -> tuple[tuple[int, int, int, int], int]:
    """Her robust bounds and median centre measured from an existing mask movie."""
    width, height = window_size
    command = [
        ffmpeg,
        "-v",
        "error",
        "-nostdin",
        "-i",
        str(movie),
        "-f",
        "rawvideo",
        "-pix_fmt",
        "gray",
        "-",
    ]
    proc = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert proc.stdout is not None
    samples: list[tuple[int, int, int, int]] = []
    try:
        while True:
            buf = proc.stdout.read(width * height)
            if len(buf) < width * height:
                break
            mask = np.frombuffer(buf, dtype=np.uint8).reshape(height, width)
            sample = character_bounds(mask, frame_bounds(mask))
            if sample is not None:
                samples.append(sample)
    finally:
        proc.stdout.close()
        proc.wait()
    box = robust_bounds(samples)
    if box is None:
        raise ReplayError("The cached local matte has no character silhouette in the window")
    center_x = round(float(np.median([(left + right) / 2 for left, _, right, _ in samples])))
    return box, center_x


def load_mps_predictor(model_dir: Path) -> Predict:  # pragma: no cover - requires real checkpoint
    """Load the verified ``ISNetDIS`` checkpoint onto Apple Silicon MPS in bfloat16."""
    import torch  # noqa: PLC0415

    if not torch.backends.mps.is_available():
        raise ReplayError("Apple Silicon MPS is not available for local anime-seg matting")
    script, checkpoint = verified_model_paths(model_dir)
    spec = importlib.util.spec_from_file_location("replay_isnet_dis", str(script))
    if spec is None or spec.loader is None:
        raise ReplayError(f"Could not load model module from {script}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    model = module.ISNetDIS()
    ckpt = torch.load(str(checkpoint), map_location="cpu", weights_only=False)
    state = ckpt.get("state_dict", ckpt) if isinstance(ckpt, dict) else ckpt
    cleaned = {
        key[4:] if key.startswith("net.") else key: value
        for key, value in state.items()
        if isinstance(key, str) and (key.startswith("net.") or not key.startswith("gt_encoder."))
    }
    model.load_state_dict(cleaned, strict=True)
    model.eval().to("mps", dtype=torch.bfloat16)

    def predict(batch: NDArray[np.float32]) -> NDArray[np.float32]:
        tensor = torch.from_numpy(batch).to("mps", dtype=torch.bfloat16)
        with torch.inference_mode():
            output = model(tensor)[0][0].sigmoid()
            return np.asarray(output.float().cpu().numpy(), dtype=np.float32)

    return predict


def probe_frame_size(source: Path, ffprobe: str) -> tuple[int, int]:
    """Read ``(width, height)`` of ``source``'s primary video stream."""
    result = subprocess.run(
        [
            ffprobe,
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=width,height",
            "-of",
            "json",
            str(source),
        ],
        capture_output=True,
        text=True,
        check=True,
        stdin=subprocess.DEVNULL,
    )
    streams = record(json.loads(result.stdout)).get("streams")
    if not isinstance(streams, list) or not streams or not isinstance(streams[0], dict):
        raise ReplayError(f"No video stream size reported for {source}")
    first = record(streams[0])
    return (int(str(first["width"])), int(str(first["height"])))


def sample_window_frames(
    source: Path,
    window: tuple[int, int, int, int],
    scaled: tuple[int, int],
    *,
    count: int = BG_SAMPLES,
) -> list[NDArray[np.uint8]]:
    """Seek-sample ``count`` evenly-spaced window crops from ``source`` for background modeling."""
    capture = cv2.VideoCapture(str(source))
    if not capture.isOpened():
        return []
    wx, wy, ww, wh = window
    sc_w, sc_h = scaled
    frames: list[NDArray[np.uint8]] = []
    try:
        total = int(capture.get(cv2.CAP_PROP_FRAME_COUNT))
        if total < BG_MIN_SAMPLES:
            return []
        sample_n = min(count, total)
        indices = sorted({int(frac * (total - 1)) for frac in np.linspace(0.05, 0.95, sample_n)})
        for frame_idx in indices:
            capture.set(cv2.CAP_PROP_POS_FRAMES, frame_idx)
            ok, bgr = capture.read()
            if not ok or bgr is None:
                continue
            crop = bgr[wy : wy + wh, wx : wx + ww]
            if crop.shape[0] != wh or crop.shape[1] != ww:
                continue
            rgb = cv2.cvtColor(crop, cv2.COLOR_BGR2RGB)
            frames.append(
                np.asarray(cv2.resize(rgb, (sc_w, sc_h), interpolation=cv2.INTER_LINEAR), np.uint8)
            )
    finally:
        capture.release()
    return frames


def estimate_background(
    source: Path,
    window: tuple[int, int, int, int],
    scaled: tuple[int, int],
    *,
    img_size: int,
    batch_size: int,
    infer: Predict,
    count: int = BG_SAMPLES,
) -> BackgroundModel | None:
    """Pre-sample ``source`` and infer a static background model inside ``window``."""
    samples = sample_window_frames(source, window, scaled, count=count)
    if len(samples) < BG_MIN_SAMPLES:
        return None
    probs: list[NDArray[np.float32]] = []
    for start in range(0, len(samples), max(1, batch_size)):
        batch = samples[start : start + max(1, batch_size)]
        preds = infer(prepare_batch(batch, img_size))
        for idx in range(len(batch)):
            probs.append(unpad_prediction(preds[idx], scaled, img_size))
    return build_background_model(samples, probs)


def iter_window_frames(
    source: Path,
    window: tuple[int, int, int, int],
    scaled: tuple[int, int],
    rate: int,
    *,
    ffmpeg: str,
) -> Iterator[NDArray[np.uint8]]:
    """Stream cropped & scaled RGB uint8 window frames at ``rate`` fps from one FFmpeg pipe."""
    wx, wy, ww, wh = window
    sc_w, sc_h = scaled
    frame_bytes = sc_w * sc_h * 3
    command = [
        ffmpeg,
        "-v",
        "error",
        "-nostdin",
        "-i",
        str(source),
        "-vf",
        f"fps={rate},crop={ww}:{wh}:{wx}:{wy},scale={sc_w}:{sc_h}:flags=bilinear",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "rgb24",
        "-",
    ]
    process = subprocess.Popen(
        command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL
    )
    assert process.stdout is not None
    try:
        while True:
            buf = process.stdout.read(frame_bytes)
            if len(buf) < frame_bytes:
                break
            yield np.frombuffer(buf, dtype=np.uint8).reshape(sc_h, sc_w, 3).copy()
    finally:
        process.stdout.close()
        stderr = process.stderr.read().decode("utf-8", errors="replace") if process.stderr else ""
        if process.stderr is not None:
            process.stderr.close()
        code = process.wait(timeout=60)
        if code != 0:
            raise ReplayError(f"Local matte decode failed ({code}): {stderr.strip()}")


def open_mask_writer(
    output: Path, window_size: tuple[int, int], rate: int, *, ffmpeg: str
) -> subprocess.Popen[bytes]:
    """Start an FFmpeg encoder writing one sequential greyscale MP4 from raw gray frames."""
    width, height = window_size
    command = [
        ffmpeg,
        "-v",
        "error",
        "-nostdin",
        "-y",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "gray",
        "-s",
        f"{width}x{height}",
        "-r",
        str(rate),
        "-i",
        "-",
        "-c:v",
        "libx264",
        "-crf",
        MASK_CRF,
        "-preset",
        MASK_PRESET,
        "-pix_fmt",
        "gray",
        "-movflags",
        "+faststart",
        str(output),
    ]
    return subprocess.Popen(
        command, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE
    )


def read(
    source: Path,
    directory: Path,
    window: tuple[int, int, int, int],
    *,
    seconds: float,
    ffmpeg: str,
    ffprobe: str,
    model_dir: Path | None = None,
    rate: int = RATE,
    img_size: int = IMG_SIZE,
    batch_size: int = BATCH,
    predictor: Predict | None = None,
    reuse: bool = True,
    stabilize: bool = True,
) -> LocalMatte:
    """Generate the single-file matte movie ``directory/masks.mp4`` locally on Apple Silicon MPS."""
    if not source.is_file():
        raise ReplayError(f"The source {source} is not there to read a matte from")
    if window[2] < 8 or window[3] < 8:
        raise ReplayError(f"The matte window {window} is too small to read a silhouette from")
    if rate < 1 or batch_size < 1:
        raise ReplayError("Matte rate and batch size must be positive integers")

    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    source_size = probe_frame_size(source, ffprobe)
    wx = max(0, min(source_size[0] - 8, window[0]))
    wy = max(0, min(source_size[1] - 8, window[1]))
    ww = min(window[2], source_size[0] - wx)
    wh = min(window[3], source_size[1] - wy)
    clamped_window = (wx, wy, ww, wh)
    window_size = (ww, wh)
    scaled = scaled_frame_size(window_size, img_size)
    infer = predictor if predictor is not None else load_mps_predictor(model_dir or MODEL_DIR)

    background = (
        estimate_background(
            source, clamped_window, scaled, img_size=img_size, batch_size=batch_size, infer=infer
        )
        if stabilize
        else None
    )
    post_w = min(scaled[0], window_size[0])
    post_h = min(scaled[1], window_size[1])
    post_size = (post_w, post_h)
    if background is not None and post_size != scaled:
        bg_rgb = cv2.resize(background.rgb, post_size, interpolation=cv2.INTER_AREA).astype(
            np.float32
        )
        bg_valid = (
            cv2.resize(
                background.valid.astype(np.uint8), post_size, interpolation=cv2.INTER_NEAREST
            )
            > 0
        )
        background = BackgroundModel(rgb=bg_rgb, valid=bg_valid)
    stabilizer = TemporalStabilizer() if stabilize else None

    target = directory / MASKS_MOVIE
    partial = directory / f"partial-{MASKS_MOVIE}"
    partial.unlink(missing_ok=True)
    writer = open_mask_writer(partial, window_size, rate, ffmpeg=ffmpeg)
    assert writer.stdin is not None

    # Pipeline CPU post-processing and FFmpeg encoding on a worker thread overlapped with MPS GPU
    # inference, running post-processing at native window resolution (<= scaled) rather than
    # upscaled model space.
    pending_frames: list[NDArray[np.uint8]] = []
    pending_order: list[tuple[NDArray[np.uint8], int | None]] = []
    last_fingerprint: NDArray[np.uint8] | None = None
    last_raw_prob: NDArray[np.float32] | None = None
    last_mask: NDArray[np.uint8] | None = None
    reused_streak = 0
    per_frame_bounds: list[tuple[int, int, int, int]] = []
    edge_bands: list[float] = []
    touch_left: list[bool] = []
    touch_top: list[bool] = []
    irregular = 0
    written = 0
    inferred_count = 0
    reused_count = 0
    started_at = time.monotonic()
    target_masks = max(1, round(seconds * rate))
    post_queue: queue.Queue[tuple[NDArray[np.uint8], NDArray[np.float32]] | None] = queue.Queue(
        maxsize=24
    )
    post_errors: list[BaseException] = []

    def emit_prob(frame: NDArray[np.uint8], prob: NDArray[np.float32]) -> None:
        nonlocal last_mask, irregular, written
        mask = finalize_mask(prob, window_size, rgb=frame if stabilize else None)
        found = frame_bounds(mask)
        sample = character_bounds(mask, found)
        if sample is None:
            irregular += 1
        else:
            per_frame_bounds.append(sample)
        touch_left.append(sample is not None and sample[0] <= 1)
        touch_top.append(sample is not None and sample[1] <= 1)
        band = edge_band(mask)
        if band is not None:
            edge_bands.append(band)
        last_mask = mask
        assert writer.stdin is not None
        writer.stdin.write(mask.tobytes())
        written += 1
        if written % 500 == 0:
            elapsed = max(time.monotonic() - started_at, 1e-6)
            fps = written / elapsed
            eta = max(0.0, (target_masks - written) / max(fps, 1e-6))
            print(
                f"[local-matte] {written}/{target_masks}"
                f" ({100.0 * written / target_masks:.1f}%) {fps:.1f} mask-fps,"
                f" inferred={inferred_count}, reused={reused_count}, eta={eta / 60:.1f}m",
                file=sys.stderr,
                flush=True,
            )

    def post_worker() -> None:
        try:
            while (item := post_queue.get()) is not None:
                raw_frame, raw_prob = item
                if post_size != scaled:
                    frame_p = np.asarray(
                        cv2.resize(raw_frame, post_size, interpolation=cv2.INTER_AREA), np.uint8
                    )
                    prob_p = cv2.resize(raw_prob, post_size, interpolation=cv2.INTER_LINEAR).astype(
                        np.float32
                    )
                else:
                    frame_p, prob_p = raw_frame, raw_prob
                cleaned = suppress_background(frame_p, prob_p, background)
                if stabilizer is not None:
                    for ready_frame, ready_prob in stabilizer.push_with_frame(frame_p, cleaned):
                        emit_prob(ready_frame, ready_prob)
                else:
                    emit_prob(frame_p, cleaned)
            if stabilizer is not None:
                for ready_frame, ready_prob in stabilizer.finish_with_frame():
                    emit_prob(ready_frame, ready_prob)
        except BaseException as exc:
            post_errors.append(exc)

    worker_thread = threading.Thread(target=post_worker, daemon=True)
    worker_thread.start()

    def flush() -> None:
        nonlocal last_raw_prob, inferred_count, reused_count
        if not pending_order:
            return
        if post_errors:
            raise post_errors[0]
        predictions: NDArray[np.float32] | None = None
        if pending_frames:
            predictions = infer(prepare_batch(pending_frames, img_size))
            inferred_count += len(pending_frames)
        for frame, slot in pending_order:
            if slot is not None:
                assert predictions is not None
                raw_prob = unpad_prediction(predictions[slot], scaled, img_size)
                last_raw_prob = raw_prob
            else:
                assert last_raw_prob is not None
                raw_prob = last_raw_prob
                reused_count += 1
            post_queue.put((frame, raw_prob))
        pending_frames.clear()
        pending_order.clear()

    failed = False
    try:
        for frame in iter_window_frames(source, clamped_window, scaled, rate, ffmpeg=ffmpeg):
            fp = window_fingerprint(frame)
            if reuse and reusable(last_fingerprint, fp, reused_streak):
                pending_order.append((frame, None))
                reused_streak += 1
            else:
                pending_order.append((frame, len(pending_frames)))
                pending_frames.append(frame)
                last_fingerprint = fp
                reused_streak = 0
                if len(pending_frames) >= batch_size:
                    flush()
        flush()
        post_queue.put(None)
        worker_thread.join()
        if post_errors:
            raise post_errors[0]
        needed = max(1, round(seconds * rate))
        if last_mask is not None and 0 < written < needed and needed - written <= rate:
            raw_last = last_mask.tobytes()
            while written < needed:
                writer.stdin.write(raw_last)
                written += 1
    except Exception:
        failed = True
        with contextlib.suppress(queue.Full):
            post_queue.put_nowait(None)
        worker_thread.join(timeout=10)
        raise
    finally:
        with contextlib.suppress(BrokenPipeError):
            writer.stdin.close()
        stderr = writer.stderr.read().decode("utf-8", errors="replace") if writer.stderr else ""
        if writer.stderr is not None:
            writer.stderr.close()
        code = writer.wait(timeout=120)
        if failed:
            partial.unlink(missing_ok=True)
            if code != 0:
                print(
                    f"[local-matte] mask encoder exit {code}: {stderr.strip()}",
                    file=sys.stderr,
                    flush=True,
                )
        elif code != 0:
            partial.unlink(missing_ok=True)
            raise ReplayError(f"Local matte encode failed ({code}): {stderr.strip()}")

    if written < max(1, int(seconds * rate) - 1):
        partial.unlink(missing_ok=True)
        raise ReplayError(
            f"Local matte wrote only {written} masks for {seconds:.2f}s at {rate} fps"
        )
    box = robust_bounds(per_frame_bounds)
    if box is None:
        partial.unlink(missing_ok=True)
        raise ReplayError("Local matte found no character silhouette in the window")
    center_x = round(
        float(np.median([(left + right) / 2 for left, _, right, _ in per_frame_bounds]))
    )
    band_mean = float(np.mean(edge_bands)) if edge_bands else 0.0
    band_p90 = float(np.percentile(edge_bands, 90)) if edge_bands else 0.0
    if band_mean > EDGE_BAND_LIMIT:
        partial.unlink(missing_ok=True)
        raise ReplayError(
            f"Local matte edge is too loose: mean soft band {band_mean:.2f}px exceeds"
            f" {EDGE_BAND_LIMIT}px"
        )
    touches = {"left": touch_spans(touch_left, rate), "top": touch_spans(touch_top, rate)}
    partial.replace(target)
    (directory / MASKS_RECORD).write_text(
        json.dumps(
            {
                "window": list(clamped_window),
                "touches": touches,
                "rate": rate,
                "sourceSize": source.stat().st_size,
                "seconds": seconds,
                "count": written,
                "bounds": list(box),
                "centerX": center_x,
                "movie": MASKS_MOVIE,
                "backend": BACKEND,
                "edgeBand": {
                    "mean": round(band_mean, 3),
                    "p90": round(band_p90, 3),
                    "limit": EDGE_BAND_LIMIT,
                },
                "inferred": inferred_count,
                "reused": reused_count,
                "irregular": irregular,
            },
            indent=1,
        )
        + "\n",
        encoding="utf-8",
    )
    return LocalMatte(
        path=target,
        bounds=box,
        rate=rate,
        count=written,
        inferred=inferred_count,
        reused=reused_count,
        touches=touches,
        center_x=center_x,
    )
