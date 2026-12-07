#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "cyclopts", "markdown-it-py", "mdit-py-plugins", "msgspec", "pygments", "regex", "wcwidth"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Checks and fixes Markdown and source comments."""

from enum import StrEnum
from functools import cache, cached_property, partial, reduce
from pathlib import Path
import re
import subprocess
import sys
lazy from bisect import bisect_left, bisect_right
lazy from collections import Counter
lazy from collections.abc import Callable, Iterable, Iterator
lazy from itertools import accumulate, count, groupby, pairwise, takewhile

import msgspec
from msgspec.structs import replace
from pygments import token
import regex
lazy import anyio
lazy import anyio.to_process
lazy import cyclopts
lazy from cyclopts.types import ExistingPath
lazy from markdown_it import MarkdownIt
lazy from markdown_it.helpers import parseLinkDestination, parseLinkLabel, parseLinkTitle
lazy from markdown_it.rules_block.table import escapedSplit
lazy from markdown_it.rules_inline import StateInline
lazy from markdown_it.token import Token
lazy from markdown_it.tree import SyntaxTreeNode
lazy from mdit_py_plugins.front_matter import front_matter_plugin
lazy import pygments.lexers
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


# --- [CONSTANTS] ------------------------------------------------------------------------

_COLUMNS = 150
_DIVIDER_WIDTH = 90
_TIMELINE = "<!-- timeline -->"
_LINE_COMMENT = regex.compile(r"(?P<marker>\p{P}+) (?P<body>--- (?P<label>\[[^\]]+\])(?P<fill> -+)?|\S.*)")
_DIRECTIVE = re.compile(r"@[a-z]|[a-z][a-z0-9-]*(?::|-(?:ignore|disable|enable|expect-error|nocheck)\b| (?:disable|enable)\b)|noqa\b|<(?:reference|amd-module)\b|Copyright \S|SPDX-License-Identifier:")
_LEADER = re.compile(r"(?P<chain>\[[^\]]*\](?:-\[[^\]]*\])*)(?:\((?P<path>[^)]*)\):|:?) ")
_LABEL = re.compile(r"\[[^\]]*\]")
_EMOJI = regex.compile(r"(?(DEFINE)(?<emoji>\p{Extended_Pictographic}[\p{Emoji_Modifier}\ufe0f]*\u200d?)) (?&emoji)+|(?&emoji)+ ?")
_TERMINAL = re.compile(r"(?<=[^\s.,;!?])[.,;!?]+$")
_TICKS = re.compile(r"`+")
_LINE_BREAK = re.compile(r"[ \t]*\\?\n[ \t]*")
_ARTICLE = re.compile(r"(?i)(?:a|an|the)\s+\S")
_NUMBER = re.compile(r"\d+(?:\.\w+)+\.(?= )")
_ALIGNS = {"text-align:center": (":-:", "^"), "text-align:right": ("-:", ">")}
_BLOCKS = ("paragraph", "heading", "fence", "code_block", "table", "html_block", "hr", "front_matter", "definition")

# --- [MODELS] ---------------------------------------------------------------------------


class _Edit(msgspec.Struct, frozen=True, order=True):
    start: int
    stop: int
    texts: tuple[str, ...]


class _Finding(msgspec.Struct, frozen=True):
    line: int
    rule: _Rule
    subject: str = ""


class _Piece(msgspec.Struct, frozen=True):
    token: Token
    source: str
    referenced: bool


class _Comment(msgspec.Struct, frozen=True):
    text: str


class _Prose(_Comment, frozen=True):
    body: str


class _Divider(_Comment, frozen=True):
    label: str
    full: bool


class _Line(msgspec.Struct, frozen=True):
    text: str
    origin: int


class _Code(_Line, frozen=True):
    brackets: str = ""
    last: tuple[str, ...] = token.Text
    comment: _Comment | None = None


class _Markdown(msgspec.Struct, frozen=True, dict=True):
    path: Path
    lines: tuple[_Line, ...]
    edits: int = 0

    @cached_property
    def texts(self) -> tuple[str, ...]:
        return tuple(line.text for line in self.lines)

    @cached_property
    def nodes(self) -> tuple[SyntaxTreeNode, ...]:
        tokens = _parser().parse("\n".join(self.texts))
        end = next((n + 1 for n, block in enumerate(tokens) if block.type == "html_block" and block.level == 0 and block.content.strip() == _TIMELINE), len(tokens))
        return tuple(SyntaxTreeNode(tokens[:end]).walk())

    @cached_property
    def pieces(self) -> dict[SyntaxTreeNode, tuple[_Piece, ...]]:
        return {inline: _pieces(inline) for _, inline, _ in _inlines(self.nodes)}


