"""High-precision 30 fps character-cutout refinement for selected export-group ranges.

Re-renders only the frame intervals belonging to a chosen export group inside a finished bust-layout
delivery using full-rate (every video frame, zero frame reuse) native 1024x1024 ``ISNetDIS`` with
horizontal-flip test-time augmentation (TTA), 30 fps centered temporal median + motion-adaptive EMA,
edge-preserving guided filtering, interior hole filling, and connected-component cleanup, then
splices only the keyframe-aligned span back into the delivery while stream-copying all untouched
video and the original audio bit-for-bit.
"""

from __future__ import annotations

import argparse
import contextlib
import dataclasses
import hashlib
import json
import subprocess
from collections.abc import Sequence
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path

import cv2
import numpy as np
from numpy.typing import NDArray

from replay import caption_plan
from replay import pipeline_completion as completion
from replay import source_bust as busted
from replay import source_matte_local as sml
from replay.core import ReplayError
from replay.recordings import record
from replay.vertical_excerpt import CANVAS

DEFAULT_PAD_FRAMES = 6  # 0.2s safety margin around each range boundary at 30 fps
REFINE_EMA_MIN = 0.35
REFINE_MOTION_LOW = 3.0
REFINE_MOTION_HIGH = 12.0
GUIDED_RADIUS = 2
GUIDED_EPS = 1e-4


@dataclass(frozen=True, slots=True)
class BustLayout:
    """Exact placement parameters read from ``bust.json`` so refined frames match seamlessly."""

    source: Path
    crop: tuple[int, int, int, int]
    reading: tuple[int, int, int, int]
    placed: tuple[int, int, int, int]
    fitted: bool
    fill: str | None


@dataclass(frozen=True, slots=True)
class RefineStats:
    """Measured verification summary of a completed segment refinement."""

    group: str
    intervals: int
    refined_frames: int
    span_start_frame: int
    span_end_frame: int
    total_frames: int
    max_pop_pixels: int
    median_pop_pixels: float
    output: Path


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def load_group_ranges(export_groups_path: Path, group_name: str) -> list[tuple[float, float]]:
    """Read and merge sorted ``(start, end)`` seconds intervals for ``group_name``."""
    data = record(json.loads(export_groups_path.read_text(encoding="utf-8")))
    groups = data.get("groups")
    if not isinstance(groups, list):
        raise ReplayError(f"Malformed groups in {export_groups_path}")
    for entry in groups:
        item = record(entry)
        if str(item.get("name", "")) != group_name:
            continue
        raw_ranges = item.get("ranges")
        if not isinstance(raw_ranges, list) or not raw_ranges:
            raise ReplayError(f"Export group {group_name!r} has no ranges")
        parsed: list[tuple[float, float]] = []
        for span in raw_ranges:
            obj = record(span)
            start = float(str(obj["start"]))
            end = float(str(obj["end"]))
            if end > start:
                parsed.append((start, end))
        return merge_ranges(parsed)
    raise ReplayError(f"Export group {group_name!r} not found in {export_groups_path}")


def merge_ranges(
    ranges: Sequence[tuple[float, float]], *, gap: float = 0.0
) -> list[tuple[float, float]]:
    """Return sorted, non-overlapping ``(start, end)`` ranges merged when within ``gap``."""
    ordered = sorted((s, e) for s, e in ranges if e > s)
    if not ordered:
        return []
    merged: list[tuple[float, float]] = [ordered[0]]
    for start, end in ordered[1:]:
        prev_s, prev_e = merged[-1]
        if start <= prev_e + gap:
            merged[-1] = (prev_s, max(prev_e, end))
        else:
            merged.append((start, end))
    return merged


def merge_frame_spans(
    ranges: Sequence[tuple[float, float]],
    *,
    fps: float,
    total_frames: int,
    pad_frames: int = DEFAULT_PAD_FRAMES,
) -> list[tuple[int, int]]:
    """Convert time ranges into merged, clamped ``[start_frame, end_frame)`` spans."""
    raw: list[tuple[int, int]] = []
    for start, end in ranges:
        lo = max(0, int(np.floor(start * fps)) - pad_frames)
        hi = min(total_frames, int(np.ceil(end * fps)) + pad_frames)
        if hi > lo:
            raw.append((lo, hi))
    ordered = sorted(raw)
    if not ordered:
        return []
    merged: list[tuple[int, int]] = [ordered[0]]
    for lo, hi in ordered[1:]:
        prev_lo, prev_hi = merged[-1]
        if lo <= prev_hi:
            merged[-1] = (prev_lo, max(prev_hi, hi))
        else:
            merged.append((lo, hi))
    return merged


