"""Show, set and resolve a delivery's caption position, and build its face track.

    python -m replay.caption_position show MOVIE
    python -m replay.caption_position set MOVIE --mode aboveFace --offset-y -40
    python -m replay.caption_position resolve MOVIE
    python -m replay.caption_position check MOVIE
    python -m replay.caption_position faces build WORK-DIR MOVIE
    python -m replay.caption_position faces sample MOVIE TRACK

``set`` changes only the options it is given and keeps the others of the existing
``<stem>.caption-layout.json``; ``resolve`` prints how many titles each basis placed (and with
``--titles`` every resolved title) for the plan beside the movie (``replay.caption_layout_file``).
``check`` exits 1 and lists the resolved titles whose block still leaves the plan's safe margins
and the pairs of drawn rectangles (block or speaker icon) that share pixels, and when the plan's
margins are not this frame size's computed ones. ``compute`` re-derives the plan's line breaks and
caption advances from the SRT, the delivered audio and the pinned morphology, writes it and the
layout beside the movie, then decides the placement the same way (user, 2026-12-06).
"""

import argparse
import json
from collections import Counter
from collections.abc import Sequence
from pathlib import Path

from replay import (
    caption_faces,
    caption_layout_file,
    caption_linguistics,
    caption_plan,
    caption_plan_srt,
    caption_revision,
)
from replay.recordings import record

OPTIONS = {
    "offset_x": "offsetX", "offset_y": "offsetY", "margin": "margin", "face_gap": "faceGap",
    "min_score": "minScore", "max_drift": "maxDrift",
}  # fmt: skip


def zone(plan: dict[str, object]) -> dict[str, object]:
    """The plan's safe margins beside this frame size's computed ones: a chosen one is not one."""
    computed = caption_plan.margins(
        caption_plan.integer(plan["width"], "width"),
        caption_plan.integer(plan["height"], "height"),
    )
    # A plan without a margin is drawn at the computed one (caption_layout_file), so only a
    # stored value that differs from it was chosen by hand.
    stored = {key: plan.get(key, value) for key, value in computed.items()}
    return {"computed": computed, "stored": stored, "matches": stored == computed}


def drawn(movie: Path) -> dict[str, object]:
    """What the delivery draws: the safe zone, the titles leaving it, the pairs that collide."""
    plan = caption_layout_file.read_plan(movie)
    layout, faces = caption_layout_file.read(movie), caption_faces.read(movie)
    # The live name under each icon is the edits' setting, not the plan's (the Viewer hands it
    # to the plan it draws), so a name drawn over a caption is measured here too.
    edits = movie.with_name(movie.stem + ".caption-edits.json")
    label = json.loads(edits.read_text(encoding="utf-8")).get("label") if edits.exists() else None
    assert label is None or isinstance(label, dict)
    found = caption_layout_file.escapes(plan, layout, faces)
    over = caption_layout_file.collisions(plan, layout, faces, label)
    return {
        "titles": len(caption_plan.rows(plan["titles"], "titles")),
        "safeZone": zone(plan),
        "escapes": len(found),
        "escaped": found,
        "collisions": len(over),
        "overlaps": over,
    }


def escaped(report: dict[str, object]) -> bool:
    """Whether a report shows a block out of the safe zone, a collision, or a chosen margin."""
    return bool(
        report["escapes"] or report["collisions"] or not record(report["safeZone"])["matches"]
    )


def digest(path: Path) -> list[tuple[str, tuple[int, ...]]]:
    """Each title's drawn text and advance frames, to count what re-deriving changed."""
    plan = caption_plan.validate(json.loads(path.read_text(encoding="utf-8")))
    return [
        (
            str(title["text"]),
            tuple(
                caption_plan.integer(frame, "graphemeFrames")
                for frame in caption_plan.rows_of(title["graphemeFrames"])
            ),
        )
        for title in caption_plan.rows(plan["titles"], "titles")
    ]


