#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = [
#     "anyio", "msgspec", "pyromark", "regex", "types-regex", "wcwidth", "tree-sitter", "tree-sitter-bash", "tree-sitter-c-sharp", "tree-sitter-cpp", "tree-sitter-css", "tree-sitter-java", "tree-sitter-javascript", "tree-sitter-json",
#     "tree-sitter-lua", "tree-sitter-nix", "tree-sitter-objc", "tree-sitter-python", "tree-sitter-rust", "tree-sitter-sql", "tree-sitter-swift", "tree-sitter-toml", "tree-sitter-typescript", "tree-sitter-yaml",
# ]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Checks and fixes Markdown and source comments."""

from enum import StrEnum
from functools import cache, cached_property, partial, reduce
import os
from pathlib import Path
import re
import sys
from typing import Literal
lazy import argparse
lazy from bisect import bisect_left, bisect_right
lazy from collections import Counter
lazy from collections.abc import Callable, Iterable, Iterator, Mapping, Sequence
lazy from itertools import accumulate, chain, count, dropwhile, groupby, islice, pairwise, starmap, takewhile, zip_longest
lazy from pkgutil import resolve_name
lazy import subprocess
lazy from urllib.parse import unquote

import msgspec
from msgspec.structs import replace
lazy import anyio
lazy import anyio.to_process
lazy import pyromark
lazy import regex
lazy import tree_sitter
lazy from wcwidth import width

# --- [TYPES] ----------------------------------------------------------------------------


class _Rule(StrEnum):
    H1_ABSENT = "h1: absent"
    H1_LABEL = "h1 `{subject}`: extra or no [TOKEN] label"
    NUMBER = "number `{subject}`: no list marker"
    TARGET = "target `{subject}`: missing"
    CELLS = "table row: more cells than header"
    ITEM_WIDTH = "list item: over {limit} columns"
    TABLE_WIDTH = "table: over {limit} columns"
    ARTICLE = "article: opens text"
    LOWERCASE = "lowercase: opens entry"
    ENUMERATION = "enumeration word: `{subject}`"
    REPEATED = "section `{subject}`: repeated"
    ORPHAN = "subsection `{subject}`: before any section"
    ORDER = "section `{subject}`: out of order"
    COMMENT = "comment `{subject}`: no divider or directive"
    INVISIBLE = "invisible `{subject}`: write its escape"


type _Span = tuple[int, int]
type _Edit = tuple[int, int, tuple[str, ...]]
type _BlockKind = Literal["paragraph", "heading", "fence", "code_block", "table", "html_block", "hr", "front_matter", "definition"]
type _Table = tuple[_Span, tuple[str, ...], tuple[tuple[_Inline, ...], ...], tuple[int, ...], str]
type _Parsed = tuple[tuple[_Block, ...], tuple[_Table, ...], tuple[_Inline, ...], tuple[tuple[_Inline, ...], ...], frozenset[int], int | None, tuple[int, ...]]

# --- [CONSTANTS] ------------------------------------------------------------------------

_COLUMNS = 150
_LINE_COMMENT = re.compile(r"(?P<marker>[!\"#%&'()*,\-./:;?@\[\\\]_{}]+) (?P<body>--- (?P<label>\[[^\]]+\])(?P<fill> -+)?|\S.*)")
_DIRECTIVE = re.compile(
    r"@[a-z]|[a-z][a-z0-9-]*(?::|-(?:ignore|disable|enable|expect-error|nocheck)\b| (?:disable|enable)\b)|noqa\b|NOLINT(?:NEXTLINE|BEGIN|END)?\b|clang-format (?:off|on)\b|IWYU pragma:|<(?:(?:reference|amd-module)\b|auto-generated ?/>)|Copyright \S|SPDX-License-Identifier:"
)
_LEADER = re.compile(r"(?P<chain>\[[^\]]*\](?:-\[[^\]]*\])*)(?:\((?P<path>[^)]*)\):|:?) ")
_LABEL = re.compile(r"\[[^\]]*\]")
_TERMINAL = re.compile(r"(?<=[^\s.,;!?])[.,;!?]+$")
_ARTICLE = re.compile(r"(?i)(?:a|an|the)\s+\S")
_NUMBER = re.compile(r"\d+(?:\.\w+)+\.(?= )")
_UNESCAPED_PIPE = re.compile(r"(?<!\\)(?:\\\\)*\|")
_TRAILING_PIPE = re.compile(r"(?<!\\)(?:\\\\)*\|$")
_LUA_LONG_COMMENT = re.compile(r"^--\[=*\[")
_DELIMITERS = re.compile(r"^/[/*]+[ \t]*|[ \t]*\*+/$")
_BIDI_CONTROLS = "\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069"
_DIRECTIVE_ARGUMENT = re.compile(r"\s(?P<comment>//.*)$")
_ALIGNS: frozendict[str, tuple[str, str]] = frozendict({"Center": (":-:", "^"), "Right": ("-:", ">")})
_BLOCK_STARTS = frozenset({"MetadataBlock", "CodeBlock", "HtmlBlock", "Heading", "Paragraph", "List", "BlockQuote", "Table"})
_LEAF_KINDS: frozendict[str | None, _BlockKind] = frozendict({"Table": "table", "MetadataBlock": "front_matter", "HtmlBlock": "html_block", None: "hr"})

# --- [MODELS] ---------------------------------------------------------------------------


class _Finding(msgspec.Struct, frozen=True, gc=False):
    line: int
    rule: _Rule
    subject: str = ""


class _Comment(msgspec.Struct, frozen=True, gc=False):
    kind: Literal["other", "prose", "divider"]
    text: str
    value: str = ""
    full: bool = False
    tail: str = ""


class _Line(msgspec.Struct, frozen=True, gc=False):
    text: str
    origin: int


class _Code(_Line, frozen=True, gc=False):
    brackets: str = ""
    doc_end: bool = False
    colon_end: bool = False
    comment: _Comment | None = None
    refused: tuple[str, ...] = ()


class _Inline(msgspec.Struct, frozen=True, gc=False):
    span: _Span
    lines: _Span
    kind: Literal["paragraph", "heading", "cell"]
    starts_item: bool = False
    ops: tuple[tuple[int, int, bool], ...] = ()
    codes: tuple[tuple[int, int, str], ...] = ()
    ref_start: int = 0
    links: tuple[tuple[int, str], ...] = ()
    ends_text: bool = False


class _Block(msgspec.Struct, frozen=True, gc=False):
    kind: _BlockKind
    span: _Span
    level: int = 0
    starts_item: bool = False
    introduces: bool = False
    inline: _Inline | None = None
    top_level: bool = False


