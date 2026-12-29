"""Reviewed-template mascot face supplement for a delivery's face track.

A non-human mascot (for example a penguin plush) is not detected by the avatar-face YOLO
checkpoint or Apple Vision. A reviewer gives one face box on one delivery frame; template matching
tracks that face over the requested delivery frames and writes a source-bound supplement that
``replay.caption_faces`` merges with the YOLO track. Existing human/avatar boxes are kept.
"""

import argparse
import hashlib
import json
import math
from collections.abc import Iterable, Sequence
from pathlib import Path
from typing import Any

import cv2
import numpy as np
from numpy.typing import NDArray

from replay.core import ReplayError

SUPPLEMENT = "face-supplement-v1.json"
VERSION = 1
KEYS = frozenset({"version", "clock", "movie", "width", "height", "rate", "method", "seed", "frames"})
MOVIE_KEYS = frozenset({"name", "sha256"})
SEED_KEYS = frozenset({"frame", "box", "templateSha256"})
FRAME_KEYS = frozenset({"frame", "box"})
METHOD = "reviewed-template-track-v1"
Image = NDArray[np.uint8]


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def _integer(value: object, name: str) -> int:
    if type(value) is not int or value < 0:
        raise ReplayError(f"{name} must be a non-negative integer")
    return value


def _real(value: object, name: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ReplayError(f"{name} must be a finite number")
    number = float(value)
    if not math.isfinite(number):
        raise ReplayError(f"{name} must be a finite number")
    return number


def _box(value: object, *, width: int, height: int, name: str) -> list[float]:
    if not isinstance(value, list) or len(value) not in (4, 5):
        raise ReplayError(f"{name} must be [x1, y1, x2, y2] or [x1, y1, x2, y2, score]")
    x1, y1, x2, y2 = (_real(item, name) for item in value[:4])
    if not (0 <= x1 < x2 <= width and 0 <= y1 < y2 <= height):
        raise ReplayError(f"{name} must lie inside the delivery canvas")
    if len(value) == 5:
        score = _real(value[4], name)
        if not 0 < score <= 1:
            raise ReplayError(f"{name} score must be in (0, 1]")
        return [x1, y1, x2, y2, score]
    return [x1, y1, x2, y2]


def validate(value: object, *, movie_sha: str, width: int, height: int, rate: int) -> dict[str, Any]:
    """Validate one supplement against its movie and canvas."""
    data = value if isinstance(value, dict) else None
    if data is None or set(data) != KEYS:
        raise ReplayError(f"A face supplement has exactly {', '.join(sorted(KEYS))}")
    if data["version"] != VERSION or data["clock"] != "delivery" or data["method"] != METHOD:
        raise ReplayError("Unsupported face supplement version, clock or method")
    movie = data["movie"]
    if not isinstance(movie, dict) or set(movie) != MOVIE_KEYS:
        raise ReplayError(f"A face supplement movie has exactly {', '.join(sorted(MOVIE_KEYS))}")
    if not isinstance(movie["name"], str) or not movie["name"] or movie["sha256"] != movie_sha:
        raise ReplayError("The face supplement names another movie")
    if (
        _integer(data["width"], "width") != width
        or _integer(data["height"], "height") != height
        or _integer(data["rate"], "rate") != rate
    ):
        raise ReplayError("The face supplement is on another canvas or rate")
    seed = data["seed"]
    if not isinstance(seed, dict) or set(seed) != SEED_KEYS:
        raise ReplayError(f"A face supplement seed has exactly {', '.join(sorted(SEED_KEYS))}")
    _integer(seed["frame"], "seed frame")
    _box(seed["box"], width=width, height=height, name="seed box")
    if not isinstance(seed["templateSha256"], str) or len(seed["templateSha256"]) != 64:
        raise ReplayError("A face supplement seed needs the template sha256")
    frames = data["frames"]
    if not isinstance(frames, list) or not frames:
        raise ReplayError("A face supplement needs frames")
    previous = -1
    for row in frames:
        if not isinstance(row, dict) or set(row) != FRAME_KEYS:
            raise ReplayError(f"A face supplement frame has exactly {', '.join(sorted(FRAME_KEYS))}")
        frame = _integer(row["frame"], "frame")
        if frame <= previous:
            raise ReplayError("Face supplement frames must be strictly ordered")
        _box(row["box"], width=width, height=height, name="frame box")
        previous = frame
    return data


def merge(faces: dict[str, Any], supplement: object, *, movie_sha: str) -> dict[str, Any]:
    """Append the supplement's boxes to the matching version-2 face samples, keeping all others."""
    if faces.get("version") != 2:
        raise ReplayError("A face supplement needs a version-2 face track")
    data = validate(
        supplement,
        movie_sha=movie_sha,
        width=int(str(faces["width"])),
        height=int(str(faces["height"])),
        rate=int(str(faces["rate"])),
    )
    samples = faces["samples"]
    if not isinstance(samples, list):
        raise ReplayError("A face track needs samples")
    by_frame = {int(str(sample["frame"])): sample for sample in samples if isinstance(sample, dict)}
    for row in data["frames"]:
        frame = int(str(row["frame"]))
        sample = by_frame.get(frame)
        if sample is None:
            raise ReplayError(f"Face supplement frame {frame} is not in the face track")
        x1, y1, x2, y2, score = (float(item) for item in row["box"])
        boxes = sample["boxes"]
        if not isinstance(boxes, list):
            raise ReplayError("A face sample needs boxes")
        boxes.append({
            "x": round(x1, 2), "y": round(y1, 2),
            "w": round(x2 - x1, 2), "h": round(y2 - y1, 2),
            "score": round(score, 4),
        })
        boxes.sort(key=lambda item: -float(str(item["score"])))
    return faces


def match_box(frame: Image, template: Image, *, threshold: float) -> list[float] | None:
    """Best template match in ``frame`` at or above ``threshold``, as [x1, y1, x2, y2, score]."""
    if not 0 < threshold <= 1:
        raise ReplayError("Template threshold must be in (0, 1]")
    if frame.ndim != 3 or template.ndim != 3 or template.shape[0] > frame.shape[0] or template.shape[1] > frame.shape[1]:
        raise ReplayError("Invalid template or frame shape")
    result = cv2.matchTemplate(frame, template, cv2.TM_CCOEFF_NORMED)
    _, score, _, location = cv2.minMaxLoc(result)
    if score < threshold:
        return None
    x, y = location
    height, width = template.shape[:2]
    return [float(x), float(y), float(x + width), float(y + height), float(score)]


def track_frames(
    frames: Iterable[tuple[int, Image]], *, seed_frame: int, seed_box: Sequence[float],
    wanted: set[int], threshold: float,
) -> tuple[Image, list[dict[str, object]]]:
    """Template from the seed frame, then match each wanted frame at or after it."""
    if len(seed_box) != 4:
        raise ReplayError("Seed box needs [x1, y1, x2, y2]")
    x1, y1, x2, y2 = (int(round(_real(item, "seed box"))) for item in seed_box)
    template: Image | None = None
    rows: list[dict[str, object]] = []
    for number, frame in frames:
        if template is None:
            if number != seed_frame:
                continue
            if frame.ndim != 3 or not (0 <= x1 < x2 <= frame.shape[1] and 0 <= y1 < y2 <= frame.shape[0]):
                raise ReplayError("Seed box must lie inside the seed frame")
            template = np.ascontiguousarray(frame[y1:y2, x1:x2])
            continue
        if number not in wanted:
            continue
        found = match_box(frame, template, threshold=threshold)
        if found is not None:
            rows.append({"frame": number, "box": [round(value, 2) for value in found]})
    if template is None:
        raise ReplayError("The seed frame was not decoded")
    return template, rows


def build(
    movie: Path, output: Path, *, seed_frame: int, seed_box: Sequence[float],
    frames_from: Path, start: int, end: int, threshold: float,
    capture_factory: Any = cv2.VideoCapture,
) -> Path:
    """Track the seed over the sample frames of ``frames_from`` in [start, end] and write JSON."""
    source = json.loads(frames_from.read_text(encoding="utf-8"))
    width, height, rate = int(source["width"]), int(source["height"]), int(source["rate"])
    samples = source["samples"]
    if not isinstance(samples, list):
        raise ReplayError("Frames-from needs samples")
    wanted = {
        int(sample["frame"]) for sample in samples
        if isinstance(sample, dict) and start <= int(sample["frame"]) <= end
    }
    if not wanted:
        raise ReplayError("No sample frames in the requested range")
    capture = capture_factory(str(movie))
    if not capture.isOpened():
        raise ReplayError(f"Cannot decode {movie}")
    try:
        actual_width = int(capture.get(cv2.CAP_PROP_FRAME_WIDTH))
        actual_height = int(capture.get(cv2.CAP_PROP_FRAME_HEIGHT))
        if (actual_width, actual_height) != (width, height):
            raise ReplayError("The face track and movie canvas differ")
        last = max(max(wanted), seed_frame)

        def frames() -> Iterable[tuple[int, Image]]:
            number = 0
            while number <= last:
                ok, frame = capture.read()
                if not ok:
                    return
                yield number, frame
                number += 1

        template, rows = track_frames(
            frames(), seed_frame=seed_frame, seed_box=seed_box, wanted=wanted, threshold=threshold
        )
    finally:
        capture.release()
    digest = hashlib.sha256(template.tobytes()).hexdigest()
    document = {
        "version": VERSION, "clock": "delivery",
        "movie": {"name": movie.name, "sha256": sha256(movie)},
        "width": width, "height": height, "rate": rate, "method": METHOD,
        "seed": {"frame": seed_frame, "box": [int(round(value)) for value in seed_box],
                 "templateSha256": digest},
        "frames": rows,
    }
    validate(document, movie_sha=document["movie"]["sha256"], width=width, height=height, rate=rate)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(document, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    return output


def parse(argv: Sequence[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("movie", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--seed-frame", type=int, required=True)
    parser.add_argument("--seed-box", type=int, nargs=4, required=True, metavar=("X1", "Y1", "X2", "Y2"))
    parser.add_argument("--frames-from", type=Path, required=True)
    parser.add_argument("--from-frame", type=int, default=0)
    parser.add_argument("--to-frame", type=int, required=True)
    parser.add_argument("--threshold", type=float, default=0.25)
    return parser.parse_args(argv)


def main(argv: Sequence[str] | None = None) -> int:
    args = parse(argv)
    if args.from_frame < 0 or args.to_frame < args.from_frame:
        raise ReplayError("Invalid frame range")
    build(
        args.movie, args.output, seed_frame=args.seed_frame, seed_box=args.seed_box,
        frames_from=args.frames_from, start=args.from_frame, end=args.to_frame,
        threshold=args.threshold,
    )
    print(args.output)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