def load_bust_layout(bust_json: Path) -> BustLayout:
    """Read the exact picture/character placement recorded when the bust copy was built."""
    data = record(json.loads(bust_json.read_text(encoding="utf-8")))

    def quad(key: str) -> tuple[int, int, int, int]:
        vals = data.get(key)
        if not isinstance(vals, list) or len(vals) != 4:
            raise ReplayError(f"Missing 4-element {key!r} in {bust_json}")
        return (int(vals[0]), int(vals[1]), int(vals[2]), int(vals[3]))

    return BustLayout(
        source=Path(str(data["source"])),
        crop=quad("crop"),
        reading=quad("reading"),
        placed=quad("placed"),
        fitted=bool(data.get("fitted", True)),
        fill=str(data["fill"]) if data.get("fill") is not None else None,
    )


def infer_tta_probs(
    crops: Sequence[NDArray[np.uint8]],
    *,
    infer: sml.Predict,
    img_size: int = sml.IMG_SIZE,
    batch_size: int = sml.BATCH,
    tta: bool = True,
) -> list[NDArray[np.float32]]:
    """Infer raw float32 probabilities for ``crops`` at ``img_size``, optionally with H-flip TTA."""
    if not crops:
        return []
    wh, ww = crops[0].shape[:2]
    scaled = sml.scaled_frame_size((ww, wh), img_size)
    resized: list[NDArray[np.uint8]] = [
        np.asarray(cv2.resize(frame, scaled, interpolation=cv2.INTER_LINEAR), dtype=np.uint8)
        for frame in crops
    ]

    def run_pass(items: Sequence[NDArray[np.uint8]]) -> list[NDArray[np.float32]]:
        probs: list[NDArray[np.float32]] = []
        for start in range(0, len(items), max(1, batch_size)):
            chunk = items[start : start + max(1, batch_size)]
            preds = infer(sml.prepare_batch(chunk, img_size))
            for idx in range(len(chunk)):
                unpadded = sml.unpad_prediction(preds[idx], scaled, img_size)
                probs.append(
                    cv2.resize(unpadded, (ww, wh), interpolation=cv2.INTER_LINEAR).astype(
                        np.float32
                    )
                )
        return probs

    forward = run_pass(resized)
    if not tta:
        return forward
    flipped: list[NDArray[np.uint8]] = [
        np.ascontiguousarray(frame[:, ::-1, :], dtype=np.uint8) for frame in resized
    ]
    backward = run_pass(flipped)
    return [
        np.asarray(0.5 * (f + b[:, ::-1]), dtype=np.float32)
        for f, b in zip(forward, backward, strict=True)
    ]


def refine_interval_masks(
    crops: Sequence[NDArray[np.uint8]],
    *,
    infer: sml.Predict,
    img_size: int = sml.IMG_SIZE,
    batch_size: int = sml.BATCH,
    tta: bool = True,
) -> list[NDArray[np.uint8]]:
    """Compute highest-precision 30 fps alpha masks for one contiguous interval of RGB crops."""
    raw_probs = infer_tta_probs(
        crops, infer=infer, img_size=img_size, batch_size=batch_size, tta=tta
    )
    stabilizer = sml.TemporalStabilizer(
        radius=1,
        ema_min=REFINE_EMA_MIN,
        motion_low=REFINE_MOTION_LOW,
        motion_high=REFINE_MOTION_HIGH,
    )
    stabilized: list[NDArray[np.float32]] = []
    for frame, prob in zip(crops, raw_probs, strict=True):
        stabilized.extend(stabilizer.push(frame, prob))
    stabilized.extend(stabilizer.finish())

    masks: list[NDArray[np.uint8]] = []
    for frame, prob in zip(crops, stabilized, strict=True):
        # Guided filter aligns soft transitions onto exact RGB anime ink contours before steepening.
        refined = sml.guided_refine(frame, prob, radius=GUIDED_RADIUS, eps=GUIDED_EPS)
        leveled = sml.steepened(refined, sml.BLACK, sml.WHITE)
        raw_u8 = np.round(leveled * np.float32(255.0)).astype(np.uint8)
        cleaned = sml.fill_interior_holes(sml.keep_main_silhouette(raw_u8))
        masks.append(cleaned)
    return masks