class _Grammar(msgspec.Struct, frozen=True):
    lexer: str
    marker: str = "#"
    prose: bool = False
    mask: Callable[[str], str] = str
    gaps: tuple[Callable[[_Source, int, int], bool], ...] = ()
    tight: tuple[Callable[[_Source, int, int], bool], ...] = ()
    statement: re.Pattern[str] | None = None
    nested: bool = False


class _Source(msgspec.Struct, frozen=True, dict=True):
    path: Path
    grammar: _Grammar
    order: frozendict[str, int]
    lines: tuple[_Code, ...]
    edits: int = 0

    @cached_property
    def texts(self) -> tuple[str, ...]:
        return tuple(line.text for line in self.lines)

    @cached_property
    def dividers(self) -> tuple[tuple[int, _Divider], ...]:
        return tuple((n, line.comment) for n, line in enumerate(self.lines) if isinstance(line.comment, _Divider))


class _Report(msgspec.Struct, frozen=True):
    findings: tuple[_Finding, ...]
    edits: int


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TEXT]


def _label(word: str) -> str:
    name = re.sub(r"\W+", "_", word.strip("[] ")).strip("_").upper()
    return f"[{int(name):02}]" if name.isdecimal() else f"[{name}]"


def _indent(text: str) -> int:
    return len(text) - len(text.lstrip())


def _worded(line: int, raw: str, prose: str, *, entry: bool) -> Iterator[_Finding]:
    if _ARTICLE.match(raw):
        yield _Finding(line, _Rule.ARTICLE)
    if entry and raw[:1].islower():
        yield _Finding(line, _Rule.LOWERCASE)
    yield from (_Finding(line, _Rule.ENUMERATION, word) for word in _enumeration_words().findall(prose))


def _spliced[L: _Line](lines: tuple[L, ...], edits: list[_Edit]) -> tuple[L, ...]:
    def replaced(edit: _Edit) -> Iterable[L]:
        kept = lines[edit.start : edit.stop]
        if len(kept) == len(edit.texts):
            return (replace(line, text=text) for line, text in zip(kept, edit.texts))
        return (type(lines[edit.start])(text=text, origin=lines[edit.start].origin) for text in edit.texts)

    stops = (0, *(edit.stop for edit in edits))
    return (*(*(*lines[stop : edit.start], *replaced(edit)) for stop, edit in zip(stops, edits)), *lines[edits[-1].stop :])


def _applied[D: (_Markdown, _Source)](document: D, fix: Callable[[D], Iterable[_Edit]]) -> D:
    match sorted(edit for edit in fix(document) if edit.texts != document.texts[edit.start : edit.stop]):
        case []:
            return document
        case edits:
            return replace(document, lines=_spliced(document.lines, edits), edits=document.edits + len(edits))


# --- [MARKDOWN]


@cache
def _parser() -> MarkdownIt:
    return MarkdownIt("commonmark", {"inline_definitions": True, "store_labels": True, "tasklists": True}).enable("table").use(front_matter_plugin).disable("text_join")


def _pieces(inline: SyntaxTreeNode) -> tuple[_Piece, ...]:
    text = inline.content

    def label_end(start: int) -> int:
        return parseLinkLabel(StateInline(text, _parser(), {}, []), start)

    def link_end(label: int, *, referenced: bool) -> int:
        if referenced:
            closing = label_end(label + 1) if text.startswith("[", label + 1) else -1
            return label + 1 if closing < 0 else closing + 1
        opened = len(text) - len(text[label + 2 :].lstrip(" \t\n"))
        destination = parseLinkDestination(text, opened, len(text))
        titled = len(text) - len(text[destination.pos if destination.ok else opened :].lstrip(" \t\n"))
        title = parseLinkTitle(text, titled, len(text))
        return text.index(")", title.pos if title.ok else titled) + 1

    offset, previous, links, pieces = 0, None, list[bool](), list[_Piece]()
    for part in (child for node in inline.children for child in node.to_tokens()):
        referenced = "label" in part.meta
        if part.type == "link_open":
            links.append(referenced)
        inside = any(links) or (part.type == "image" and referenced)
        match previous, part:
            case Token(type="link_open", markup="autolink"), Token(type="text"):
                end = offset
            case _, Token(type="code_inline", markup=ticks):
                end = next(run.end() for run in _TICKS.finditer(text, text.index(ticks, offset) + len(ticks)) if len(run[0]) == len(ticks))
            case _, Token(type="link_open", markup="autolink"):
                end = text.index(">", offset)
            case _, Token(type="link_close", markup="autolink"):
                links.pop()
                end = text.index(">", offset) + 1
            case _, Token(type="link_open"):
                end = text.index("[", offset) + 1
            case _, Token(type="link_close"):
                end = link_end(text.index("]", offset), referenced=links.pop())
            case _, Token(type="image"):
                end = link_end(label_end(text.index("![", offset) + 1), referenced=referenced)
            case _, Token(type="text" | "html_inline", content=content):
                end = text.index(content, offset) + len(content)
            case _, Token(type="softbreak" | "hardbreak"):
                end = text.index("\n", offset) + 1
            case _, Token(markup=markup):
                end = text.index(markup, offset) + len(markup)
        pieces.append(_Piece(part, text[offset:end], inside))
        offset, previous = end, part
    return tuple(pieces)