class _Markdown(msgspec.Struct, frozen=True, dict=True):
    path: Path
    lines: tuple[_Line, ...]
    edits: int = 0

    @cached_property
    def texts(self) -> tuple[str, ...]:
        return tuple(line.text for line in self.lines)

    @cached_property
    def source(self) -> str:
        return "\n".join(self.texts)

    @cached_property
    def raw(self) -> bytes:
        return self.source.encode()

    @cached_property
    def parsed(self) -> _Parsed:
        return _parse_markdown(self.source, self.raw)


class _Grammar(msgspec.Struct, frozen=True, gc=False):
    language: str
    query: str = "(comment) @comment"
    marker: str = "#"
    prose: bool = False
    mask: Callable[[str], str] | None = None
    gaps: tuple[Callable[[_Source, int, int], bool], ...] = ()
    statement: re.Pattern[str] | None = None
    nested: bool = False
    lua_long: bool = False
    strict: bool = False
    sequential: bool = False
    tail: str = ""
    foreign: str = ""

    def lexed(self, ts: tuple[str, ...], /) -> tuple[tuple[_Code, ...], tuple[_Span, ...]]:
        match any(line.lstrip().startswith((self.marker, "#!")) or (self.strict and "/" in line) for line in ts):
            case False:
                return tuple(_Code(t, n) for n, t in enumerate(ts)), ()
            case _:
                pass
        j = "".join(f"{t}\n" for t in ts)
        raw = (masked := self.mask(j) if self.mask else j).encode()
        parser, query = _ts_engine(self.language, self.query)
        cap = tree_sitter.QueryCursor(query).captures(parser.parse(raw).root_node)

        def ok(node: tree_sitter.Node, /) -> bool:
            r, c = node.start_point
            return r < len(ts) and c == len(ts[r][: (i := _indent(ts[r]))].encode()) and (s := ts[r][i:]).startswith((self.marker, "#!")) and (not self.lua_long or not _LUA_LONG_COMMENT.match(s))

        def span(node: tree_sitter.Node, /) -> bytes:
            return raw[node.start_byte : node.end_byte]

        c_rows = {n.start_point.row for n in cap.get("comment", ()) if ok(n)}
        loose = (
            *((n.start_point.row, span(n).decode()) for n in cap.get("comment", ()) if self.strict and not (ok(n) and not span(n).startswith(f"{self.marker}{self.marker[-1]}".encode()))),
            *((n.start_point.row, found["comment"]) for n in cap.get("argument", ()) if b'"' not in (body := span(n)) and (found := _DIRECTIVE_ARGUMENT.search(body.decode()))),
        )
        refused = {
            row: bodies
            for row, run in groupby(sorted(loose), key=lambda pair: pair[0])
            if (bodies := tuple(body for _, text in run if not _DIRECTIVE.match(body := _DELIMITERS.sub("", text.split("\n", 1)[0]))))
        }
        b_nodes, col_nodes = sorted(cap.get("bracket", ()), key=lambda n: n.start_byte), cap.get("colon", ())
        m_lines = masked.split("\n")[:-1] if masked is not j else ts
        starts = _line_starts(raw) if b_nodes or col_nodes else ()
        offsets = tuple(n.start_byte for n in b_nodes)
        stacks = tuple(accumulate((chr(raw[n.start_byte]) for n in b_nodes), lambda s, c: s + c if c in "([{" else s[:-1], initial=""))
        doc_rows = {n.end_point.row for n in cap.get("doc", ()) if n.children and span(n.children[0]).endswith((b'"""', b"'''"))}
        col_rows = {n.end_point.row for n in col_nodes if n.end_point.row < len(m_lines) and n.end_byte == starts[n.end_point.row] + len(m_lines[n.end_point.row].rstrip().encode())}
        chomped = tuple((a, (b := n.end_point.row) - int(n.end_point.column == 0 and b > a)) for n in cap.get("scalar", ()) if (a := n.start_point.row) < len(ts) and ts[a].rstrip().endswith("+"))

        def parse_c(t: str) -> _Comment:
            ind, tail = t[: _indent(t)], self.tail if self.tail and t.rstrip().endswith(self.tail.strip()) else ""
            match _LINE_COMMENT.fullmatch(t.strip().removesuffix(tail.strip()).rstrip()):
                case None:
                    return _Comment("other", t)
                case re.Match() as found if found["label"]:
                    lbl, full = _label(found["label"]), found["fill"] is not None and (self.nested or not ind)
                    divider = f"{ind}{found['marker']} --- {lbl}"
                    return _Comment("divider", f"{divider} -".ljust(90 - len(tail), "-") if full else divider, lbl, full, tail)
                case found:
                    m, body = found["marker"], found["body"]
                    return (
                        _Comment("other", f"{ind}{m} {body}", tail=tail)
                        if len(m) > len(self.marker) or _DIRECTIVE.match(body)
                        else _Comment("prose", f"{ind}{m} {_strip_emoji(body)}", body, tail=tail)
                    )

        lines = tuple(
            _Code(t, n, stacks[bisect_left(offsets, starts[n])] if offsets else "", n in doc_rows, n in col_rows, parse_c(t) if n in c_rows else None, refused.get(n, ())) for n, t in enumerate(ts)
        )

        def scope(sec: int, ln: _Code) -> int:
            i = _indent(ln.text)
            return sec if i == len(ln.text) else i if (c := ln.comment) and c.kind == "divider" and c.full and (sec < 0 or i <= sec) else -1 if i < sec else sec

        nested = (
            tuple(
                replace(ln, comment=replace(c, text=c.text.rstrip("-").rstrip(), full=False)) if s >= 0 and (c := ln.comment) and c.kind == "divider" and c.full and _indent(ln.text) > s else ln
                for ln, s in zip(lines, accumulate(lines, scope, initial=-1))
            )
            if self.nested
            else lines
        )
        return nested, chomped


class _Source(msgspec.Struct, frozen=True, dict=True):
    path: Path
    grammar: _Grammar
    order: frozendict[str, int]
    lines: tuple[_Code, ...]
    chomped: tuple[_Span, ...] = ()
    edits: int = 0

    @cached_property
    def texts(self) -> tuple[str, ...]:
        return tuple(line.text for line in self.lines)

    @cached_property
    def dividers(self) -> tuple[tuple[int, _Comment], ...]:
        return tuple((n, c) for n, line in enumerate(self.lines) if (c := line.comment) and c.kind == "divider")


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TEXT]