def recomputed(
    movie: Path,
    *,
    style_from: Path | None,
    terms: Sequence[str],
    ffprobe: str,
    music_kept: bool,
) -> dict[str, object]:
    """Re-derive breaks and advances from the SRT, the delivered audio and the pinned morphology,
    write the plan and layout beside the movie, then decide the placement."""
    path = movie.with_suffix(caption_plan.SUFFIX)
    before = digest(path)
    voice = (
        caption_revision.VoiceMap() if music_kept else caption_revision.voice_map("ffmpeg", movie)
    )
    reference = caption_plan.validate(json.loads((style_from or path).read_text(encoding="utf-8")))
    written = caption_plan_srt.write_plan(
        movie,
        reference=reference,
        terms=terms,
        ffprobe=ffprobe,
        music_kept=music_kept,
        voice=voice,
        from_srt=True,
    )
    after = digest(path)
    shared = min(len(before), len(after))
    plan = caption_layout_file.read_plan(movie)
    return {
        "written": written,
        "morphology": str(caption_linguistics.DICTIONARY_PATH),
        "fontSize": caption_plan.real(record(plan["style"])["fontSize"], "fontSize"),
        "cues": len(
            caption_revision.srt_cues(movie.with_suffix(".srt").read_text(encoding="utf-8"))
        ),
        "silences": len(voice.quiet),
        "breaksChanged": sum(1 for i in range(shared) if before[i][0] != after[i][0]),
        "advancesChanged": sum(1 for i in range(shared) if before[i][1] != after[i][1]),
        **drawn(movie),
    }


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("show").add_argument("movie", type=Path)
    changed = commands.add_parser("set")
    changed.add_argument("movie", type=Path)
    changed.add_argument("--mode", choices=caption_layout_file.MODES)
    for option in OPTIONS:
        changed.add_argument(f"--{option.replace('_', '-')}", dest=option, type=float)
    resolved = commands.add_parser("resolve")
    resolved.add_argument("movie", type=Path)
    resolved.add_argument("--titles", action="store_true")
    checked = commands.add_parser("check")
    checked.add_argument("movie", type=Path)
    computed = commands.add_parser("compute")
    computed.add_argument("movie", type=Path)
    computed.add_argument("--style-from", type=Path)
    computed.add_argument("--glossary", action="append", default=[])
    computed.add_argument("--ffprobe", default="ffprobe")
    computed.add_argument("--music-kept", action="store_true")
    face_commands = commands.add_parser("faces").add_subparsers(dest="faces", required=True)
    built = face_commands.add_parser("build")
    built.add_argument("work", type=Path)
    built.add_argument("movie", type=Path)
    sampled = face_commands.add_parser("sample")
    sampled.add_argument("movie", type=Path)
    sampled.add_argument("track", type=Path)
    sampled.add_argument("--ffprobe", default="ffprobe")
    args = parser.parse_args(argv)
    movie = args.movie.resolve()
    if args.command == "show":
        layout = caption_layout_file.read(movie)
        print(json.dumps({**layout, **caption_layout_file.settings(layout)}, indent=1))
    elif args.command == "set":
        layout = dict(caption_layout_file.read(movie))
        if args.mode is not None:
            layout["mode"] = args.mode
        layout.update({key: getattr(args, option) for option, key in OPTIONS.items()
                       if getattr(args, option) is not None})  # fmt: skip
        print(caption_layout_file.write(layout, movie))
    elif args.command == "resolve":
        titles = caption_layout_file.resolve_movie(movie)
        summary: dict[str, object] = {
            "titles": len(titles),
            "basis": dict(Counter(str(t["basis"]) for t in titles)),
        }
        print(json.dumps({**summary, **({"resolved": titles} if args.titles else {})}, indent=1))
    elif args.command == "check":
        report = drawn(movie)
        print(json.dumps(report, indent=1))
        return 1 if escaped(report) else 0
    elif args.command == "compute":
        report = recomputed(
            movie,
            style_from=args.style_from,
            terms=caption_revision.glossary_terms(args.glossary),
            ffprobe=args.ffprobe,
            music_kept=args.music_kept,
        )
        print(json.dumps(report, indent=1))
        return 1 if escaped(report) else 0
    else:
        faces = (
            caption_faces.canvas(movie, args.track.resolve(), args.ffprobe)
            if args.faces == "sample"
            else caption_faces.build(args.work.resolve(), movie)
        )
        print(caption_faces.write(faces, movie))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