def _prose(pieces: Iterable[_Piece]) -> str:
    return "".join(piece.source for piece in pieces if piece.token.type != "code_inline")


def _plain(pieces: tuple[_Piece, ...], *, entry: bool, rewrite: Callable[[str], str] = lambda text: _EMOJI.sub("", text)) -> str:
    text = "".join(piece.source if piece.referenced or piece.token.type != "text" else rewrite(piece.source) for piece in pieces if piece.referenced or piece.token.tag not in {"em", "strong"})
    return _TERMINAL.sub("", text) if entry and pieces and pieces[-1].token.type == "text" else text


def _mapped(nodes: Iterable[SyntaxTreeNode], *types: str) -> Iterator[tuple[SyntaxTreeNode, tuple[int, int]]]:
    return ((node, span) for node in nodes if node.type in types and (span := node.map) is not None)


def _inlines(nodes: Iterable[SyntaxTreeNode]) -> Iterator[tuple[SyntaxTreeNode, SyntaxTreeNode, tuple[int, int]]]:
    return ((block, inline, span) for block in nodes for inline, span in _mapped(block.children, "inline"))


def _starts_item(block: SyntaxTreeNode) -> bool:
    return block.previous_sibling is None and block.parent is not None and block.parent.type == "list_item"


def _leader(document: _Markdown, inline: SyntaxTreeNode) -> re.Match[str] | None:
    found = _LEADER.match(inline.content)
    return found if found and sum(len(piece.source) for piece in takewhile(lambda piece: not piece.referenced, document.pieces[inline])) >= found.end() else None


def _inline_edit(document: _Markdown, inline: SyntaxTreeNode, span: tuple[int, int], text: str) -> _Edit:
    start, stop = span
    first, last = document.texts[start], document.texts[stop - 1]
    head, tail = inline.content.partition("\n")[0], inline.content.rpartition("\n")[2]
    return _Edit(start, stop, (f"{first[: first.rfind(head)]}{text}{last[last.rfind(tail) + len(tail) :]}",))


def _rows(table: SyntaxTreeNode) -> list[list[SyntaxTreeNode]]:
    return [[*cell.children for cell in row.children] for part in table.children for row in part.children]


def _excess(document: _Markdown, table: SyntaxTreeNode) -> list[int]:
    header, *body = (span[0] for _, span in _mapped(table.walk(), "tr"))
    columns = len(escapedSplit(document.texts[header].strip()))
    return [n for n in body if len(escapedSplit(document.texts[n].strip())) > columns]


def _code_spans(path: Path, column: str, kept: Callable[[SyntaxTreeNode, dict[str, SyntaxTreeNode]], bool]) -> list[str]:
    tables = (node for node in SyntaxTreeNode(_parser().parse(path.read_text(encoding="utf-8"))).walk() if node.type == "table")
    rows = ((table, dict(zip((cell.content for cell in head), row))) for table in tables for head, *body in (_rows(table),) for row in body)
    return [node.content for table, row in rows if kept(table, row) for node in row[column].walk() if node.type == "code_inline"]


@cache
def _enumeration_words() -> re.Pattern[str]:
    words = _code_spans(Path(__file__).parents[1] / "references" / "word-map.md", "[WORDS]", lambda _, row: "[CATEGORY]" in row and row["[CATEGORY]"].content == "Enumeration")
    return re.compile(rf"(?i)(?<!\ba )\b(?:{'|'.join(map(re.escape, words))})\b(?!-\w)")


@cache
def _section_order(root: Path, /) -> frozendict[str, int]:
    rules = root / "CLAUDE.md"
    listed = lambda table, _: (lead := table.previous_sibling) is not None and lead.type == "paragraph" and lead.children[0].content.startswith("[SECTIONS]:")
    return frozendict(zip(_code_spans(rules, "[LABEL]", listed) if rules.is_file() else (), count()))


# --- [MARKDOWN_FIXES]