@cache
def _emoji() -> Callable[[str, str], str]:
    return regex.compile(r"(?(DEFINE)(?<emoji>\p{Extended_Pictographic}[\p{Emoji_Modifier}\ufe0f]*\u200d?)) (?&emoji)+|(?&emoji)+ ?").sub


@cache
def _invisible() -> Callable[[str], Iterator[regex.Match[str]]]:
    return regex.compile(
        r"(?(DEFINE)(?<emoji>\p{Extended_Pictographic}[\ufe0e\ufe0f]?\p{Emoji_Modifier}?))"
        r"(?&emoji)(?:\u200d(?&emoji))+|\U0001f3f4[\U000e0020-\U000e007e]+\U000e007f|\P{Default_Ignorable_Code_Point}[\ufe00-\ufe0f\U000e0100-\U000e01ef]|(?<=[\p{L}\p{M}])[\u200c\u200d](?=[\p{L}\p{M}])|(?P<hidden>\p{Default_Ignorable_Code_Point})"
    ).finditer


def _hidden(texts: Iterable[str], foreign: str, /) -> Iterator[_Finding]:
    return (
        _Finding(n, _Rule.INVISIBLE, f"U+{ord(found['hidden']):04X}")
        for n, text in enumerate(texts)
        if not text.isascii()
        for found in _invisible()(text)
        if found["hidden"] and found["hidden"] not in foreign
    )


def _strip_emoji(text: str, /) -> str:
    return text if text.isascii() else _emoji()("", text)


def _display_width(text: str, /) -> int:
    return len(text) if text.isascii() and text.isprintable() else width(text)


def _line_starts(raw: bytes, /) -> tuple[int, ...]:
    return (0, *(m.end() for m in re.finditer(rb"\n", raw)))


def _line_span(raw: bytes, starts: tuple[int, ...], start: int, end: int) -> _Span:
    last = next(dropwhile(lambda index: raw[index] == 10, range(end - 1, start - 1, -1)), start)
    return bisect_right(starts, start) - 1, bisect_right(starts, last)


def _omit_spans(raw: bytes, start: int, stop: int, spans: tuple[_Span, ...]) -> str:
    return b"".join(raw[left:right] for left, right in zip((start, *(e for _, e in spans)), (*(s for s, _ in spans), stop))).decode() if spans else raw[start:stop].decode()


def _label(word: str) -> str:
    name = re.sub(r"\W+", "_", word.strip("[] ")).strip("_").upper()
    return f"[{int(name):02}]" if name.isdecimal() else f"[{name}]"


def _indent(text: str) -> int:
    return len(text) - len(text.lstrip())


def _worded(line: int, raw: str, prose: str, *, entry: bool) -> Iterator[_Finding]:
    yield from ((_Finding(line, _Rule.ARTICLE),) if _ARTICLE.match(raw) else ())
    yield from ((_Finding(line, _Rule.LOWERCASE),) if entry and raw[:1].islower() else ())
    yield from (_Finding(line, _Rule.ENUMERATION, word) for word in _enumeration_words().findall(prose))


def _applied[D: (_Markdown, _Source)](doc: D, fix: Callable[[D], Iterable[_Edit]]) -> D:
    match sorted((s, e, ts) for s, e, ts in fix(doc) if ts != doc.texts[s:e]):
        case []:
            return doc
        case edits:
            ls, stops = doc.lines, tuple(chain((0,), (e for _, e, _ in edits)))
            return replace(
                doc,
                lines=tuple(
                    line
                    for p, (s, e, ts) in zip(stops, edits)
                    for line in chain(ls[p:s], (replace(ln, text=t) for ln, t in zip(ls[s:e], ts)) if e - s == len(ts) else (type(ls[s])(text=t, origin=ls[s].origin) for t in ts))
                )
                + ls[stops[-1] :],
                edits=doc.edits + len(edits),
            )


# --- [MARKDOWN]


