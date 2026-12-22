#!/usr/bin/env python3
"""Select breakage candidates in a source tree pulled out of an image, or apply one of them.

Used by synth_probe.sh on the runner (python3 there; the images themselves carry no python3).
    python3 select_candidates.py <tree> <cands.json>                 write one candidate per operator
    python3 select_candidates.py <tree> <cands.json> --apply <i> <target>   apply candidate i to a copy

`tree` is the directory the files were untarred into (paths in it are the repository paths).
"""
from __future__ import annotations

import json
import random
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import breakage_ops as bo  # noqa: E402


def main() -> int:
    tree, cands_path = Path(sys.argv[1]), Path(sys.argv[2])
    if len(sys.argv) > 3 and sys.argv[3] == "--apply":
        i, target = int(sys.argv[4]), Path(sys.argv[5])
        cands = json.loads(cands_path.read_text(encoding="utf-8"))
        edits = [bo.Edit(e["path"], e["old"], e["new"]) for e in cands[i]["edits"]]
        bo.apply_edits(target, edits)
        return 0
    cands = bo.select(tree, random.Random(20261222), java=True, per_file=1000)
    by_op: dict[str, list] = {}
    for op, edits in cands:
        by_op.setdefault(op, []).append(edits)
    out = []
    for op in bo.OPS:
        if by_op.get(op):
            edits = min(by_op[op], key=lambda es: sum(len(e.old) for e in es))    # the smallest site first
            out.append({"op": op, "edits": [{"path": e.path, "old": e.old, "new": e.new} for e in edits]})
    cands_path.write_text(json.dumps(out, ensure_ascii=False), encoding="utf-8")
    print("candidates:", [(c["op"], c["edits"][0]["path"]) for c in out], "| sites per operator:",
          {op: len(v) for op, v in by_op.items()})
    return 0


if __name__ == "__main__":
    sys.exit(main())