def _trimmed(document: _Markdown) -> Iterator[_Edit]:
    verbatim = {n for node, (start, stop) in _mapped(document.nodes, "fence", "code_block", "definition") for n in range(start + (node.type == "fence"), stop - (node.type == "fence"))}
    end = next((span[1] for node, span in _mapped(document.nodes[0].children[-1:], "html_block") if node.content.strip() == _TIMELINE), None)
    return (_Edit(n, n + 1, (text.rstrip(),)) for n, text in enumerate(document.texts[:end]) if n not in verbatim)


def _joined(document: _Markdown) -> Iterator[_Edit]:
    return (_inline_edit(document, inline, span, _LINE_BREAK.sub(" ", inline.content)) for block, inline, span in _inlines(document.nodes) if block.type == "paragraph")


def _plained(document: _Markdown) -> Iterator[_Edit]:
    return (_inline_edit(document, inline, span, _plain(document.pieces[inline], entry=_starts_item(block))) for block, inline, span in _inlines(document.nodes) if block.type not in {"th", "td"})


def _leaders(document: _Markdown) -> Iterator[_Edit]:
    for listing in (node for node in document.nodes if node.type in {"bullet_list", "ordered_list"}):
        cards = count(1)
        firsts = (child for item in listing.children for block in item.children[:1] if block.type == "paragraph" for child in block.children)
        for inline, span in _mapped(firsts, "inline"):
            match _leader(document, inline):
                case None:
                    pass
                case found if found["path"] is not None:
                    yield _inline_edit(document, inline, span, f"[{next(cards):02}]-{_label(Path(found['path']).stem)}({found['path']}): {inline.content[found.end() :]}")
                case found:
                    yield _inline_edit(document, inline, span, f"{'-'.join(map(_label, _LABEL.findall(found['chain'])))}: {inline.content[found.end() :]}")


def _headings(document: _Markdown) -> Iterator[_Edit]:
    numbered = (node for node in document.nodes[0].children if node.tag in {"h2", "h3"} and [child.type for inline in node.children for child in inline.children] not in ([], ["code_inline"]))
    h2 = h3 = 0
    for heading, span in _mapped(numbered, "heading"):
        h2, h3 = (h2 + 1, 0) if heading.tag == "h2" else (h2, h3 + 1)
        title = re.sub(r"^\[[\d.]+\]-", "", "".join(inline.content for inline in heading.children))
        labels = title if any(node.type in {"link", "image"} for node in heading.walk()) else "-".join(_LABEL.findall(title) or [_label(title)])
        yield _Edit(*span, (f"{'#' * int(heading.tag[1])} [{h2:02}{f'.{h3}' if h3 else ''}]-{labels}",))


def _colons(document: _Markdown) -> Iterator[_Edit]:
    return (
        _inline_edit(document, inline, span, f"{inline.content}:")
        for block, inline, span in _inlines(document.nodes)
        if block.type == "paragraph" and block.next_sibling is not None and block.next_sibling.type in {"bullet_list", "ordered_list", "table"}
        if re.fullmatch(r"\[[A-Z_]+\]", inline.content) and not any(child.type == "link" for child in inline.children)
    )


def _tables(document: _Markdown) -> Iterator[_Edit]:
    for table, (start, stop) in _mapped(document.nodes, "table"):
        if _excess(document, table):
            continue
        head, *body = _rows(table)
        headers = [_plain(document.pieces[inline], entry=False, rewrite=lambda text: _label(text) if text.strip() else text) for inline in head]
        cells = [[_plain(document.pieces[inline], entry=True) for inline in row] for row in body]
        aligns = [_ALIGNS.get(str(cell.attrGet("style")), (":-", "<")) for cell in table.walk() if cell.type == "th"]
        indexed = headers[:1] == ["[INDEX]"]
        headers, aligns, cells = (headers[1:], aligns[1:], [row[1:] for row in cells]) if indexed else (headers, aligns, cells)
        numbered = indexed or len(cells) > 1
        grid = [[cell.replace("|", "\\|") for cell in row] for row in ([["[INDEX]", *headers], *([f"[{n:02}]", *row] for n, row in enumerate(cells, 1))] if numbered else [headers, *cells])]
        delimiters = [(":-:", "^"), *aligns] if numbered else aligns
        widths = [max(len(delimiter), *map(width, column)) for (delimiter, _), column in zip(delimiters, zip(*grid))]
        indent = document.texts[start][: len(document.texts[start]) - len(document.texts[start].lstrip(" >"))]
        header, *rows = (f"{indent}| {' | '.join(format(cell, f'{spec}{column + len(cell) - width(cell)}') for (_, spec), cell, column in zip(delimiters, row, widths))} |" for row in grid)
        rule = f"{indent}| {' | '.join(delimiter.replace('-', '-' * (column - len(delimiter) + 1)) for (delimiter, _), column in zip(delimiters, widths))} |"
        yield _Edit(start, stop, (header, rule, *rows))