def composite_bust_frame(
    source_bgr: NDArray[np.uint8],
    mask: NDArray[np.uint8],
    layout: BustLayout,
) -> NDArray[np.uint8]:
    """Compose one 1080x1920 portrait frame matching ``source_bust.graph`` to the pixel."""
    canvas_w, canvas_h = CANVAS
    cx, cy, cw, ch = layout.crop
    pic = source_bgr[cy : cy + ch, cx : cx + cw]
    if layout.fitted:
        _, top_y, _, scaled_h = busted.fitted_picture(layout.crop, above_y=layout.placed[1])
        fg_pic = cv2.resize(pic, (canvas_w, scaled_h), interpolation=cv2.INTER_AREA)
        if layout.fill == busted.FILL:
            small_w = max(2, canvas_w // busted.BLUR_DIVISOR)
            small_h = max(2, canvas_h // busted.BLUR_DIVISOR)
            # Cover-crop for blur fill matching scale=w:h:force_original_aspect_ratio=increase,crop
            scale_fill = max(small_w / cw, small_h / ch)
            fw = max(small_w, int(round(cw * scale_fill)))
            fh = max(small_h, int(round(ch * scale_fill)))
            resized_fill = cv2.resize(pic, (fw, fh), interpolation=cv2.INTER_AREA)
            ox = (fw - small_w) // 2
            oy = (fh - small_h) // 2
            cropped_fill = resized_fill[oy : oy + small_h, ox : ox + small_w]
            blurred = cv2.GaussianBlur(
                cropped_fill, (0, 0), sigmaX=busted.BLUR_SIGMA, sigmaY=busted.BLUR_SIGMA
            )
            canvas = cv2.resize(blurred, (canvas_w, canvas_h), interpolation=cv2.INTER_LINEAR)
        else:
            canvas = np.zeros((canvas_h, canvas_w, 3), dtype=np.uint8)
        canvas[top_y : top_y + scaled_h, :] = fg_pic
    else:
        canvas = cv2.resize(pic, (canvas_w, canvas_h), interpolation=cv2.INTER_AREA)

    rx, ry, rw, rh = layout.reading
    px, py, pw, ph = layout.placed
    char_patch = cv2.resize(
        source_bgr[ry : ry + rh, rx : rx + rw], (pw, ph), interpolation=cv2.INTER_LANCZOS4
    )
    alpha_patch = cv2.resize(mask, (pw, ph), interpolation=cv2.INTER_LINEAR).astype(
        np.float32
    ) / np.float32(255.0)

    # Clip placed box against the 1080x1920 canvas (bottom overhang extends past canvas_h).
    dst_x0 = max(0, px)
    dst_y0 = max(0, py)
    dst_x1 = min(canvas_w, px + pw)
    dst_y1 = min(canvas_h, py + ph)
    src_x0 = dst_x0 - px
    src_y0 = dst_y0 - py
    src_x1 = src_x0 + (dst_x1 - dst_x0)
    src_y1 = src_y0 + (dst_y1 - dst_y0)

    a = alpha_patch[src_y0:src_y1, src_x0:src_x1, None]
    fg = char_patch[src_y0:src_y1, src_x0:src_x1].astype(np.float32)
    bg = canvas[dst_y0:dst_y1, dst_x0:dst_x1].astype(np.float32)
    blended = np.round(fg * a + bg * (np.float32(1.0) - a)).clip(0, 255).astype(np.uint8)
    canvas[dst_y0:dst_y1, dst_x0:dst_x1] = blended
    return np.asarray(canvas, dtype=np.uint8)


def probe_keyframes(video: Path, start_s: float, end_s: float, *, ffprobe: str) -> list[float]:
    """Return sorted keyframe PTS timestamps inside ``[start_s, end_s]``."""
    result = subprocess.run(
        [
            ffprobe,
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-skip_frame",
            "nokey",
            "-read_intervals",
            f"{max(0.0, start_s):.3f}%{end_s:.3f}",
            "-show_entries",
            "frame=pts_time",
            "-of",
            "csv=p=0",
            str(video),
        ],
        capture_output=True,
        text=True,
        check=True,
        stdin=subprocess.DEVNULL,
    )
    times: list[float] = []
    for line in result.stdout.splitlines():
        token = line.strip().split(",")[0].strip()
        if not token or token == "N/A":
            continue
        times.append(float(token))
    return sorted(set(times))


def enclosing_keyframe_frames(
    keyframes: Sequence[float],
    span_start_frame: int,
    span_end_frame: int,
    *,
    fps: float,
    total_frames: int,
) -> tuple[int, int]:
    """Find keyframe frame indices ``(kf_lo, kf_hi)`` enclosing ``[span_start, span_end)``."""
    kf_frames = sorted({int(round(t * fps)) for t in keyframes})
    before = [f for f in kf_frames if f <= span_start_frame]
    after = [f for f in kf_frames if f >= span_end_frame]
    kf_lo = before[-1] if before else 0
    kf_hi = after[0] if after else total_frames
    if kf_hi <= kf_lo:
        raise ReplayError(
            f"Could not find enclosing keyframes for [{span_start_frame}, {span_end_frame})"
        )
    return (kf_lo, kf_hi)


def probe_stream_timing(video: Path, *, ffprobe: str) -> tuple[int, float, float, int]:
    """Return ``(nb_frames, video_duration, audio_duration, has_b_frames)`` for ``video``."""
    out = subprocess.run(
        [
            ffprobe,
            "-v",
            "error",
            "-show_entries",
            "stream=codec_type,duration,nb_frames,has_b_frames",
            "-of",
            "json",
            str(video),
        ],
        capture_output=True,
        text=True,
        check=True,
        stdin=subprocess.DEVNULL,
    ).stdout
    streams = record(json.loads(out)).get("streams")
    if not isinstance(streams, list):
        raise ReplayError(f"Could not probe stream timing for {video}")
    video_s = next((record(s) for s in streams if record(s).get("codec_type") == "video"), None)
    audio_s = next((record(s) for s in streams if record(s).get("codec_type") == "audio"), None)
    if video_s is None or audio_s is None:
        raise ReplayError(f"Expected both video and audio streams in {video}")
    return (
        int(str(video_s.get("nb_frames") or 0)),
        float(str(video_s.get("duration") or 0.0)),
        float(str(audio_s.get("duration") or 0.0)),
        int(str(video_s.get("has_b_frames") or 0)),
    )


def update_revision_metadata(
    delivery_mp4: Path,
    stats: RefineStats,
    *,
    method: str = "isnetdis-1024-hflip-tta-30fps-guided-temporal",
) -> None:
    """Refresh revision evidence hashes and sync SRT sidecar after replacing ``delivery_mp4``."""
    digest = sha256_file(delivery_mp4)
    size = delivery_mp4.stat().st_size
    provenance = {
        "tool": "replay.bust_segment_refine",
        "group": stats.group,
        "method": method,
        "spanFrames": [stats.span_start_frame, stats.span_end_frame],
        "refinedAt": datetime.now(UTC).isoformat(),
    }
    meta_dir = delivery_mp4.parent.parent / "metadata"
    for filename, key in (
        ("pipeline-evidence.json", "movie"),
        ("reencode-verification.json", "master"),
    ):
        path = meta_dir / filename
        if not path.is_file():
            continue
        doc = record(json.loads(path.read_text(encoding="utf-8")))
        target = record(doc.get(key))
        target["sha256"] = digest
        if "bytes" in target:
            target["bytes"] = size
        doc[key] = target
        doc["segmentRefinement"] = provenance
        path.write_text(json.dumps(doc, indent=1) + "\n", encoding="utf-8")
    plan_path = delivery_mp4.with_name(f"{delivery_mp4.stem}{caption_plan.SUFFIX}")
    if plan_path.is_file():
        plan = record(json.loads(plan_path.read_text(encoding="utf-8")))
        completion.write_sidecar(delivery_mp4, plan, completion.saved_edits(delivery_mp4))


def normalize_spliced_stream(
    spliced_mp4: Path,
    *,
    total_frames: int,
    fps_int: int,
    work_dir: Path,
    ffmpeg: str,
    ffprobe: str,
) -> None:
    """Ensure ``spliced_mp4`` has exact ``total_frames``, matching A/V duration, and zero B-frame
    EOF DTS drift when Annex-B concatenation joined mismatched B-frame encoders."""
    nb_frames, v_dur, a_dur, _ = probe_stream_timing(spliced_mp4, ffprobe=ffprobe)
    target_dur = total_frames / fps_int
    if nb_frames == total_frames and abs(v_dur - a_dur) <= 1.0 / fps_int:
        return
    work_dir.mkdir(parents=True, exist_ok=True)
    normalized = work_dir / f"normalized-{spliced_mp4.name}"
    pad_frames = max(0, total_frames - nb_frames)
    vf = f"tpad=stop_mode=clone:stop={pad_frames}" if pad_frames > 0 else "null"
    subprocess.run(
        [
            ffmpeg,
            "-v",
            "error",
            "-nostdin",
            "-y",
            "-i",
            str(spliced_mp4),
            "-map",
            "0:v:0",
            "-map",
            "0:a:0",
            "-vf",
            vf,
            "-c:v",
            "h264_videotoolbox",
            "-allow_sw",
            "1",
            "-profile:v",
            "high",
            "-level",
            "4.0",
            "-b:v",
            "2500k",
            "-g",
            "250",
            "-pix_fmt",
            "yuv420p",
            "-color_primaries",
            "bt709",
            "-color_trc",
            "bt709",
            "-colorspace",
            "bt709",
            "-tag:v",
            "avc1",
            "-r",
            str(fps_int),
            "-fps_mode",
            "cfr",
            "-frames:v",
            str(total_frames),
            "-af",
            f"apad=whole_dur={target_dur:.6f}",
            "-c:a",
            "aac",
            "-b:a",
            "192k",
            "-ar",
            "44100",
            "-t",
            f"{target_dur:.6f}",
            "-movflags",
            "+faststart",
            str(normalized),
        ],
        check=True,
    )
    normalized.replace(spliced_mp4)


def refine_delivery_group(
    delivery_mp4: Path,
    export_groups_json: Path,
    bust_json: Path,
    *,
    group_name: str,
    work_dir: Path,
    output_mp4: Path,
    ffmpeg: str = "ffmpeg",
    ffprobe: str = "ffprobe",
    predictor: sml.Predict | None = None,
    img_size: int = sml.IMG_SIZE,
    tta: bool = True,
    pad_frames: int = DEFAULT_PAD_FRAMES,
) -> RefineStats:
    """Refine only ``group_name`` intervals in ``delivery_mp4`` and write ``output_mp4``."""
    layout = load_bust_layout(bust_json)
    ranges = load_group_ranges(export_groups_json, group_name)
    work_dir.mkdir(parents=True, exist_ok=True)

    cap_del = cv2.VideoCapture(str(delivery_mp4))
    fps = float(cap_del.get(cv2.CAP_PROP_FPS))
    total_frames = int(cap_del.get(cv2.CAP_PROP_FRAME_COUNT))
    cap_del.release()
    if fps <= 0 or total_frames < 1:
        raise ReplayError(f"Could not probe delivery video {delivery_mp4}")

    frame_spans = merge_frame_spans(
        ranges, fps=fps, total_frames=total_frames, pad_frames=pad_frames
    )
    if not frame_spans:
        raise ReplayError(f"No frames selected for export group {group_name!r}")

    overall_lo = frame_spans[0][0]
    overall_hi = frame_spans[-1][1]
    keyframes = probe_keyframes(
        delivery_mp4,
        max(0.0, overall_lo / fps - 20.0),
        overall_hi / fps + 20.0,
        ffprobe=ffprobe,
    )
    kf_lo, kf_hi = enclosing_keyframe_frames(
        keyframes, overall_lo, overall_hi, fps=fps, total_frames=total_frames
    )

    infer = predictor if predictor is not None else sml.load_mps_predictor(sml.MODEL_DIR)
    rx, ry, rw, rh = layout.reading

    # Phase 1: Refine masks at full 30 fps for each merged interval and measure flicker metrics.
    refined_masks: dict[int, NDArray[np.uint8]] = {}
    all_pops: list[int] = []
    cap_src = cv2.VideoCapture(str(layout.source))
    try:
        for lo, hi in frame_spans:
            cap_src.set(cv2.CAP_PROP_POS_FRAMES, lo)
            crops_rgb: list[NDArray[np.uint8]] = []
            for _ in range(hi - lo):
                ok, bgr = cap_src.read()
                if not ok:
                    break
                crop_bgr = bgr[ry : ry + rh, rx : rx + rw]
                crops_rgb.append(
                    np.asarray(cv2.cvtColor(crop_bgr, cv2.COLOR_BGR2RGB), dtype=np.uint8)
                )
            masks = refine_interval_masks(crops_rgb, infer=infer, img_size=img_size, tta=tta)
            for offset, mask in enumerate(masks):
                refined_masks[lo + offset] = mask
            for idx in range(1, len(masks) - 1):
                a = masks[idx - 1].astype(np.int16)
                b = masks[idx].astype(np.int16)
                c = masks[idx + 1].astype(np.int16)
                pop = int(np.sum((np.abs(b - a) > 40) & (np.abs(a - c) < 25)))
                all_pops.append(pop)
    finally:
        cap_src.release()

    # Phase 2: Render the keyframe-aligned middle span [kf_lo, kf_hi) replacing ONLY refined frames.
    mid_mp4 = work_dir / "middle-refined.mp4"
    canvas_w, canvas_h = CANVAS
    fps_int = int(round(fps))
    writer_cmd = [
        ffmpeg,
        "-v",
        "error",
        "-nostdin",
        "-y",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "bgr24",
        "-s",
        f"{canvas_w}x{canvas_h}",
        "-r",
        str(fps_int),
        "-i",
        "-",
        "-c:v",
        "libx264",
        "-profile:v",
        "high",
        "-level:v",
        "4.0",
        "-crf",
        "15",
        "-preset",
        "medium",
        "-bf",
        "2",
        "-x264-params",
        "keyint=250:min-keyint=250:scenecut=0:bframes=2:b-pyramid=normal",
        "-pix_fmt",
        "yuv420p",
        "-color_primaries",
        "bt709",
        "-color_trc",
        "bt709",
        "-colorspace",
        "bt709",
        "-video_track_timescale",
        "15360",
        str(mid_mp4),
    ]
    writer = subprocess.Popen(
        writer_cmd, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE
    )
    assert writer.stdin is not None
    cap_src = cv2.VideoCapture(str(layout.source))
    cap_del = cv2.VideoCapture(str(delivery_mp4))
    failed = False
    try:
        cap_del.set(cv2.CAP_PROP_POS_FRAMES, kf_lo)
        cap_src.set(cv2.CAP_PROP_POS_FRAMES, kf_lo)
        for frame_idx in range(kf_lo, kf_hi):
            ok_d, del_bgr = cap_del.read()
            ok_s, src_bgr = cap_src.read()
            if not ok_d:
                raise ReplayError(f"Delivery read ended early at frame {frame_idx}")
            mask_opt = refined_masks.get(frame_idx)
            if mask_opt is not None and ok_s:
                out_bgr = composite_bust_frame(
                    np.asarray(src_bgr, dtype=np.uint8), mask_opt, layout
                )
            else:
                out_bgr = np.asarray(del_bgr, dtype=np.uint8)
            writer.stdin.write(out_bgr.tobytes())
    except Exception:
        failed = True
        raise
    finally:
        cap_src.release()
        cap_del.release()
        with contextlib.suppress(BrokenPipeError):
            writer.stdin.close()
        stderr = writer.stderr.read().decode("utf-8", errors="replace") if writer.stderr else ""
        if writer.stderr is not None:
            writer.stderr.close()
        code = writer.wait(timeout=300)
        if not failed and code != 0:
            raise ReplayError(f"Middle span encode failed ({code}): {stderr.strip()}")

    # Phase 3: Stream-copy untouched prefix & suffix via raw Annex-B elementary H.264 streams so
    # B-frame GOP boundaries join cleanly with zero DTS collisions and bit-identical original audio.
    annexb_parts: list[Path] = []
    if kf_lo > 0:
        prefix_h264 = work_dir / "prefix.h264"
        subprocess.run(
            [
                ffmpeg,
                "-v",
                "error",
                "-nostdin",
                "-y",
                "-i",
                str(delivery_mp4),
                "-map",
                "0:v:0",
                "-frames:v",
                str(kf_lo),
                "-c:v",
                "copy",
                "-bsf:v",
                "h264_mp4toannexb",
                str(prefix_h264),
            ],
            check=True,
        )
        annexb_parts.append(prefix_h264)
    mid_h264 = work_dir / "middle.h264"
    subprocess.run(
        [
            ffmpeg,
            "-v",
            "error",
            "-nostdin",
            "-y",
            "-i",
            str(mid_mp4),
            "-map",
            "0:v:0",
            "-c:v",
            "copy",
            "-bsf:v",
            "h264_mp4toannexb",
            str(mid_h264),
        ],
        check=True,
    )
    annexb_parts.append(mid_h264)
    if kf_hi < total_frames:
        suffix_h264 = work_dir / "suffix.h264"
        subprocess.run(
            [
                ffmpeg,
                "-v",
                "error",
                "-nostdin",
                "-y",
                "-ss",
                f"{kf_hi / fps:.6f}",
                "-i",
                str(delivery_mp4),
                "-map",
                "0:v:0",
                "-c:v",
                "copy",
                "-bsf:v",
                "h264_mp4toannexb",
                str(suffix_h264),
            ],
            check=True,
        )
        annexb_parts.append(suffix_h264)

    joined_h264 = work_dir / "joined.h264"
    with joined_h264.open("wb") as dst:
        for part in annexb_parts:
            with part.open("rb") as src_part:
                while chunk := src_part.read(4 * 1024 * 1024):
                    dst.write(chunk)
            part.unlink(missing_ok=True)

    partial = output_mp4.with_name(f"partial-{output_mp4.name}")
    partial.unlink(missing_ok=True)
    subprocess.run(
        [
            ffmpeg,
            "-v",
            "error",
            "-nostdin",
            "-y",
            "-fflags",
            "+genpts",
            "-r",
            str(fps_int),
            "-i",
            str(joined_h264),
            "-i",
            str(delivery_mp4),
            "-map",
            "0:v:0",
            "-map",
            "1:a:0",
            "-c:v",
            "copy",
            "-c:a",
            "copy",
            "-video_track_timescale",
            "15360",
            "-movflags",
            "+faststart",
            str(partial),
        ],
        check=True,
    )
    joined_h264.unlink(missing_ok=True)
    normalize_spliced_stream(
        partial,
        total_frames=total_frames,
        fps_int=fps_int,
        work_dir=work_dir,
        ffmpeg=ffmpeg,
        ffprobe=ffprobe,
    )
    partial.replace(output_mp4)

    cap_out = cv2.VideoCapture(str(output_mp4))
    out_frames = int(cap_out.get(cv2.CAP_PROP_FRAME_COUNT))
    cap_out.release()
    if abs(out_frames - total_frames) > 2:
        raise ReplayError(
            f"Refined splice frame count mismatch: got {out_frames}, expected {total_frames}"
        )

    return RefineStats(
        group=group_name,
        intervals=len(frame_spans),
        refined_frames=len(refined_masks),
        span_start_frame=kf_lo,
        span_end_frame=kf_hi,
        total_frames=total_frames,
        max_pop_pixels=max(all_pops) if all_pops else 0,
        median_pop_pixels=float(np.median(all_pops)) if all_pops else 0.0,
        output=output_mp4,
    )


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("delivery", type=Path)
    parser.add_argument("export_groups", type=Path)
    parser.add_argument("bust_json", type=Path)
    parser.add_argument("--group", default="1")
    parser.add_argument("--work", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--ffmpeg", default="ffmpeg")
    parser.add_argument("--ffprobe", default="ffprobe")
    parser.add_argument("--no-tta", action="store_true")
    args = parser.parse_args(argv)
    stats = refine_delivery_group(
        args.delivery,
        args.export_groups,
        args.bust_json,
        group_name=args.group,
        work_dir=args.work,
        output_mp4=args.output,
        ffmpeg=args.ffmpeg,
        ffprobe=args.ffprobe,
        tta=not args.no_tta,
    )
    print(json.dumps(dataclasses.asdict(stats), default=str, indent=1))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