def _parse_markdown(source: str, raw: bytes, /) -> _Parsed:
    starts = _line_starts(raw)
    opts = pyromark.Options.ENABLE_TABLES | pyromark.Options.ENABLE_TASKLISTS | pyromark.Options.ENABLE_YAML_STYLE_METADATA_BLOCKS
    blocks, tables, inlines, list_firsts = list[_Block](), list[_Table](), list[_Inline](), list[tuple[_Inline, ...]]()
    stack: list[tuple[str, int | None, bool]] = [("Root", None, True)]
    list_items, buf, t_rows, t_lines = list[list[_Inline]](), list[tuple[object, int, int]](), list[list[_Inline]](), list[int]()
    skip: str | None = None
    inline_meta: tuple[str, Literal["paragraph", "heading", "cell"], _Span, int, bool] | None = None
    table_head: tuple[_Span, tuple[str, ...], str] | None = None
    timeline: int | None = None

    def linked(ev: object) -> tuple[bool, str, str] | None:
        match ev:
            case {"Start": {"Link": {"link_type": str(link_type), "dest_url": str(dest)}}}:
                return False, link_type, dest
            case {"Start": {"Image": {"link_type": str(link_type), "dest_url": str(dest)}}}:
                return True, link_type, dest
            case _:
                return None

    def depth(stack: int, row: tuple[object, int, int, tuple[bool, str, str] | None]) -> int:
        match row:
            case _, _, _, (image, link_type, _):
                return (stack << 1) | (image or link_type != "Inline")
            case {"End": "Link" | "Image"}, _, _, _:
                return stack >> 1
            case _:
                return stack

    def operations(ev: object, begin: int, end: int) -> tuple[tuple[int, int, bool], ...]:
        match ev:
            case {"Text": _}:
                return ((begin, end, True),)
            case {"Start": "Emphasis" | "Strong" as tag}:
                length = 1 if tag == "Emphasis" else 2
                return (begin, begin + length, False), (end - length, end, False)
            case _:
                return ()

    def separated(previous: tuple[int, int, bool], current: tuple[int, int, bool]) -> bool:
        return not (previous[2] and current[2] and (previous[1] == current[0] or raw[previous[1] : current[0]] == b"\\"))

    def flush(tag: str, lb: int | None, *, first: bool) -> tuple[int | None, bool]:
        kind, span, level, item = inline_meta[1:] if inline_meta is not None else ("paragraph", (0, 0), 0, first)
        events = tuple(
            (ev, s - 1 if index == 0 and s > 0 and raw[s - 1] == 92 and isinstance(ev, dict) and "Text" in ev else s, e, linked(ev))
            for index, (ev, s, e) in enumerate(row for row in buf if not isinstance(row[0], dict) or "TaskListMarker" not in row[0])
        )
        buf.clear()
        match events:
            case ():
                inl = _Inline((0, 0), (span[0], span[0]), kind, starts_item=item)
            case _:
                start, stop = events[0][1], max(end for _, _, end, _ in events)
                visible = tuple(islice(accumulate(events, depth, initial=0), len(events)))
                segments = tuple(operation for (ev, begin, end, _), masked in zip(events, visible) if not masked for operation in operations(ev, begin, end))
                grouped = accumulate(starmap(separated, pairwise(((0, 0, False), *segments))))
                targets = tuple((begin, *link) for _, begin, _, link in events if link is not None)
                inl = _Inline(
                    (start, stop),
                    _line_span(raw, starts, start, stop),
                    kind,
                    item,
                    tuple(
                        sorted(
                            (first[0], max((part[1] for _, part in group), default=first[1]), first[2])
                            for _, group in groupby(zip(grouped, segments), key=lambda pair: pair[0])
                            for first in (next(group)[1],)
                        )
                    ),
                    tuple((begin, end, code) for ev, begin, end, _ in events if isinstance(ev, dict) and isinstance(code := ev.get("Code"), str)),
                    min((stop, *(begin for begin, _, link_type, _ in targets if link_type in {"Reference", "Collapsed", "Shortcut"}))),
                    tuple((bisect_right(starts, begin) - 1, f"mailto:{dest}" if not image and link_type == "Email" else dest) for begin, image, link_type, dest in targets),
                    visible[-1] == 0 and isinstance(last := events[-1][0], dict) and "Text" in last,
                )
        match inline_meta is not None, kind:
            case False, _ if inl.span[0] == inl.span[1]:
                return lb, first
            case _, "cell":
                inlines.append(inl)
                t_rows[-1].append(inl)
                return lb, first
            case closing, "heading" | "paragraph":
                inlines.append(inl)
                bspan = span if closing else inl.lines
                lb, first = len(blocks), closing and first
                stack[-1] = (tag, lb, first)
                blocks.append(_Block(kind, bspan, level, item, inline=inl, top_level=len(stack) == 1))
                match kind, item, list_items:
                    case "paragraph", True, [*_, held]:
                        held.append(inl)
                    case _:
                        pass
                return lb, first

    def consume(ev: object, rng: Mapping[str, int]) -> bool:
        nonlocal skip, inline_meta, t_rows, t_lines, table_head, timeline
        s, e = rng["start"], rng["end"]
        key, val = next(iter(ev.items())) if isinstance(ev, dict) else (ev, None)
        name = val if isinstance(val, str) else next((k for k in val if isinstance(k, str)), None) if isinstance(val, dict) else None
        tag, lb, first = stack[-1]
        match skip, inline_meta:
            case str(held), _:
                skip = None if key == "End" and name == held else held
                return True
            case None, (closing, *_):
                match key == "End" and name == closing:
                    case True:
                        flush(tag, lb, first=first)
                        inline_meta = None
                    case False:
                        buf.append((ev, s, e))
                    case _:
                        pass
                return True
            case None, None if buf and ((key, name) in {("Rule", None), ("End", "Item")} or (key == "Start" and name in _BLOCK_STARTS)):
                lb, first = flush(tag, lb, first=first)

        match key, name:
            case "End", "Item" | "BlockQuote" | "List":
                stack.pop()
                list_firsts.extend((tuple(list_items.pop()),) if name == "List" else ())
            case "End", "Table" if table_head is not None:
                tables.append((*table_head[:2], tuple(map(tuple, t_rows)), tuple(t_lines), table_head[2]))
                table_head = None
            case "Start", "TableHead" | "TableRow":
                t_rows.append([])
                t_lines.append(bisect_right(starts, s) - 1)
            case "Start", "TableCell":
                inline_meta = ("TableCell", "cell", (bisect_right(starts, s) - 1, 0), 0, False)
            case "Start", "Item":
                stack.append(("Item", None, True))
            case "Start", "List" | "BlockQuote":
                match name, lb:
                    case "List", int(index) if blocks[index].kind == "paragraph":
                        blocks[index] = replace(blocks[index], introduces=True)
                stack[-1] = (tag, None, False)
                stack.append((name, None, True))
                list_items.extend(([],) if name == "List" else ())
            case "Start", "Heading" | "Paragraph":
                stack[-1] = (tag, None, False)
                match val:
                    case {"Heading": {"level": str(rank)}}:
                        lvl = int(rank[1])
                    case _:
                        lvl = 0
                inline_meta = (name, "heading" if lvl else "paragraph", _line_span(raw, starts, s, e), lvl, tag == "Item" and first)
            case ("Start", "Table" | "MetadataBlock" | "CodeBlock" | "HtmlBlock") | ("Rule", _):
                bkind: _BlockKind = _LEAF_KINDS[name] if name in _LEAF_KINDS else "fence" if isinstance(val, dict) and isinstance(val.get("CodeBlock"), dict) else "code_block"
                lead = ""
                match bkind, lb:
                    case "table", int(index) if (prev := blocks[index]).kind == "paragraph":
                        blocks[index] = replace(prev, introduces=True)
                        lead = raw[slice(*prev.inline.span)].decode() if prev.inline else ""
                span = _line_span(raw, starts, s, e)
                stack[-1] = (tag, len(blocks), False)
                blocks.append(_Block(bkind, span, starts_item=tag == "Item" and first, top_level=len(stack) == 1))
                match bkind, val:
                    case "table", {"Table": tuple(alignments)}:
                        t_rows, t_lines, table_head = [], [], (span, tuple(map(str, alignments)), lead)
                    case "html_block", _ if len(stack) == 1 and raw[s:e].strip() == b"<!-- timeline -->":
                        timeline = span[1]
                        return False
                    case _:
                        skip = name
            case _ if tag == "Item":
                buf.append((ev, s, e))
        return True

    all(starmap(consume, pyromark.events_with_range(source, options=opts)))
    limit = len(starts) if timeline is None else timeline
    refs = pyromark.reference_definitions(source, options=opts).values() if "]:" in source else ()
    defs = tuple(_Block("definition", sp, top_level=True) for e in refs if (sp := _line_span(raw, starts, e["span"]["start"], e["span"]["end"]))[1] <= limit)
    ordered = tuple(sorted((*blocks, *defs), key=lambda b: b.span))
    verbatim = frozenset(n for b in ordered if b.kind in {"fence", "code_block", "definition"} for n in range(b.span[0] + (b.kind == "fence"), b.span[1] - (b.kind == "fence")))
    return ordered, tuple(tables), tuple(inlines), tuple(list_firsts), verbatim, timeline, starts


