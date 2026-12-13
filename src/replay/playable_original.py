"""An AVFoundation-decodable body for an original it cannot open.

The Viewer plays movies with AVPlayer, which decodes H.264 and HEVC only. A YouTube original
downloaded in VP9 opened as 「再生できない形式」 (iN-Xss5bM7Y, 2026-12-08), and ``youtube_original``
now asks yt-dlp for H.264 first so no new original arrives that way. An original already on disk
keeps its undecodable stream as ``<stem>.<codec>.mp4`` and takes an H.264 copy of the same frames
in its place: the audio is copied, so every artifact timed against the original (caption plan,
transcript, source map, completion record) stays valid.

A copy is staged beside the original, verified against it, and only then renamed over it, so an
interrupted run leaves the original openable and the next run finishes the swap.
"""

import argparse
import json
import subprocess
from pathlib import Path

from replay.core import ReplayError
from replay.recordings import record

DECODABLE = frozenset({"h264", "hevc"})
# 1.5x the source's own video bitrate keeps its motion clean, and the floor covers a live stream
# whose VP9 ran at 774 kbps (iN-Xss5bM7Y): re-encoded at 2 Mbps it does not block.
BITRATE_FLOOR = 2_000_000
BITRATE_SCALE = 1.5
# A copy of the same frames ends within a frame of the source.
TOLERANCE_SECONDS = 0.2


def streams(found: dict[str, object]) -> list[dict[str, object]]:
    listed = found.get("streams")
    if not isinstance(listed, list):
        raise ReplayError("ffprobe reported no streams")
    return [record(item) for item in listed]


def shape(ffprobe: str, movie: Path) -> tuple[str, int, float, bool]:
    """The video codec, its bitrate, the movie's duration, and whether it carries sound."""
    found = record(
        json.loads(
            subprocess.run(
                [
                    ffprobe,
                    "-v",
                    "error",
                    "-show_entries",
                    "stream=codec_type,codec_name,bit_rate:format=duration,size",
                    "-of",
                    "json",
                    str(movie),
                ],
                capture_output=True,
                text=True,
                check=True,
            ).stdout
        )
    )
    listed = streams(found)
    video = [item for item in listed if item.get("codec_type") == "video"]
    if not video:
        raise ReplayError(f"{movie.name} has no video stream")
    container = record(found.get("format", {}))
    duration = float(str(container.get("duration", 0)))
    bitrate = int(str(video[0].get("bit_rate") or 0))
    if bitrate <= 0 and duration > 0:
        bitrate = int(int(str(container.get("size", 0))) * 8 / duration)
    return (
        str(video[0].get("codec_name", "")),
        bitrate,
        duration,
        any(item.get("codec_type") == "audio" for item in listed),
    )


def encoder(ffmpeg: str) -> list[str]:
    """The H.264 encoder this ffmpeg has: VideoToolbox where it exists, libx264 otherwise."""
    listed = subprocess.run(
        [ffmpeg, "-hide_banner", "-encoders"], capture_output=True, text=True, check=True
    ).stdout
    if "h264_videotoolbox" in listed:
        return ["-c:v", "h264_videotoolbox"]
    return ["-c:v", "libx264", "-preset", "veryfast"]


def kept_name(movie: Path, codec: str) -> Path:
    return movie.with_name(f"{movie.stem}.{codec}{movie.suffix}")


def replace(movie: Path, ffprobe: str = "ffprobe", ffmpeg: str = "ffmpeg") -> Path:
    """Give `movie` an H.264 body, keeping its undecodable stream beside it. Idempotent."""
    codec, bitrate, duration, sound = shape(ffprobe, movie)
    if codec in DECODABLE:
        return movie
    kept = kept_name(movie, codec)
    if kept.exists():
        raise ReplayError(f"{kept.name} already holds the undecodable stream")
    staged = movie.with_name(f".{movie.stem}.playable{movie.suffix}")
    if not staged.exists():
        target = max(BITRATE_FLOOR, int(bitrate * BITRATE_SCALE))
        subprocess.run(
            [
                ffmpeg,
                "-nostdin",
                "-loglevel",
                "error",
                "-y",
                "-i",
                str(movie),
                "-map",
                "0:v:0",
                "-map",
                "0:a?",
                *encoder(ffmpeg),
                "-b:v",
                str(target),
                "-maxrate",
                str(target * 2),
                "-bufsize",
                str(target * 4),
                # 10-bit originals lose depth here; none of them is 10-bit yet.
                "-pix_fmt",
                "yuv420p",
                "-c:a",
                "copy",
                "-movflags",
                "+faststart",
                str(staged),
            ],
            check=True,
        )
    copied_codec, _, copied_duration, copied_sound = shape(ffprobe, staged)
    if (
        copied_codec != "h264"
        or copied_sound != sound
        or abs(copied_duration - duration) > TOLERANCE_SECONDS
    ):
        staged.unlink(missing_ok=True)
        raise ReplayError(f"The copy of {movie.name} does not match it: {copied_codec}")
    movie.rename(kept)
    staged.rename(movie)
    return movie


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("movie", nargs="+", type=Path)
    parser.add_argument("--ffprobe", default="ffprobe")
    parser.add_argument("--ffmpeg", default="ffmpeg")
    args = parser.parse_args()
    try:
        for movie in args.movie:
            print(replace(movie, args.ffprobe, args.ffmpeg))
    except (ReplayError, OSError, ValueError, subprocess.SubprocessError) as error:
        raise SystemExit(str(error)) from error


if __name__ == "__main__":
    main()
