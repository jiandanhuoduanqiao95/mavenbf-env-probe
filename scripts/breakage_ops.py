#!/usr/bin/env python3
"""Breakage operators v1 for the synthesized tier (Plan Jia, RQ3).

An operator picks ONE site in a build-passing source tree and returns a list of Edit(path, old, new):
exact-substring replacements whose `old` must occur exactly once in its file. The inverse (swap
old/new, reverse order) restores the file byte for byte and is the reference fix for the task.

Whether an edit really breaks the build, and whether the inverse restores it, is verified only in
a container (GitHub Actions); see README.md. Nothing here calls a model. Pure standard library, so
the file can be copied into an image and imported there.

Operators (v1, all single-site, all easy by construction):
    B1 dep_version      a <dependency> version -> <v>-mavenbf-broken      offline resolution failure
    B2 plugin_version   a <plugin> version -> <v>-mavenbf-broken          plugin resolution failure
    B3 target_invalid   maven.compiler.target -> 99                        javac: invalid target release
    B4 pom_malformed    closing </dependency> -> </dependenc>              model building error
    B5 identifier_typo  one occurrence of a method name -> <name>-mavenbf-broken   cannot find symbol (Java)
    B6 import_typo      import a.b.c.X; -> import a.b.c-mavenbf-broken.X;  package does not exist (Java)
"""
from __future__ import annotations

import random
import re
import sys
from collections import Counter
from dataclasses import dataclass
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))              # flat layout in the probe repository (scripts/)
sys.path.insert(0, str(HERE.parent))         # layout of the research directory
import pomedit as pe  # noqa: E402

MARK = "-mavenbf-broken"
OPS = ("B1_dep_version", "B2_plugin_version", "B3_target_invalid", "B4_pom_malformed", "B5_identifier_typo", "B6_import_typo")
NAME = re.compile(r"\b([A-Za-z_][A-Za-z0-9_]*)\b")
CALL = re.compile(r"(?<![\w.])([a-z][A-Za-z0-9_]{2,})\(")
KEYWORDS = {"if", "for", "while", "switch", "catch", "return", "new", "super", "this", "else", "do", "try",
            "synchronized", "throw", "assert", "instanceof"}


@dataclass(frozen=True)
class Edit:
    path: str          # relative to the repository root
    old: str
    new: str


def inverse(edits: list[Edit]) -> list[Edit]:
    return [Edit(e.path, e.new, e.old) for e in reversed(edits)]


def apply_edits(tree: Path, edits: list[Edit]) -> None:
    """Apply in order. Every `old` must occur exactly once in its file after the earlier edits."""
    cache: dict[str, str] = {}
    for e in edits:
        f = tree / e.path
        text = cache.get(str(f))
        if text is None:
            text = f.read_text(encoding="utf-8", errors="surrogateescape")
        n = text.count(e.old)
        if n != 1:
            raise ValueError(f"{e.path}: expected exactly one occurrence of {e.old[:60]!r}, found {n}")
        cache[str(f)] = text.replace(e.old, e.new)
    for key, text in cache.items():
        Path(key).write_text(text, encoding="utf-8", errors="surrogateescape")


# ---------------------------------------------------------------- pom operators

def _version_sites(pom: str, container: str, manager: str, rng: random.Random) -> list[Edit]:
    """One candidate per <container> with a literal version, outside any <manager> block."""
    managed = pe.find_all(pom, manager)
    out: list[Edit] = []
    for sp in pe.find_all(pom, container):
        if any(m.start <= sp.start and sp.end <= m.end for m in managed):
            continue
        inner = sp.inner(pom)
        art, ver = pe.find(inner, "artifactId", 1), pe.find(inner, "version", 1)
        if not art or not ver:
            continue
        v = re.sub(r"<[^>]+>", "", ver.inner(inner)).strip()
        if not v or "$" in v or v[0] in "[(":
            continue
        out.append(Edit("", inner[art.start:ver.end], inner[art.start:ver.start] + f"<version>{v}{MARK}</version>"))
    rng.shuffle(out)
    return out


