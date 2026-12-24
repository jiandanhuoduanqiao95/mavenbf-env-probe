#!/usr/bin/env python3
"""Select up to three breakage candidates in a source tree pulled out of an image, or apply one.

Used by synth_scale.sh on the runner (python3 there; the images themselves carry no python3).
    python3 select_more.py <tree> <cands.json>                 write one candidate per band
    python3 select_more.py <tree> <cands.json> --apply <i> <target>   apply candidate i to a copy

`tree` is the directory the files were untarred into (paths in it are the repository paths).
Bands, in the order they are written:
    easy     one B5_identifier_typo or B6_import_typo site        (javac names file and line)
    medium   one B1/B2/B3/B4 site                                 (pom / build configuration)
    hard     two single-site candidates in DIFFERENT files, any operators, applied together
Sites are chosen smallest-`old` first, with fixed seed 20261224; ties are broken on
(operator, path, old) so the result does not depend on the shuffle order or the Python version.
Every `old` occurs exactly once in its file (checked by breakage_ops.select), so the inverse
patch can be placed and restores the file byte for byte.
"""
from __future__ import annotations

import json
import random
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import breakage_ops as bo  # noqa: E402

SEED = 20261224
EASY_OPS = ("B5_identifier_typo", "B6_import_typo")
MEDIUM_OPS = ("B1_dep_version", "B2_plugin_version", "B3_target_invalid", "B4_pom_malformed")


def _key(item: tuple[str, list[bo.Edit]]) -> tuple:
    """Smallest site first; the remaining fields make the order total and deterministic."""
    op, edits = item
    return (sum(len(e.old) for e in edits), op, edits[0].path, edits[0].old)


def _pack(band: str, picks: list[tuple[str, list[bo.Edit]]]) -> dict:
    ops = [op for op, _ in picks]
    files = [edits[0].path for _, edits in picks]
    edits = [e for _, es in picks for e in es]          # composite: concatenation of both edit lists
    return {"band": band, "ops": ops, "files": files,
            "edits": [{"path": e.path, "old": e.old, "new": e.new} for e in edits]}


def choose(tree: Path) -> list[dict]:
    """The candidates for one tree, at most one per band, in band order easy -> medium -> hard."""
    sites = bo.select(tree, random.Random(SEED), java=True, per_file=1000)
    easy = sorted((s for s in sites if s[0] in EASY_OPS), key=_key)
    medium = sorted((s for s in sites if s[0] in MEDIUM_OPS), key=_key)
    out: list[dict] = []
    if easy:
        out.append(_pack("easy", [easy[0]]))
    if medium:
        out.append(_pack("medium", [medium[0]]))
    # two single sites in different files: smallest site, then the smallest site from another file.
    # That pair has the smallest total `old` length among all cross-file pairs.
    ordered = sorted(sites, key=_key)
    if ordered:
        first = ordered[0]
        second = next((s for s in ordered if s[1][0].path != first[1][0].path), None)
        if second is not None:
            out.append(_pack("hard", [first, second]))
    return out


def main() -> int:
    tree, cands_path = Path(sys.argv[1]), Path(sys.argv[2])
    if len(sys.argv) > 3 and sys.argv[3] == "--apply":
        i, target = int(sys.argv[4]), Path(sys.argv[5])
        cands = json.loads(cands_path.read_text(encoding="utf-8"))
        edits = [bo.Edit(e["path"], e["old"], e["new"]) for e in cands[i]["edits"]]
        bo.apply_edits(target, edits)
        return 0
    cands = choose(tree)
    cands_path.write_text(json.dumps(cands, ensure_ascii=False), encoding="utf-8")
    for i, c in enumerate(cands):
        print(f"{i} {c['band']} {','.join(c['ops'])} {','.join(c['files'])}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