def _plain(raw: bytes, inline: _Inline, *, entry: bool, rewrite: Callable[[str], str] = _strip_emoji) -> str:
    b, e = inline.span
    ends = (b, *(stop for _, stop, _ in inline.ops))
    txt = f"{''.join(f'{raw[p:s].decode()}{rewrite(raw[s:x].decode()) if k else ""}' for p, (s, x, k) in zip(ends, inline.ops))}{raw[ends[-1] : e].decode()}"
    return _TERMINAL.sub("", txt) if entry and inline.ends_text else txt


def _leader(text: str, inline: _Inline) -> re.Match[str] | None:
    found = _LEADER.match(text)
    return found if found and len(text[: found.end()].encode()) <= inline.ref_start - inline.span[0] else None


def _inline_edit(doc: _Markdown, inline: _Inline, text: str) -> _Edit:
    (s, e), starts = inline.lines, doc.parsed[6]
    end_b = starts[e] - 1 if e < len(starts) else len(doc.raw)
    return s, e, tuple(f"{doc.raw[starts[s] : inline.span[0]].decode()}{text}{doc.raw[inline.span[1] : end_b].decode()}".split("\n"))


def _excess(texts: tuple[str, ...], row_lines: tuple[int, ...]) -> tuple[int, ...]:
    limit, *counts = (len(_UNESCAPED_PIPE.findall(_TRAILING_PIPE.sub("", texts[n].lstrip(" >").rstrip().removeprefix("|")))) for n in row_lines)
    return tuple(n for n, count in zip(row_lines[1:], counts, strict=True) if count > limit)


def _table_codes(path: Path, col: str, keep: Callable[[str, dict[str, str]], bool]) -> tuple[str, ...]:
    source = "\n".join(path.read_text(encoding="utf-8").splitlines())
    raw = source.encode()
    return tuple(
        code
        for _, _, (header, *rows), _, lead in _parse_markdown(source, raw)[1]
        for columns in (tuple(raw[c.span[0] : c.span[1]].decode() for c in header),)
        for row in rows
        if col in (cells := dict(zip(columns, row))) and keep(lead, {k: raw[v.span[0] : v.span[1]].decode() for k, v in cells.items()})
        for _, _, code in cells[col].codes
    )


@cache
def _enumeration_words() -> re.Pattern[str]:
    words = _table_codes(Path(__file__).parents[1] / "references" / "word-map.md", "[WORDS]", lambda _, row: row.get("[CATEGORY]") == "Enumeration")
    return re.compile(rf"(?i)(?<!\ba )\b(?:{'|'.join(map(re.escape, words))})\b(?!-\w)")


@cache
def _section_order(root: Path, /) -> frozendict[str, int]:
    paths = {p.resolve(): p for p in (root / "CLAUDE.md", root / "AGENTS.md") if p.is_file()}.values()
    return next((frozendict(zip(ls, count())) for p in paths if (ls := _table_codes(p, "[LABEL]", lambda lead, _: lead.startswith("[SECTIONS]:")))), frozendict())


# --- [MARKDOWN_FIXES]


def _leaders(doc: _Markdown) -> Iterator[_Edit]:
    return (
        _inline_edit(doc, inline, f"{label}: {lead.string[lead.end() :]}")
        for firsts in doc.parsed[3]
        for cards in (count(1),)
        for inline in firsts
        if (lead := _leader(doc.raw[slice(*inline.span)].decode(), inline)) is not None
        for path in (lead["path"],)
        for label in (f"[{next(cards):02}]-{_label(Path(path).stem)}({path})" if path is not None else "-".join(map(_label, _LABEL.findall(lead["chain"]))),)
    )


def _headings(doc: _Markdown) -> Iterator[_Edit]:
    heads = tuple(
        (block, inline)
        for block in doc.parsed[0]
        if block.top_level and block.level in {2, 3} and (inline := block.inline) and inline.span[0] < inline.span[1] and tuple(code[:2] for code in inline.codes) != (inline.span,)
    )

    def number(prev: tuple[int, int], level: int) -> tuple[int, int]:
        major, minor = prev
        return (major + 1, 0) if level == 2 else (major, minor + 1)

    ids = islice(accumulate((block.level for block, _ in heads), number, initial=(0, 0)), 1, None)
    return (
        (*block.span, (f"{'#' * block.level} [{major:02}{f'.{minor}' if minor else ''}]-{title if inline.links else '-'.join(_LABEL.findall(title) or [_label(title)])}",))
        for (block, inline), (major, minor) in zip(heads, ids)
        for title in (re.sub(r"^\[[\d.]+\]-", "", doc.raw[slice(*inline.span)].decode()),)
    )


def _tables(doc: _Markdown) -> Iterator[_Edit]:
    def formatted(table: _Table) -> _Edit:
        span, alignments, rows, _, _ = table
        head, *body = rows
        headers = [_plain(doc.raw, c, entry=False, rewrite=lambda t: _label(t) if t.strip() else t) for c in head]
        cells, aligns = [[_plain(doc.raw, c, entry=True) for c in row] for row in body], [_ALIGNS.get(a, (":-", "<")) for a in alignments]
        idx = headers[:1] == ["[INDEX]"]
        headers, aligns, cells = (headers[1:], aligns[1:], [r[1:] for r in cells]) if idx else (headers, aligns, cells)
        num = idx or len(cells) > 1
        grid = [[_UNESCAPED_PIPE.sub(lambda m: f"{m[0][:-1]}\\|", c) for c in r] for r in ([["[INDEX]", *headers], *([f"[{n:02}]", *r] for n, r in enumerate(cells, 1))] if num else [headers, *cells])]
        delims = [(":-:", "^"), *aligns] if num else aligns
        widths = [max(len(d), *map(_display_width, col)) for (d, _), col in zip(delims, zip(*grid))]
        ind = (first := doc.texts[span[0]])[: len(first) - len(first.lstrip(" >"))]
        hdr, *brows = (f"{ind}| {' | '.join(format(c, f'{sp}{w + len(c) - _display_width(c)}') for (_, sp), c, w in zip(delims, row, widths))} |" for row in grid)
        return (*span, (hdr, f"{ind}| {' | '.join(d.replace('-', '-' * (w - len(d) + 1)) for (d, _), w in zip(delims, widths))} |", *brows))

    return (formatted(table) for table in doc.parsed[1] if not _excess(doc.texts, table[3]))