def _spacing(document: _Markdown) -> Iterator[_Edit]:
    for above, below in pairwise((None, *_mapped(document.nodes, *_BLOCKS), None)):
        start, stop = above[1][1] if above else 0, below[1][0] if below else len(document.texts)
        match above and above[0], below and below[0]:
            case (None, _) | (_, None):
                blanks = 0
            case (SyntaxTreeNode(type="heading" | "table"), _) | (_, SyntaxTreeNode(type="table")):
                blanks = 1
            case _, SyntaxTreeNode() as block if _starts_item(block) and document.texts[start - 1].endswith(":"):
                blanks = 0
            case _:
                blanks = min(stop - start, 1)
        yield _Edit(start, stop, document.texts[start:stop] if "".join(document.texts[start:stop]).strip() else ("",) * blanks)


# --- [MARKDOWN_FINDINGS]


def _markdown_findings(document: _Markdown) -> Iterator[_Finding]:
    titles = [(span[0], inline.content) for node, span in _mapped(document.nodes[0].children, "heading") if node.tag == "h1" for inline in node.children]
    if not titles:
        yield _Finding(0, _Rule.H1_ABSENT)
    yield from (_Finding(n, _Rule.H1_LABEL, document.texts[n]) for index, (n, title) in enumerate(titles) if index or title != _label(title))
    yield from (_Finding(n, _Rule.NUMBER, number[0]) for _, span in _mapped(document.nodes, "paragraph") for n in range(*span) if (number := _NUMBER.match(document.texts[n].lstrip())))
    yield from (
        _Finding(span[0], _Rule.TARGET, target)
        for _, inline, span in _inlines(document.nodes)
        for node in inline.walk()
        if node.type in {"link", "image"} and isinstance(href := node.attrs.get("href" if node.type == "link" else "src"), str)
        if (target := _parser().normalizeLinkText(href).partition("#")[0]) and ":" not in target and not (document.path.parent / target).exists()
    )
    yield from (_Finding(n, _Rule.CELLS) for table, _ in _mapped(document.nodes, "table") for n in _excess(document, table))
    yield from (_Finding(n, _Rule.ITEM_WIDTH) for block, _, (n, _) in _inlines(document.nodes) if _starts_item(block) and width(document.texts[n]) > _COLUMNS)
    yield from (_Finding(span[0], _Rule.TABLE_WIDTH) for _, span in _mapped(document.nodes, "table") if any(width(text) > _COLUMNS for text in document.texts[slice(*span)]))
    for block, inline, (n, _) in _inlines(document.nodes):
        leader = _leader(document, inline) if block.type == "paragraph" else None
        yield from _worded(n, inline.content[leader.end() if leader else 0 :], _prose(document.pieces[inline]), entry=block.type in {"th", "td"} or _starts_item(block))


# --- [SOURCE]


def _comment(grammar: _Grammar, text: str) -> _Comment:
    indent = text[: _indent(text)]
    match _LINE_COMMENT.fullmatch(text.strip()):
        case None:
            return _Comment(text)
        case found if found["label"]:
            label, full = _label(found["label"]), found["fill"] is not None and (grammar.nested or not indent)
            head = f"{indent}{found['marker']} --- {label}"
            return _Divider(f"{head} -".ljust(_DIVIDER_WIDTH, "-") if full else head, label, full)
        case found if len(found["marker"]) > len(grammar.marker) or _DIRECTIVE.match(found["body"]):
            return _Comment(f"{indent}{found['marker']} {found['body']}")
        case found:
            return _Prose(f"{indent}{found['marker']} {_EMOJI.sub('', found['body'])}", found["body"])


def _lexed(grammar: _Grammar, texts: tuple[str, ...]) -> tuple[_Code, ...]:
    tokens = tuple(pygments.lexers.get_lexer_by_name(grammar.lexer).get_tokens_unprocessed(grammar.mask("".join(f"{text}\n" for text in texts))))
    starts = tuple(offset for offset, _, _ in tokens)
    brackets = tuple((offset, char) for offset, kind, value in tokens if kind in token.Punctuation for char in value if char in "()[]{}")
    stacks = tuple(accumulate((char for _, char in brackets), lambda stack, char: stack + char if char in "([{" else stack[:-1], initial=""))
    offsets = tuple(offset for offset, _ in brackets)

    def coded(origin: int, start: int, text: str) -> _Code:
        if not text.strip():
            return _Code(text, origin, stacks[bisect_left(offsets, start)])
        opening = start + _indent(text)
        first = bisect_right(starts, opening) - 1
        last = tokens[bisect_right(starts, start + len(text.rstrip()) - 1) - 1][1]
        commented = starts[first] == opening and (tokens[first][1] in token.Comment.Single or tokens[first][1] in token.Comment.Hashbang)
        return _Code(text, origin, stacks[bisect_left(offsets, start)], last, _comment(grammar, text) if commented else None)

    lines = tuple(map(coded, count(), accumulate((len(text) + 1 for text in texts), initial=0), texts))
    return _sectioned(lines) if grammar.nested else lines


