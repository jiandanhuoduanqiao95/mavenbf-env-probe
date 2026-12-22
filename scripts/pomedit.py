#!/usr/bin/env python3
"""Text-level edits for Maven pom.xml files that leave everything else byte-identical.

Element positions come from a tag-depth scan (comments and CDATA masked out), not from a DOM, so
the file is never re-serialised. Depth 0 is the root <project>. All functions return a new string,
or None when the target element does not exist (callers decide whether to create it).
"""
from __future__ import annotations

import re
from dataclasses import dataclass
from xml.parsers import expat


@dataclass(frozen=True)
class Span:
    name: str
    start: int      # offset of '<'
    end: int        # offset after '>'

    def inner(self, text: str) -> str:
        """The whole element, tags included: inside it the children sit at depth 1."""
        return text[self.start:self.end]


def _tag_end(text: str, start: int) -> int:
    """Offset after the '>' that closes the tag opening at `start` (quotes respected)."""
    quote = ""
    for i in range(start, len(text)):
        c = text[i]
        if quote:
            if c == quote:
                quote = ""
        elif c in "\"'":
            quote = c
        elif c == ">":
            return i + 1
    raise ValueError("unterminated tag")


def events(text: str) -> list[tuple[str, str, int, int, int]]:
    """(kind, name, depth, start, end) for every element tag, in document order. `depth` is the
    number of open ancestors, the same for an element's own open and close (0 = root).
    Positions are character offsets into `text` (expat reports byte offsets, which differ as soon
    as the file holds a non-ASCII character). Comments, CDATA and self-closing tags are handled;
    a pom that is not well-formed raises ValueError and must be left alone."""
    data = text.encode("utf-8", "surrogateescape")
    char_of_byte = [0] * (len(data) + 1)
    pos = 0
    for c, ch in enumerate(text):
        for k in range(pos, pos + len(ch.encode("utf-8", "surrogateescape"))):
            char_of_byte[k] = c
        pos += len(ch.encode("utf-8", "surrogateescape"))
    char_of_byte[pos] = len(text)
    parser = expat.ParserCreate()
    out: list[tuple[str, str, int, int, int]] = []
    stack: list[str] = []

    def start(name: str, _attrs) -> None:
        s = char_of_byte[parser.CurrentByteIndex]
        out.append(("open", name, len(stack), s, _tag_end(text, s)))
        stack.append(name)

    def end(name: str) -> None:
        s = char_of_byte[parser.CurrentByteIndex]
        stack.pop()
        out.append(("close", name, len(stack), s, text.index(">", s) + 1))

    parser.StartElementHandler, parser.EndElementHandler = start, end
    try:
        parser.Parse(data, True)
    except expat.ExpatError as e:
        raise ValueError(f"not well-formed XML: {e}") from e
    return out


def find_all(text: str, name: str, depth: int | None = None) -> list[Span]:
    """Every <name>…</name> element; with depth, only those opening at that depth."""
    ev = events(text)
    spans = []
    for i, e in enumerate(ev):
        if e[0] != "open" or e[1] != name or (depth is not None and e[2] != depth):
            continue
        for f in ev[i + 1:]:
            if f[0] == "close" and f[1] == name and f[2] == e[2]:
                spans.append(Span(name, e[3], f[4]))
                break
    return spans


def find(text: str, name: str, depth: int | None = None) -> Span | None:
    s = find_all(text, name, depth)
    return s[0] if s else None


def insert_child(text: str, name: str, child_xml: str, depth: int | None = None) -> str | None:
    """Insert child_xml just before the closing tag of the first <name> element. When the closing
    tag sits alone on its line the child becomes its own line, one level deeper than the parent."""
    sp = find(text, name, depth)
    if sp is None:
        return None
    close_start = sp.end - len(name) - 3
    if text[close_start:sp.end] != f"</{name}>":      # depth-limited search must have matched the same element
        raise AssertionError("closing tag mismatch")
    line_start = text.rfind("\n", 0, close_start) + 1
    ind = text[line_start:close_start]
    if ind.strip() == "":
        body = "\n".join(ind + "  " + line if line.strip() else line for line in child_xml.split("\n"))
        return text[:line_start] + body + "\n" + text[line_start:]
    return text[:close_start] + child_xml + text[close_start:]


def add_plugin_config(pom: str, artifact_id: str, config_xml: str) -> str | None:
    """Add config_xml to the <configuration> of the first <plugin> with this artifactId.
    None when no such plugin is declared in this pom."""
    for sp in find_all(pom, "plugin"):
        inner = sp.inner(pom)
        if not re.search(rf"<artifactId>\s*{re.escape(artifact_id)}\s*</artifactId>", inner):
            continue
        if find(inner, "configuration", 1) is not None:
            inner = insert_child(inner, "configuration", config_xml, 1)
        else:
            inner = insert_child(inner, "plugin", f"<configuration>{config_xml}</configuration>", 0)
        return pom[:sp.start] + inner + pom[sp.end:]
    return None


def ensure_plugin(pom: str, group_id: str, artifact_id: str, config_xml: str) -> str | None:
    """Declare the plugin under <build><plugins> (creating those elements if needed)."""
    plugin = (f"<plugin>\n<groupId>{group_id}</groupId>\n<artifactId>{artifact_id}</artifactId>\n"
              f"<configuration>{config_xml}</configuration>\n</plugin>")
    build = find(pom, "build", 1)
    if build is None:
        return insert_child(pom, "project", f"<build>\n<plugins>\n{plugin}\n</plugins>\n</build>", 0)
    inner = build.inner(pom)                                 # includes the <build> tags: its children are at depth 1
    if find(inner, "plugins", 1) is None:
        inner = insert_child(inner, "build", f"<plugins>\n{plugin}\n</plugins>", 0)
    else:
        inner = insert_child(inner, "plugins", plugin, 1)
    return pom[:build.start] + inner + pom[build.end:]


def remove_children(pom: str, parent: str, depth: int, child: str, keep) -> tuple[str | None, int]:
    """Remove every <child> of the first <parent> at `depth` for which keep(plain_text) is false.
    Returns (new text or None, number removed). A child alone on its line takes the line with it."""
    sp = find(pom, parent, depth)
    if sp is None:
        return None, 0
    inner = sp.inner(pom)
    removed = 0
    for c in reversed(find_all(inner, child, 1)):           # inner keeps the parent's tags, so children are at depth 1
        plain = re.sub(r"<[^>]+>", "", inner[c.start:c.end]).strip()
        if keep(plain):
            continue
        line_start = inner.rfind("\n", 0, c.start) + 1
        line_end = inner.find("\n", c.end)
        line_end = len(inner) if line_end < 0 else line_end + 1
        if inner[line_start:c.start].strip() == "" and inner[c.end:line_end].strip() == "":
            inner = inner[:line_start] + inner[line_end:]
        else:
            inner = inner[:c.start] + inner[c.end:]
        removed += 1
    if not removed:
        return None, 0
    return pom[:sp.start] + inner + pom[sp.end:], removed