def op_dep_version(pom: str, rng: random.Random) -> list[Edit]:
    return _version_sites(pom, "dependency", "dependencyManagement", rng)


def op_plugin_version(pom: str, rng: random.Random) -> list[Edit]:
    return _version_sites(pom, "plugin", "pluginManagement", rng)


def op_target_invalid(pom: str, rng: random.Random) -> list[Edit]:
    props = pe.find(pom, "properties", 1)
    if props is None:
        return []
    inner = props.inner(pom)
    el = pe.find(inner, "maven.compiler.target", 1)
    if el is None:
        return []
    old = el.inner(inner)
    v = re.sub(r"<[^>]+>", "", old).strip()
    if not v or "$" in v:
        return []
    return [Edit("", old, f"<maven.compiler.target>99</maven.compiler.target>")]


def op_pom_malformed(pom: str, rng: random.Random) -> list[Edit]:
    out: list[Edit] = []
    for sp in pe.find_all(pom, "dependency"):
        inner = sp.inner(pom)
        art = pe.find(inner, "artifactId", 1)
        if art is None or not inner.endswith("</dependency>"):
            continue
        old = inner[art.start:]
        out.append(Edit("", old, old[: -len("</dependency>")] + "</dependenc>"))
    rng.shuffle(out)
    return out


# ---------------------------------------------------------------- Java operators

def op_identifier_typo(java: str, rng: random.Random) -> list[Edit]:
    """Rename one occurrence (on its own, unique line) of a name that is used at least twice."""
    counts = Counter(NAME.findall(java))
    out: list[Edit] = []
    for line in java.split("\n"):
        m = CALL.search(line)
        if not m or m.group(1) in KEYWORDS or counts[m.group(1)] < 2 or java.count(line) != 1:
            continue
        new = line[: m.start(1)] + m.group(1) + MARK + line[m.end(1):]
        out.append(Edit("", line, new))
    rng.shuffle(out)
    return out


def op_import_typo(java: str, rng: random.Random) -> list[Edit]:
    out: list[Edit] = []
    for line in java.split("\n"):
        m = re.match(r"import\s+([\w.]+)\.(\w+);\s*$", line)
        if not m or java.count(line) != 1 or "." not in m.group(1):
            continue
        pkg, cls = m.group(1), m.group(2)
        head, _, last = pkg.rpartition(".")
        out.append(Edit("", line, f"import {head}.{last}{MARK}.{cls};"))
    rng.shuffle(out)
    return out


POM_OPS = {"B1_dep_version": op_dep_version, "B2_plugin_version": op_plugin_version,
           "B3_target_invalid": op_target_invalid, "B4_pom_malformed": op_pom_malformed}
JAVA_OPS = {"B5_identifier_typo": op_identifier_typo, "B6_import_typo": op_import_typo}


def select(tree: Path, rng: random.Random, java: bool = True, per_file: int = 1) -> list[tuple[str, list[Edit]]]:
    """All candidates in a source tree: (operator, edits) with paths relative to `tree`.
    Sites whose `old` is not unique in their file are dropped (the inverse could not be placed)."""
    out: list[tuple[str, list[Edit]]] = []
    files: list[tuple[Path, dict, bool]] = []
    for p in sorted(tree.rglob("pom.xml")):
        files.append((p, POM_OPS, False))
    if java:
        for p in sorted(tree.rglob("*.java")):
            if "src/main/java" in str(p):
                files.append((p, JAVA_OPS, True))
    for p, ops, is_java in files:
        try:
            text = p.read_text(encoding="utf-8", errors="surrogateescape")
        except OSError:
            continue
        rel = str(p.relative_to(tree))
        for name, fn in ops.items():
            got = 0
            try:
                found = fn(text, rng)
            except ValueError:        # not well-formed XML: no candidate from this file
                break
            for e in found:
                if e.old and text.count(e.old) == 1 and e.old != e.new:
                    out.append((name, [Edit(rel, e.old, e.new)]))
                    got += 1
                    if got >= per_file:
                        break
    return out