def _sectioned(lines: tuple[_Code, ...]) -> tuple[_Code, ...]:
    def scope(section: tuple[int, ...], line: _Code) -> tuple[int, ...]:
        match line.comment, _indent(line.text):
            case _ if not line.text.strip():
                return section
            case _Divider(full=True), indent if indent <= min(section, default=indent):
                return (indent,)
            case _, indent if indent < min(section, default=indent):
                return ()
            case _:
                return section

    def demoted(line: _Code, section: tuple[int, ...]) -> _Code:
        match line.comment, _indent(line.text):
            case _Divider(text=text, label=label, full=True), indent if indent > min(section, default=indent):
                return replace(line, comment=_Divider(text.rstrip("-").rstrip(), label, full=False))
            case _:
                return line

    return tuple(map(demoted, lines, accumulate(lines, scope, initial=()), strict=False))


def _beside(pattern: re.Pattern[str], document: _Source, above: int, below: int, *, divider_below: bool, kind: tuple[str, ...] | None = None) -> bool:
    divider, neighbor = (below, above) if divider_below else (above, below)
    return isinstance(document.lines[divider].comment, _Divider) and (kind is None or kind == document.lines[neighbor].last) and pattern.search(document.texts[neighbor].rstrip()) is not None


def _bracketed(brackets: str, listed: str, document: _Source, above: int, below: int) -> bool:
    opened = document.lines[below].brackets
    return bool(inner := opened[-1:]) and (inner in brackets or (inner in listed and any(document.lines[n].brackets == opened and document.texts[n].rstrip().endswith(",") for n in (above, below))))


def _block_opening(document: _Source, above: int, below: int) -> bool:
    header = next((n for n in range(above, -1, -1) if document.texts[n].strip() and not document.lines[n].brackets), above)
    return (
        isinstance(document.lines[below].comment, _Divider)
        and document.texts[above].rstrip().endswith(":")
        and not re.match(r"(?:async\s+)?def\b", document.texts[header].lstrip())
        and _indent(document.texts[below]) > _indent(document.texts[header])
    )


def _top_level(document: _Source, above: int, below: int) -> bool:
    statement = lambda n: bool(document.texts[n][:1].strip()) and not document.lines[n].brackets and document.lines[n].comment is None
    neighbors = (next(filter(statement, range(above, -1, -1)), None), next(filter(statement, range(below, len(document.lines))), None))
    return (
        below - above == 3
        and any(isinstance(document.lines[n].comment, _Divider) and not _indent(document.texts[n]) for n in (above, below))
        and not all(document.lines[n].comment is not None for n in (above, below))
        and any(n is not None and re.match(r"@|(?:async\s+)?def\b|class\b", document.texts[n]) for n in neighbors)
    )


def _chomped(document: _Source, above: int, below: int) -> bool:
    nonblank = [n for n in range(above, -1, -1) if document.texts[n].strip()]
    header = next((n for n, least in zip(nonblank[1:], accumulate((_indent(document.texts[n]) for n in nonblank), min)) if _indent(document.texts[n]) < least), below)
    return document.lines[header].last == token.Punctuation.Indicator and document.texts[header].rstrip().endswith("+")


# --- [SOURCE_FIXES]


def _comments(document: _Source) -> Iterator[_Edit]:
    for n, (comment, below) in enumerate(pairwise((*(line.comment for line in document.lines), None))):
        match comment:
            case _Prose(text=text) if not isinstance(below, _Prose):
                yield _Edit(n, n + 1, (_TERMINAL.sub("", text),))
            case _Comment(text=text):
                yield _Edit(n, n + 1, (text,))


def _empty_sections(document: _Source) -> Iterator[_Edit]:
    texts = document.texts
    content = section = divider = nonblank = len(texts)
    deleted = set[int]()
    for n in (n for n in reversed(range(len(texts))) if texts[n].strip()):
        match document.lines[n].comment:
            case _Divider(full=full):
                if content >= (section if full else divider):
                    deleted.update(range(n, nonblank))
                section = n if full else section
                divider = nonblank = n
            case _:
                content = nonblank = n
    trailing = takewhile(lambda n: n in deleted or not texts[n].strip(), reversed(range(len(texts)))) if deleted else ()
    return (_Edit(n, n + 1, ()) for n in deleted.union(trailing))


