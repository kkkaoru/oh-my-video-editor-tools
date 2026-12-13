"""A delivery with a retired revision beside its live one is not ambiguous.

`build_catalog.py` drops a recording when several revisions look like deliveries. The published
catalog already names the live one, so that entry decides it (no per-recording exception).
"""

import importlib.util
import json
import sys
from pathlib import Path
from typing import Any, Protocol, cast

import pytest


class CatalogTool(Protocol):
    """The parts of the builder this test drives."""

    def main(self) -> None: ...

    def parse_srt(self, text: str) -> list[dict[str, str]]: ...


TOOL = Path(__file__).resolve().parents[1] / "web-viewer" / "tools" / "build_catalog.py"
NAME = "replay-7716546155349953332"
STAMP = "2026-12-07_22-00-21_JST"
VID = f"{STAMP}_{NAME}-review"


def load_tool() -> CatalogTool:
    spec = importlib.util.spec_from_file_location("build_catalog_under_test", TOOL)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return cast(CatalogTool, module)


def delivery(root: Path, revision: str) -> Path:
    """A revision's delivery: an SRT with a saved summary, its plan and the movie."""
    folder = root / NAME / "revisions" / revision / "delivery"
    folder.mkdir(parents=True)
    stem = VID
    srt = folder / f"{stem}.srt"
    srt.write_text("1\n00:00:00,000 --> 00:00:01,000\nこんにちは\n\n", encoding="utf-8")
    summaries = Path(str(srt) + ".summaries")
    summaries.mkdir()
    (summaries / "current.json").write_text(
        json.dumps(
            {
                "version": 1,
                "overview": "o",
                "sections": [{"startSeconds": 0, "endSeconds": 1, "text": "t"}],
            }
        ),
        encoding="utf-8",
    )
    (folder / f"{stem}.captions.json").write_text(
        json.dumps({"version": 1, "clock": "delivery", "movie": f"{stem}.mp4", "burned": False}),
        encoding="utf-8",
    )
    path = folder / f"{stem}.mp4"
    path.write_bytes(b"x")
    return path


def build(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, published: dict[str, Any] | None
) -> tuple[Path, Any]:
    bc = load_tool()
    root = tmp_path / "edited-deliveries"
    live = delivery(root, "youtube-live")
    delivery(root, "youtube-older")
    keep = tmp_path / "data"
    keep.mkdir()
    videos = [] if published is None else [{**published, "localPath": str(live)}]
    (keep / "catalog.json").write_text(json.dumps({"videos": videos}), encoding="utf-8")
    out = tmp_path / "out"
    monkeypatch.setattr(
        sys,
        "argv",
        [
            "build_catalog.py",
            "--root",
            str(root),
            "--out",
            str(out),
            "--streamer",
            "t",
            "--keep",
            str(keep),
            "--no-duration",
        ],
    )
    bc.main()
    return out, json.loads((out / "catalog.json").read_text(encoding="utf-8"))


def test_the_published_entry_picks_the_live_revision(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    out, catalog = build(
        tmp_path,
        monkeypatch,
        published={"id": VID, "title": NAME, "movie": f"{VID}.mp4", "size": 1},
    )
    assert [v["id"] for v in catalog["videos"]] == [VID]
    assert not [i for i in catalog["issues"] if i.startswith("ambiguous")]
    # The live revision's plan is built, so the sync has something to publish.
    plan = json.loads((out / f"{VID}.captions.json").read_text(encoding="utf-8"))
    assert plan["movie"] == f"{VID}.mp4"


def test_without_a_published_entry_the_recording_stays_ambiguous(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _, catalog = build(tmp_path, monkeypatch, published=None)
    assert catalog["videos"] == []
    assert f"ambiguous: {NAME} (2 deliveries)" in catalog["issues"]


def test_a_blank_line_inside_a_cue_keeps_its_words() -> None:
    # A delivered SRT can carry one; the words belong to the cue they were split from.
    cues = load_tool().parse_srt("1\n00:00:01,000 --> 00:00:02,000\nるだけね。か\n\nしすみるくの\n")
    assert [cue["text"] for cue in cues] == ["るだけね。か\nしすみるくの"]