def _spacing(doc: _Markdown) -> Iterator[_Edit]:
    def edit(a: _Block | None, b: _Block | None) -> _Edit:
        s, e = a.span[1] if a else 0, b.span[0] if b else len(doc.texts)
        blanks = 0 if a is None or b is None else 1 if a.kind in {"heading", "table"} or b.kind == "table" else 0 if b.starts_item and s > 0 and doc.texts[s - 1].endswith(":") else min(e - s, 1)
        part = doc.texts[s:e]
        return s, e, part if any(map(str.strip, part)) else ("",) * blanks

    return starmap(edit, pairwise((None, *doc.parsed[0], None)))


# --- [SOURCE]


@cache
def _ts_engine(language: str, query: str) -> tuple[tree_sitter.Parser, tree_sitter.Query]:
    mod, _, attr = language.partition(":")
    ptr: object = resolve_name(f"tree_sitter_{mod}:{attr or 'language'}")()
    return tree_sitter.Parser(lang := tree_sitter.Language(ptr)), tree_sitter.Query(lang, query)


def _beside(pattern: re.Pattern[str], doc: _Source, a: int, b: int, *, below: bool, pred: Callable[[_Code], bool] | None = None) -> bool:
    div, nbr = (b, a) if below else (a, b)
    return bool((c := doc.lines[div].comment) and c.kind == "divider" and (pred is None or pred(doc.lines[nbr])) and pattern.search(doc.texts[nbr].rstrip()))


def _bracketed(br: str, listed: str, doc: _Source, a: int, b: int) -> bool:
    op = doc.lines[b].brackets
    return bool(ch := op[-1:]) and (ch in br or (ch in listed and any(doc.lines[n].brackets == op and doc.texts[n].rstrip().endswith(",") for n in (a, b))))


def _block_opening(d: _Source, a: int, b: int) -> bool:
    t, ls = d.texts, d.lines
    h = next((n for n in range(a, -1, -1) if t[n].strip() and not ls[n].brackets), a)
    return bool((c := ls[b].comment) and c.kind == "divider" and t[a].rstrip().endswith(":") and not re.match(r"(?:async\s+)?def\b", t[h].lstrip()) and _indent(t[b]) > _indent(t[h]))


def _top_level(d: _Source, a: int, b: int) -> bool:
    t, ls = d.texts, d.lines

    def stmt(n: int, /) -> bool:
        return bool(t[n][:1].strip()) and not ls[n].brackets and ls[n].comment is None

    nbrs = (next(filter(stmt, range(a, -1, -1)), None), next(filter(stmt, range(b, len(ls))), None))
    div = any((c := ls[n].comment) and c.kind == "divider" and not _indent(t[n]) for n in (a, b))
    return b - a == 3 and div and not all(ls[n].comment for n in (a, b)) and any(n is not None and re.match(r"@|(?:async\s+)?def\b|class\b", t[n]) for n in nbrs)


@cache
def _grammars() -> frozendict[str, _Grammar]:
    code = partial(_Grammar, marker="//")

    def beside(pattern: str, /, *, below: bool = True, pred: Callable[[_Code], bool] | None = None) -> Callable[[_Source, int, int], bool]:
        return partial(_beside, re.compile(pattern), below=below, pred=pred)

    ecma = partial(code, query="[(comment) (hash_bang_line)] @comment", gaps=(beside(r"[{[(]$|^\s*(?:case\b.*|default\s*):$|\btype\b.*=$"), beside(r"^\s*\|", below=False)))
    py_mask = partial(re.sub, r"(?m)^# /// [a-zA-Z0-9-]+$\s(?:^#(?:| .*)$\s)+^# ///$", lambda b: re.sub(r"[^\n]", " ", b[0]))
    py_gaps = (_block_opening, partial(_bracketed, "([{", ""), _top_level, beside(r"^\s", pred=lambda ln: ln.doc_end))
    yml_gaps = (lambda d, a, _: any(s <= a <= e for s, e in d.chomped), beside(r":$", pred=lambda ln: ln.colon_end))
    c_family = partial(code, query="(comment) @comment (preproc_arg) @argument", gaps=(beside(r"[{[(]$|^\s*(?:(?:public|protected|private)\s*|case\b.*|default\s*):$"),), strict=True, sequential=True)
    cs = re.compile(
        r"(?!\[|(?:global\s+)?using\b|namespace\b|extern\b|(?:(?:public|internal|private|protected|file|static|sealed|abstract|partial|readonly|unsafe|ref|new)\s+)*(?:class|record|struct|interface|enum|delegate)\b)\S"
    )
    return frozendict({
        ".py": _Grammar("python", '(comment) @comment ["(" ")" "[" "]" "{" "}"] @bracket (expression_statement (string) @doc)', mask=py_mask, gaps=py_gaps, foreign=f"\u200b{_BIDI_CONTROLS}"),
        ".sh": _Grammar("bash"),
        ".nix": _Grammar("nix", nested=True),
        ".toml": _Grammar("toml", prose=True, gaps=(beside(r"^\[.*\]$|\[$"),)),
        **dict.fromkeys((".yml", ".yaml"), _Grammar("yaml", '(comment) @comment ":" @colon (block_scalar) @scalar', prose=True, gaps=yml_gaps)),
        ".cs": code("c_sharp", statement=cs, strict=True),
        **dict.fromkeys((".c", ".cc", ".cpp", ".cppm", ".cxx", ".h", ".hh", ".hpp", ".hxx", ".inl", ".ipp", ".ixx", ".tpp", ".mm", ".metal"), c_family("cpp")),
        ".m": c_family("objc"),
        ".css": _Grammar("css", marker="/*", gaps=(beside(r"\{$"),), strict=True, tail=" */"),
        **dict.fromkeys((".ts", ".mts", ".cts"), ecma("typescript:language_typescript")),
        ".tsx": ecma("typescript:language_tsx"),
        **dict.fromkeys((".js", ".jsx"), ecma("javascript")),
        **dict.fromkeys((".json", ".jsonc"), code("json", prose=True, gaps=(beside(r"[{[]$"),), nested=True)),
        ".java": code("java", "(line_comment) @comment"),
        ".swift": code("swift", "[(comment) (shebang_line)] @comment", gaps=(beside(r"\{$"),)),
        ".sql": _Grammar("sql", marker="--"),
        ".lua": _Grammar("lua", "[(comment) (hash_bang_line)] @comment", marker="--", gaps=(beside(r"\bfunction\b.*\)$|\b(?:then|do|else|repeat)$|[{[(]$"),), lua_long=True),
        ".rs": code(
            "rust",
            '[(line_comment) (shebang)] @comment ["(" ")" "[" "]" "{" "}"] @bracket',
            gaps=(beside(r"^(?!\s*(?:pub(?:\([^)]*\))?\s+)?mod\b).*[{[(]$"), partial(_bracketed, "([", "{")),
            foreign=f"\u200b\u00ad\u2060{_BIDI_CONTROLS}",
        ),
    })