def _lone_subsections(document: _Source) -> Iterator[_Edit]:
    indents = [_indent(text) if text.strip() else -1 for text in document.texts]
    sections = accumulate((n if divider.full else -1 for n, divider in document.dividers), max)
    subsections = [(section, indents[n], n) for (n, divider), section in zip(document.dividers, sections) if not divider.full and section >= 0]
    counts = Counter((section, indent) for section, indent, _ in subsections)
    return (_Edit(n, n + 1 + (document.texts[n + 1 : n + 2] == ("",)), ()) for section, indent, n in subsections if counts[section, indent] == 1 and indent not in indents[section + 1 : n])


def _divider_spacing(document: _Source) -> Iterator[_Edit]:
    nonblank = [n for n, text in enumerate(document.texts) if text.strip()]
    dividers = {n for n, _ in document.dividers}
    first = min(dividers, default=len(document.texts))
    preamble = all(document.lines[n].comment is not None for n in nonblank if n < first)
    return (
        _Edit(above + 1, below, ("",) * ((below != first or not preamble) and not any(tight(document, above, below) for tight in document.grammar.tight)))
        for above, below in pairwise(nonblank)
        if (above in dividers or below in dividers) and not any(gap(document, above, below) for gap in document.grammar.gaps)
    )


# --- [SOURCE_FINDINGS]


def _source_findings(document: _Source) -> Iterator[_Finding]:
    sections = [(n, divider) for n, divider in document.dividers if divider.full]
    firsts = {divider.label: n for n, divider in reversed(sections)}
    yield from (_Finding(n, _Rule.REPEATED, divider.label) for n, divider in sections if firsts[divider.label] != n)
    yield from (_Finding(n, _Rule.ORPHAN, divider.label) for n, divider in takewhile(lambda pair: not pair[1].full, document.dividers))
    following = lambda n: next((text for text in document.texts[n + 1 :] if text.strip()), "")
    exempt = lambda index, n: index == 0 and document.grammar.statement is not None and document.grammar.statement.match(following(n)) is not None
    ranks = [(n, divider.label, -1 if exempt(index, n) else document.order[divider.label]) for index, (n, divider) in enumerate(sections) if divider.label in document.order]
    yield from (_Finding(n, _Rule.ORDER, label) for (n, label, rank), highest in zip(ranks, accumulate((rank for *_, rank in ranks), max, initial=-1)) if rank < highest)
    runs = (tuple(run) for prose, run in groupby(enumerate(document.lines), lambda pair: isinstance(pair[1].comment, _Prose)) if prose)
    for run in runs:
        bodies = [(n, line.comment.body) for n, line in run if isinstance(line.comment, _Prose)]
        if document.grammar.prose:
            joined = " ".join(body for _, body in bodies)
            yield from _worded(bodies[0][0], joined, _prose(_pieces(SyntaxTreeNode(_parser().parseInline(joined)).children[0])), entry=True)
        else:
            yield from (_Finding(n, _Rule.COMMENT, body) for n, body in bodies)


# --- [GRAMMARS] -------------------------------------------------------------------------

_CODE = partial(_Grammar, marker="//")
_ECMASCRIPT = (partial(_beside, re.compile(r"[{[(]$|^\s*(?:case\b.*|default\s*):$|\btype\b.*=$"), divider_below=True), partial(_beside, re.compile(r"^\s*\|"), divider_below=False))
_GRAMMARS: frozendict[str, _Grammar] = frozendict({
    ".py": _Grammar(
        "python",
        mask=partial(re.sub, r"(?m)^# /// [a-zA-Z0-9-]+$\s(?:^#(?:| .*)$\s)+^# ///$", lambda block: re.sub(r"[^\n]", " ", block[0])),
        gaps=(_block_opening, partial(_bracketed, "([{", ""), _top_level, partial(_beside, re.compile(r"^\s"), divider_below=True, kind=token.String.Doc)),
    ),
    ".sh": _Grammar("bash"),
    ".nix": _Grammar("nix", tight=(partial(_beside, re.compile(r"[{[(]$|^\s*let$"), divider_below=True),), nested=True),
    ".toml": _Grammar("toml", prose=True, gaps=(partial(_beside, re.compile(r"^\[.*\]$|\[$"), divider_below=True),)),
    **dict.fromkeys((".yml", ".yaml"), _Grammar("yaml", prose=True, gaps=(_chomped, partial(_beside, re.compile(r":$"), divider_below=True, kind=token.Punctuation)))),
    ".cs": _CODE(
        "csharp",
        mask=partial(re.sub, r'(?s)(\$*("{4,}))(?!")(.*?)\2(?!")', lambda raw: f"{raw[1]}{re.sub(r'[^\n]', ' ', raw[3])}{raw[2]}"),
        statement=re.compile(
            r"(?!\[|(?:global\s+)?using\b|namespace\b|extern\b|(?:(?:public|internal|private|protected|file|static|sealed|abstract|partial|readonly|unsafe|ref|new)\s+)*(?:class|record|struct|interface|enum|delegate)\b)\S"
        ),
    ),
    **dict.fromkeys((".ts", ".mts", ".cts"), _CODE("typescript", gaps=_ECMASCRIPT)),
    ".tsx": _CODE("tsx", gaps=_ECMASCRIPT),
    ".js": _CODE("javascript", gaps=_ECMASCRIPT),
    ".jsx": _CODE("jsx", gaps=_ECMASCRIPT),
    ".java": _CODE("java"),
    ".swift": _CODE("swift", gaps=(partial(_beside, re.compile(r"\{$"), divider_below=True),)),
    ".sql": _Grammar("tsql", marker="--"),
    ".lua": _Grammar("lua", marker="--", gaps=(partial(_beside, re.compile(r"\bfunction\b.*\)$|\b(?:then|do|else|repeat)$|[{[(]$"), divider_below=True),)),
    ".rs": _CODE("rust", gaps=(partial(_beside, re.compile(r"^(?!\s*(?:pub(?:\([^)]*\))?\s+)?mod\b).*[{[(]$"), divider_below=True), partial(_bracketed, "([", "{"))),
})

