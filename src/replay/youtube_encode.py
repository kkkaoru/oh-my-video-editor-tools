"""YouTube uploads of finished deliveries, encoded by Compressor's own "Publish to YouTube" setting.

The setting (H.264 High, AAC) keeps the source frame up to 4096x2304, so each orientation gets
its own size from its delivery: a vertical delivery is encoded at 1080x1920 or 720x1280 and a
landscape one at 1920x1080 or 1280x720 (720p allowed by the user, 2026-11-02). A delivery of any
other size is refused rather than rescaled, and every output must keep its delivery's size. A
delivery already replaced by its encode (``replay.youtube_master``) is skipped. The output sits
beside the delivery's own folder, at ``<revision>/youtube/<stem>-youtube.mov`` (outside
``delivery``, so the viewers never list it).
Jobs run one at a time, in the order given, through ``replay.compressor_batch``, which records
each submission and resumes a stopped run. Outside a pipeline step (which holds it already),
``--lease DIR`` takes the machine-wide Compressor lease for each movie in turn, so a recording's
caption render waits for at most one encode.

    python -m replay.youtube_encode --state DIR [--lease DIR] MOVIE [MOVIE ...]
"""

import argparse
import json
import os
import subprocess
import sys
from collections.abc import Sequence
from contextlib import nullcontext
from pathlib import Path

from replay import compressor_guard, gpu_lease
from replay.compressor_batch import COMPRESSOR
from replay.core import ReplayError

SETTINGS = Path(
    "/Applications/Compressor Creator Studio.app/Contents/PlugIns/Compressor/CompressorKit.bundle"
    "/Contents/Frameworks/Compressor.framework/Versions/A/Frameworks/StompUI.framework/Versions/A"
    "/Resources/BuiltInSettings/Publish to YouTube/WebShareName.compressorsetting"
)
SIZES = {
    "vertical": frozenset({(1080, 1920), (720, 1280)}),
    "landscape": frozenset({(1920, 1080), (1280, 720)}),
}
DIRECTORY = "youtube"
SUFFIX = "-youtube.mov"
NAME_LIMIT = 120
SANDBOX_REFUSAL = "Compressor cannot write into"  # compressor_batch's refusal, verbatim


def video_encoder() -> Path:
    """The native Swift/VideoToolbox/Metal encoder used when Compressor cannot write."""
    override = os.environ.get("REPLAY_VIDEO_ENCODER")
    candidates = [Path(override)] if override else []
    root = Path(__file__).resolve().parents[2]
    candidates += [
        root / "native/caption-render/.build/release/video-encode",
        root / "native/caption-render/.build/arm64-apple-macosx/release/video-encode",
        root / "native/caption-render/.build/debug/video-encode",
    ]
    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate
    raise ReplayError(
        "Swift video-encode is not built; run "
        "`swift build --package-path native/caption-render --product video-encode -c release`"
    )


def frame(movie: Path, ffprobe: str) -> tuple[int, int]:
    found = subprocess.run(
        [ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height",
         "-of", "csv=p=0", str(movie)],
        capture_output=True, text=True, check=True,
    ).stdout.strip()  # fmt: skip
    # ffprobe 9 prints a stream group's copy of the stream too (Compressor's movies with a
    # timecode track): "1080,1920\n\n1080,1920". The first line is the stream itself.
    width, _, height = found.splitlines()[0].partition(",") if found else ("", "", "")
    return int(width), int(height)


def orientation(movie: Path, ffprobe: str) -> str:
    """The delivery's orientation, refused unless it has that orientation's YouTube size."""
    size = frame(movie, ffprobe)
    for name, sizes in SIZES.items():
        if size in sizes:
            return name
    raise ReplayError(f"{movie.name} is {size[0]}x{size[1]}, not a 1080p or 720p frame")


def allowed(size: tuple[int, int]) -> bool:
    return any(size in sizes for sizes in SIZES.values())


def output_of(movie: Path) -> Path:
    return movie.parents[1] / DIRECTORY / f"{movie.stem}{SUFFIX}"


def job_name(movie: Path) -> str:
    """A Compressor job name from the delivery's own (ASCII) name."""
    name = movie.stem.removesuffix("-review")
    return name[-NAME_LIMIT:].lstrip("-_.")


def swift_encode(movie: Path, output: Path, encoder: Path) -> None:
    """Encode with the native Swift/VideoToolbox/Metal encoder (no Python/FFmpeg encode)."""
    # CaptionExport only stages .mp4 outputs; the YouTube delivery beside the revision keeps
    # its .mov name, so encode through a hidden .mp4 sibling and rename atomically.
    staged = output.with_name(f".{output.stem}.swift-encode.mp4")
    staged.unlink(missing_ok=True)
    try:
        subprocess.run([str(encoder), str(movie), str(staged)], check=True)
        staged.replace(output)
    finally:
        staged.unlink(missing_ok=True)


def encode(
    movies: Sequence[Path], state: Path, *, python: str, ffprobe: str,
    encoder: Path | None = None,
) -> list[Path]:
    """Encode every movie not encoded yet, in order; the outputs, each checked for its size."""
    movies = [movie for movie in movies if movie.exists()]  # the rest became their masters
    for movie in movies:
        orientation(movie, ffprobe)
    expected = {movie: frame(movie, ffprobe) for movie in movies}
    pending = [movie for movie in movies if not output_of(movie).exists()]
    if pending:
        compressor_guard.ensure_controller(COMPRESSOR.parents[2])
        state.mkdir(mode=0o700, parents=True, exist_ok=True)
        jobs = state / "jobs.json"
        rows = [
            {"name": job_name(movie), "source": str(movie), "preset": str(SETTINGS),
             "output": str(output_of(movie))}
            for movie in pending
        ]  # fmt: skip
        jobs.write_text(json.dumps({"jobs": rows}, indent=1) + "\n", encoding="utf-8")
        for movie in pending:
            output_of(movie).parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        batch = subprocess.run(
            [python, "-B", "-m", "replay.compressor_batch", str(jobs), "--state",
             str(state / "state"), "--batch-name", "YouTube", "--in-flight", "1",
             "--executable", str(COMPRESSOR)],
            check=False, capture_output=True, text=True,
        )  # fmt: skip
        sys.stderr.write(batch.stderr or "")
        missing = [movie for movie in pending if not output_of(movie).exists()]
        if missing and SANDBOX_REFUSAL in (batch.stderr or ""):
            chosen = encoder or video_encoder()
            for movie in missing:
                swift_encode(movie, output_of(movie), chosen)
        elif batch.returncode != 0:
            raise ReplayError(f"Compressor batch failed ({batch.returncode}); inspect {state}")
    for movie, size in expected.items():
        if frame(output_of(movie), ffprobe) != size:
            raise ReplayError(f"{output_of(movie)} is not {size[0]}x{size[1]}")
    return [output_of(movie) for movie in movies]


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("movies", type=Path, nargs="+")
    parser.add_argument("--state", type=Path, required=True)
    parser.add_argument("--ffprobe", default="ffprobe")
    parser.add_argument("--encoder", type=Path, help="the Swift video-encode binary")
    parser.add_argument("--lease", type=Path, help="the Compressor lease directory, per movie")
    args = parser.parse_args(argv)
    for movie in args.movies:
        held = (
            nullcontext()
            if args.lease is None
            else gpu_lease.lease(args.lease, job_name(movie), step="youtube-encode")
        )
        with held:
            for path in encode(
                [movie], args.state, python=sys.executable, ffprobe=args.ffprobe,
                encoder=args.encoder,
            ):
                print(path, flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