# --- [SOURCE_FIXES]


def _empty_sections(doc: _Source) -> Iterator[_Edit]:
    texts, end = doc.texts, len(doc.texts)
    rows = tuple(n for n in reversed(range(end)) if texts[n].strip())

    def previous(state: tuple[int, int, int], n: int) -> tuple[int, int, int]:
        section, divider, content = state
        match doc.lines[n].comment:
            case _Comment(kind="divider", full=True):
                return n, n, content
            case _Comment(kind="divider"):
                return section, n, content
            case _:
                return section, divider, n

    following = accumulate(rows, previous, initial=(end, end, end))
    deleted = frozenset(
        removed
        for (upper, n), (section, divider, content) in zip(pairwise((end, *rows)), following)
        if (comment := doc.lines[n].comment) and comment.kind == "divider" and content >= (section if comment.full else divider)
        for removed in range(n, upper)
    )
    trailing = takewhile(lambda n: n in deleted or not texts[n].strip(), reversed(range(end))) if deleted else ()
    return ((n, n + 1, ()) for n in deleted.union(trailing))


def _lone_subsections(doc: _Source) -> Iterator[_Edit]:
    indents = [_indent(t) if t.strip() else -1 for t in doc.texts]
    subs = [(sec, indents[n], n) for (n, d), sec in zip(doc.dividers, accumulate((n if d.full else -1 for n, d in doc.dividers), max)) if not d.full and sec >= 0]
    counts = Counter((sec, ind) for sec, ind, _ in subs)
    return ((n, n + 1 + (doc.texts[n + 1 : n + 2] == ("",)), ()) for sec, ind, n in subs if counts[sec, ind] == 1 and ind not in indents[sec + 1 : n])


def _divider_spacing(doc: _Source) -> Iterator[_Edit]:
    nonblank, divs = [n for n, t in enumerate(doc.texts) if t.strip()], {n for n, _ in doc.dividers}
    first = min(divs, default=len(doc.texts))
    pre = all(doc.lines[n].comment for n in nonblank if n < first)
    return ((a + 1, b, ("",) * (b != first or not pre)) for a, b in pairwise(nonblank) if (a in divs or b in divs) and not any(g(doc, a, b) for g in doc.grammar.gaps))


# --- [COMPOSITION] ----------------------------------------------------------------------

_MD_FIXES: tuple[Callable[[_Markdown], Iterable[_Edit]], ...] = (
    lambda d: ((n, n + 1, (t.rstrip(),)) for n, t in enumerate(d.texts[: d.parsed[5]]) if n not in d.parsed[4]),
    lambda d: (
        _inline_edit(d, i, re.sub(r"[ \t]*\\?\n(?:[ \t]*>[ \t]?)*[ \t]*", " ", d.raw[i.span[0] : i.span[1]].decode())) for i in d.parsed[2] if i.kind == "paragraph" and i.lines[1] - i.lines[0] > 1
    ),
    lambda d: (_inline_edit(d, i, _plain(d.raw, i, entry=i.starts_item)) for i in d.parsed[2] if i.kind != "cell" and i.span[0] < i.span[1]),
    _leaders,
    _headings,
    lambda d: (_inline_edit(d, i, f"{t}:") for b in d.parsed[0] if b.introduces and (i := b.inline) and not i.links and re.fullmatch(r"\[[A-Z_]+\]", t := d.raw[i.span[0] : i.span[1]].decode())),
    _tables,
    _spacing,
)
_SRC_FIXES: tuple[Callable[[_Source], Iterable[_Edit]], ...] = (
    lambda d: (
        (n, n + 1, (f"{_TERMINAL.sub('', c.text) if c.kind == 'prose' and (not b or b.kind != 'prose') else c.text}{c.tail}",))
        for n, (c, b) in enumerate(pairwise((*(x.comment for x in d.lines), None)))
        if c
    ),
    _empty_sections,
    _lone_subsections,
    _divider_spacing,
)