# --- [COMPOSITION] ----------------------------------------------------------------------


def _lint(path: Path, order: frozendict[str, int], *, fix: bool) -> bytes:
    with path.open(encoding="utf-8") as file:
        texts = tuple(line.removesuffix("\n") for line in file)
    match path.suffix:
        case ".md":
            document = reduce(_applied, (_trimmed, _joined, _plained, _leaders, _headings, _colons, _tables, _spacing), _Markdown(path, tuple(map(_Line, texts, count()))))
            findings = _markdown_findings(document)
        case suffix:
            grammar = _GRAMMARS[suffix]
            document = reduce(_applied, (_comments, _empty_sections, _lone_subsections, _divider_spacing), _Source(path, grammar, order, _lexed(grammar, texts)))
            findings = _source_findings(document)
    if fix and document.edits:
        path.write_text("".join(f"{text}\n" for text in document.texts), encoding="utf-8")
    origins = (*(line.origin for line in document.lines), len(texts))
    located = (finding if fix else replace(finding, line=origins[finding.line]) for finding in findings)
    return msgspec.msgpack.encode(_Report(tuple(sorted(located, key=lambda finding: finding.line)), document.edits))


def _git(folder: Path, /, *arguments: str | Path) -> str:
    return subprocess.run(("git", "-C", folder, *arguments), check=False, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout


def _members(path: Path, /) -> dict[Path, frozendict[str, int]]:
    folder = path if path.is_dir() else path.parent
    match _git(folder, "rev-parse", "--show-toplevel").strip():
        case "":
            return dict.fromkeys(path.rglob("*") if path.is_dir() else (path,), frozendict())
        case top:
            names = _git(folder, "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--deduplicate", "--", path.resolve(), ":(exclude,attr:linguist-generated=true)").split("\0")
            return dict.fromkeys((folder / name for name in names if name), _section_order(Path(top)))


async def prose(*paths: ExistingPath, fix: bool = False) -> int:
    """Report findings of Markdown and source comments, or write their fixes and report the rest.

    Args:
        paths: Files and folders, else the working folder.
        fix: Write each fixable finding's fix.

    Returns:
        1 when a finding remains, else 0.
    """
    orders = {path: order for target in paths or (Path(),) for path, order in _members(target).items()}
    files = sorted(path for path in orders if (path.suffix == ".md" or path.suffix in _GRAMMARS) and path.is_file() and not path.is_symlink())
    encoded = await anyio.amap(lambda path: anyio.to_process.run_sync(partial(_lint, fix=fix), path, orders[path]), files)
    reports = tuple(zip(files, map(msgspec.msgpack.Decoder(_Report).decode, encoded)))
    found = [f"{path}:{finding.line + 1}: {finding.rule.format(subject=finding.subject, limit=_COLUMNS)}\n" for path, report in reports for finding in report.findings]
    fixable = [] if fix else [f"{path}: fixable {report.edits}\n" for path, report in reports if report.edits]
    edited = sum(report.edits for _, report in reports)
    sys.stdout.writelines((*fixable, *found, f"findings: {len(found)}, {'fixed' if fix else 'fixable'}: {edited}\n"))
    return int(bool(found or (edited and not fix)))


if __name__ == "__main__":
    cyclopts.run(prose)
