#!/usr/bin/env python3
"""Measure Lean verification coverage for MusicGenerateVerify.

Two things are counted, each worth one unit:
- every theorem/lemma declaration, covered when its proof contains no `sorry` or `admit`;
- every def/abbrev model, covered when at least one theorem refers to it.

Exits non-zero when coverage is below 95%.
"""

import re
import sys
from pathlib import Path

DECL = re.compile(r"^(def|abbrev|theorem|lemma)\s+([A-Za-z0-9_.'«»]+)")
UNPROVED = re.compile(r"\b(sorry|admit)\b")


def declarations(text: str):
    decls = []
    current = None
    for line in text.splitlines():
        match = DECL.match(line)
        if match:
            if current:
                decls.append(current)
            current = {"kind": match.group(1), "name": match.group(2), "lines": [line]}
        elif current:
            current["lines"].append(line)
    if current:
        decls.append(current)
    return decls


def references(name: str, body: str) -> bool:
    short = name.rsplit(".", 1)[-1]
    return re.search(r"(?<![A-Za-z0-9_'])" + re.escape(short) + r"\b", body) is not None


def main() -> int:
    root = Path(__file__).resolve().parent / "MusicGenerateVerify"
    texts = [path.read_text(encoding="utf-8") for path in sorted(root.glob("*.lean"))]
    decls = [d for text in texts for d in declarations(text)]
    theorems = [d for d in decls if d["kind"] in ("theorem", "lemma")]
    models = [d for d in decls if d["kind"] in ("def", "abbrev")]
    theorem_bodies = "\n".join("\n".join(d["lines"]) for d in theorems)

    proved = [d for d in theorems if not UNPROVED.search("\n".join(d["lines"]))]
    covered_models = [d for d in models if references(d["name"], theorem_bodies)]
    total = len(theorems) + len(models)
    covered = len(proved) + len(covered_models)
    percent = 100.0 * covered / total if total else 100.0

    print(f"theorems proved: {len(proved)}/{len(theorems)}")
    for d in theorems:
        if d not in proved:
            print(f"  unproved: {d['name']}")
    print(f"models referenced by a theorem: {len(covered_models)}/{len(models)}")
    for d in models:
        if d not in covered_models:
            print(f"  unreferenced: {d['name']}")
    print(f"Lean verification coverage: {covered}/{total} = {percent:.2f}%")
    return 0 if percent >= 95.0 else 1


if __name__ == "__main__":
    sys.exit(main())