def _lint_one(path: Path, order: frozendict[str, int], *, fix: bool) -> tuple[tuple[_Finding, ...], int]:
    with path.open(encoding="utf-8") as file:
        texts = tuple(line.removesuffix("\n") for line in file)
    doc: _Markdown | _Source
    match path.suffix:
        case ".md":
            doc = reduce(_applied, _MD_FIXES, _Markdown(path, tuple(map(_Line, texts, count()))))
            blocks, tables, inlines, *_ = doc.parsed
            titles = [(b.span[0], doc.raw[i.span[0] : i.span[1]].decode() if (i := b.inline) and i.span[0] < i.span[1] else "") for b in blocks if b.top_level and b.level == 1]
            found = (
                *(() if titles else (_Finding(0, _Rule.H1_ABSENT),)),
                *(_Finding(n, _Rule.H1_LABEL, doc.texts[n]) for idx, (n, t) in enumerate(titles) if idx or t != _label(t)),
                *(_Finding(n, _Rule.NUMBER, m[0]) for b in blocks if b.kind == "paragraph" for n in range(*b.span) if (m := _NUMBER.match(doc.texts[n].lstrip()))),
                *(_Finding(ln, _Rule.TARGET, t) for i in inlines for ln, d in i.links if (t := unquote(d).partition("#")[0]) and ":" not in t and not (path.parent / t).exists()),
                *(_Finding(n, _Rule.CELLS) for _, _, _, row_lines, _ in tables for n in _excess(doc.texts, row_lines)),
                *(_Finding(i.lines[0], _Rule.ITEM_WIDTH) for i in inlines if i.starts_item and _display_width(doc.texts[i.lines[0]]) > _COLUMNS),
                *(_Finding(sp[0], _Rule.TABLE_WIDTH) for sp, *_ in tables if any(_display_width(t) > _COLUMNS for t in doc.texts[slice(*sp)])),
                *(
                    finding
                    for inline in inlines
                    for begin, end in (inline.span,)
                    if begin < end
                    for text in (doc.raw[begin:end].decode(),)
                    for lead in (_leader(text, inline) if inline.kind == "paragraph" else None,)
                    for finding in _worded(
                        inline.lines[0],
                        text[lead.end() if lead else 0 :],
                        _omit_spans(doc.raw, begin, end, tuple((s, x) for s, x, _ in inline.codes)),
                        entry=inline.kind == "cell" or inline.starts_item,
                    )
                ),
                *_hidden(doc.texts, ""),
            )
        case suffix:
            grammar = _grammars()[suffix]
            doc = reduce(_applied, _SRC_FIXES, _Source(path, grammar, order, *grammar.lexed(texts)))
            sections = [(n, d) for n, d in doc.dividers if d.full]
            firsts = {d.value: n for n, d in reversed(sections)}
            ranks = [
                (n, d.value, -1 if idx == 0 and grammar.statement is not None and grammar.statement.match(next((t for t in doc.texts[n + 1 :] if t.strip()), "")) is not None else order[d.value])
                for idx, (n, d) in enumerate(sections)
                if d.value in order
            ]
            found = (
                *(_Finding(n, _Rule.REPEATED, d.value) for n, d in sections if firsts[d.value] != n and not grammar.sequential),
                *(_Finding(n, _Rule.ORPHAN, d.value) for n, d in takewhile(lambda pair: not pair[1].full, doc.dividers)),
                *(_Finding(n, _Rule.ORDER, label) for (n, label, rank), hi in zip(ranks, accumulate((r for *_, r in ranks), max, initial=-1)) if rank < hi),
                *(_Finding(n, _Rule.COMMENT, body) for n, ln in enumerate(doc.lines) for body in ln.refused),
                *(
                    (
                        finding
                        for prose, run in groupby(enumerate(doc.lines), lambda pair: bool(pair[1].comment and pair[1].comment.kind == "prose"))
                        if prose and (bodies := tuple((n, ln.comment.value) for n, ln in run if ln.comment))
                        for joined in (" ".join(body for _, body in bodies),)
                        for source in (f"x {joined}",)
                        for spans in (tuple((r["start"], r["end"]) for ev, r in pyromark.events_with_range(source) if isinstance(ev, dict) and "Code" in ev) if "`" in joined else (),)
                        for raw in (source.encode() if spans else b"",)
                        for finding in _worded(bodies[0][0], joined, _omit_spans(raw, 2, len(raw), spans) if spans else joined, entry=True)
                    )
                    if grammar.prose
                    else (_Finding(n, _Rule.COMMENT, c.value) for n, ln in enumerate(doc.lines) if (c := ln.comment) and c.kind == "prose")
                ),
                *_hidden(doc.texts, grammar.foreign),
            )
    match fix, doc.edits:
        case True, edits if edits:
            path.write_text("".join(f"{t}\n" for t in doc.texts), encoding="utf-8")
    origins = (*(ln.origin for ln in doc.lines), len(texts))
    return tuple(sorted((f if fix else replace(f, line=origins[f.line]) for f in found), key=lambda f: f.line)), doc.edits


def _lint_batch(items: tuple[tuple[Path, frozendict[str, int]], ...], *, fix: bool) -> bytes:
    return msgspec.msgpack.encode(tuple(_lint_one(p, o, fix=fix) for p, o in items))


def main(argv: Sequence[str] | None = None, /) -> int:
    """Report findings of Markdown and source comments, or write their fixes."""
    parser = argparse.ArgumentParser(description=main.__doc__)
    parser.add_argument("paths", nargs="*", type=Path, help="Files and folders, else the working folder.")
    parser.add_argument("--fix", action=argparse.BooleanOptionalAction, default=False, help="Write each fixable finding's fix.")
    ns = parser.parse_intermixed_args(argv)
    paths, fix = tuple(map(Path, ns.paths)), bool(ns.fix)
    match next((p for p in paths if not p.exists()), None):
        case Path() as missing:
            parser.error(f'"{missing}" does not exist.')
        case _:
            pass

    cwd, gs = Path.cwd().resolve(), _grammars()

    def git(directory: Path, /, *args: str | Path) -> str:
        return subprocess.run(("git", "-C", directory, *args), check=False, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout

    roots = {
        target: next((p for p in (folder, *folder.parents) if (p / ".git").exists()), None) for target in paths or (Path(),) for folder in ((target if target.is_dir() else target.parent).resolve(),)
    }
    tops = {
        root: root if (root / ".git").is_dir() else Path(view).resolve() if (view := git(root, "rev-parse", "--show-toplevel").strip()) else None
        for root in dict.fromkeys(root for root in roots.values() if root is not None)
    }

    def group(target: Path) -> tuple[str, bool]:
        return str(root) if (root := roots[target]) is not None else "", target.is_absolute()

    def sourced(root: str, group_paths: Iterable[Path], *, absolute: bool) -> Iterator[tuple[Path, Path | None]]:
        match tops.get(Path(root)) if root else None:
            case None:
                return ((p, None) for target in group_paths for p in (target.rglob("*") if target.is_dir() else (target,)))
            case top:
                names = git(top, "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--deduplicate", "--", *(t.resolve() for t in group_paths), ":(exclude,attr:linguist-generated=true)")
                return ((p if absolute else p.relative_to(cwd, walk_up=True), top) for name in names.split("\0") if name for p in (top / name,))

    fs = dict(entry for (root, absolute), selected in groupby(sorted(roots, key=group), key=group) for entry in sourced(root, selected, absolute=absolute))
    order = cache(_section_order)
    work = tuple((p, order(t) if t and p.suffix != ".md" else frozendict()) for p, t in sorted(fs.items()) if (p.suffix == ".md" or p.suffix in gs) and p.is_file() and not p.is_symlink())
    match min(os.process_cpu_count() or 1, len(work) // 64):
        case pool if pool < 2:
            reports = tuple(_lint_one(p, o, fix=fix) for p, o in work)
        case pool:
            dec = msgspec.msgpack.Decoder(tuple[tuple[tuple[_Finding, ...], int], ...])
            batches = tuple(map(dec.decode, anyio.run(anyio.amap, lambda b: anyio.to_process.run_sync(partial(_lint_batch, fix=fix), b), tuple(work[i::pool] for i in range(pool)))))
            reports = tuple(r for row in zip_longest(*batches) for r in row if r is not None)
    found = [f"{p}:{f.line + 1}: {f.rule.format(subject=f.subject, limit=_COLUMNS)}\n" for (p, _), (fs, _) in zip(work, reports) for f in fs]
    fixable = [] if fix else [f"{p}: fixable {e}\n" for (p, _), (_, e) in zip(work, reports) if e]
    edited = sum(e for _, e in reports)
    sys.stdout.writelines((*fixable, *found, f"findings: {len(found)}, {'fixed' if fix else 'fixable'}: {edited}\n"))
    return int(bool(found or (edited and not fix)))


if __name__ == "__main__":
    sys.exit(main())
