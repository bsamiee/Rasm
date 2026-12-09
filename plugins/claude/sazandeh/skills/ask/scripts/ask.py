#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["msgspec", "psutil", "pygments", "pyromark", "pyyaml", "regex", "unidiff", "wcwidth"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Build AskUserQuestion inputs from a YAML or JSON spec."""

from enum import StrEnum
from functools import cache, partial, reduce
import os
from pathlib import Path
import sys
from typing import Annotated, Self
lazy import argparse
lazy from bisect import bisect_left
lazy from collections import Counter
lazy from collections.abc import Callable, Iterable, Iterator, Sequence
lazy import difflib
lazy from itertools import accumulate, batched, groupby, pairwise, starmap
lazy import math
lazy import re
lazy import shlex
lazy import subprocess

import msgspec
lazy import psutil
lazy from pygments.lexers import find_lexer_class_for_filename
lazy from pygments.lexers.markup import MarkdownLexer
lazy import pyromark
lazy import regex
lazy import unidiff
lazy import wcwidth
lazy import yaml
lazy from yaml.cyaml import CBaseLoader

# --- [TYPES] ----------------------------------------------------------------------------


class _Change(StrEnum):
    ADDED = "A"
    MODIFIED = "M"
    DELETED = "D"


type _Row = tuple[str, str]
type _Verdict = tuple[str, _Row, _Row]
type _Block = str | _Rows | _Cut
type _Ask = _Decide | _Select | _Consent | _Review | _Changes
type _Built = tuple[tuple[_Asked, ...], str, frozendict[str, str] | None, tuple[str, ...]]
type _Fault = tuple[tuple[str | int, ...], str]
type _Single = Annotated[frozendict[str, str], msgspec.Meta(min_length=1, max_length=1)]
type _Lines = Annotated[frozendict[str, str], msgspec.Meta(min_length=2)]
type _NonEmptyFacts = Annotated[frozendict[str, str], msgspec.Meta(min_length=1)]

# --- [CONSTANTS] ------------------------------------------------------------------------

_HEADER_CHARACTERS = 12
_LABEL_CELLS = 30 - len("\N{HEAVY RIGHT-POINTING ANGLE QUOTATION MARK ORNAMENT} 1. ")
_PREVIEW_UNITS = 2000
_OPTIONS = 4
_NEXT = "More options"
_PICK = "Let me pick"
_DIFF = ("diff", "--no-color", "--no-ext-diff")
_EMOJI_PATTERN = r"\p{Emoji_Presentation}|\ufe0f"
_HIDDEN_PATTERN = r"[[\p{Cc}\p{Cf}\p{Default_Ignorable_Code_Point}\p{Zl}\p{Zp}\u2800]--[\n\t\u200c-\u200f\u061c\ufe00-\ufe0e\u180b-\u180f]]"
_COPY: frozendict[_Change, _Verdict] = frozendict({
    _Change.ADDED: ("Save new {noun} {path}?", ("Save", "Writes the file"), ("Skip", "Writes nothing")),
    _Change.MODIFIED: ("Apply this edit to {noun} {path}?", ("Apply edit", "Writes the change"), ("Leave as is", "Changes nothing")),
    _Change.DELETED: ("Delete {noun} {path}?", ("Delete", "Deletes the file"), ("Keep", "Keeps the file")),
})
_TREE: frozendict[_Change, _Verdict] = frozendict({
    _Change.ADDED: ("Keep new {noun} {path}?", ("Keep", "Keeps the new file"), ("Undo", "Deletes the file")),
    _Change.MODIFIED: ("Keep this edit to {noun} {path}?", ("Keep", "Keeps the edit"), ("Undo", "Restores the file as of the base")),
    _Change.DELETED: ("Keep {noun} {path} deleted?", ("Delete", "Leaves the file deleted"), ("Restore", "Restores the file")),
})
_HISTORY: frozendict[_Change, _Verdict] = frozendict({
    _Change.ADDED: ("Keep new {noun} {path} from {range}?", ("Keep", "Leaves the commits as they are"), ("Revert", "Stages the file's removal for a commit")),
    _Change.MODIFIED: ("Keep the edit to {noun} {path} from {range}?", ("Keep", "Leaves the commits as they are"), ("Revert", "Stages the file as of the base for a commit")),
    _Change.DELETED: ("Keep the deletion of {noun} {path} from {range}?", ("Keep", "Leaves the commits as they are"), ("Revert", "Stages the file's return for a commit")),
})
_REVIEW: frozendict[str, frozendict[str, str]] = frozendict({
    "diff": frozendict({"Apply edit": "Writes the change", "Leave as is": "Changes nothing"}),
    "git": frozendict({"Keep": "Leaves the commits as they are", "Revert": "Stages the reverse of the range for a commit"}),
    "file": frozendict({"Save": "Writes the file", "Skip": "Writes nothing"}),
    "": frozendict({"Accept": "Uses the content as shown", "Reject": "Drops the content"}),
})

# --- [MODELS] ---------------------------------------------------------------------------

# --- [SPECS]


class _Show(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    text: str | None = None
    fields: _NonEmptyFacts | None = None
    records: Annotated[tuple[_NonEmptyFacts, ...], msgspec.Meta(min_length=1)] | None = None
    diff: tuple[str, str, str] | None = None
    git: tuple[Path, str, tuple[str, ...]] | None = None
    file: Path | None = None
    steps: Annotated[tuple[str, ...], msgspec.Meta(min_length=2)] | None = None


class _Decide(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    decide: str
    header: str
    recommended: str | None
    options: Annotated[frozendict[str, tuple[str, frozendict[str, str], _Show | None]], msgspec.Meta(min_length=2)]
    when: _Single | None = None
    show: _Show | None = None

    def __post_init__(self) -> None:
        if len({frozenset(facts) for _, facts, _ in self.options.values()}) > 1:
            raise ValueError(f"facts_keys, {', '.join(f'{name} {_quoted(" ".join(facts))}' for name, (_, facts, _) in self.options.items())}")


class _Select(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    select: str
    header: str
    options: _Lines
    when: _Single | None = None


class _Consent(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    consent: str
    header: str
    recommended: str
    action: _Single
    safe: _Single = frozendict({"Not yet": "Leaves everything as it is"})
    facts: frozendict[str, str] = frozendict()
    when: _Single | None = None
    show: _Show | None = None


class _Review(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    review: str
    header: str
    show: _Show
    actions: _Lines | None = None
    recommended: str | None = None
    when: _Single | None = None


class _Changes(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    changes: Path
    paths: tuple[str, ...] = ()
    range: str | None = None
    into: Path | None = None
    noun: str = "file"
    keys: tuple[str, ...] = ()
    group: bool = False

    def __post_init__(self) -> None:
        if self.into is not None and self.range is not None:
            raise ValueError("into_range")


_FORMS: frozendict[str, type[_Ask]] = frozendict({"decide": _Decide, "select": _Select, "consent": _Consent, "review": _Review, "changes": _Changes})


# --- [CARDS]


class _Rows(msgspec.Struct, frozen=True):
    sections: tuple[tuple[str, tuple[_Row, ...]], ...]
    noun: str = ""

    @property
    def size(self) -> int:
        return (len(self.sections) if self.sections[0][0] else len(self.sections[0][1])) if self.noun else 0


class _Cut(msgspec.Struct, frozen=True, kw_only=True):
    pieces: tuple[str, ...]
    noun: str
    source: _Row | None = None
    fence: str | None = None
    head: tuple[str, ...] = ()

    @property
    def size(self) -> int:
        return len(self.pieces)


class _Offer(msgspec.Struct, frozen=True):
    name: str
    does: str
    facts: tuple[_Row, ...] = ()
    show: tuple[_Block, ...] = ()
    recommended: bool = False
    runs: str = ""

    @property
    def label(self) -> str:
        return f"{self.name}{' (Recommended)' * self.recommended}"

    @property
    def blocks(self) -> tuple[_Block, ...]:
        return (f"**{_escaped(self.name)}** · {_escaped(self.does)}", *self.show, *((_Rows((("", self.facts),)),) if self.facts else ()))


class _Asked(msgspec.Struct, frozen=True, kw_only=True):
    question: str
    header: str
    offers: tuple[_Offer, ...]
    shared: tuple[_Block, ...] = ()
    multiple: bool = False
    after: tuple[str, str] | None = None


class _Document(msgspec.Struct, frozen=True, kw_only=True):
    path: Path
    body: _Cut
    leaves: tuple[_Row, ...] = ()
    paths: frozenset[str] = frozenset()
    names: frozenset[str] = frozenset()

    def rows(self, keys: tuple[str, ...], /) -> tuple[_Row, ...]:
        return tuple(leaf for key in keys for leaf in self.leaves if f"{leaf[0]}.".startswith(f"{key}.")) if keys else self.leaves


class _Box(msgspec.Struct, frozen=True, gc=False):
    previews: bool
    webview: bool
    columns: int = sys.maxsize
    lines: int = sys.maxsize
    entrypoint: str = ""

    @property
    def width(self) -> int:
        return max(1, self.columns - 38)

    def fits(self, *lines: str) -> bool:
        return all(wcwidth.width(line) <= self.width for line in lines)

    def hidden(self, question: str, tallest: int, /, *, multi: bool) -> tuple[int, str]:
        cols = self.columns - 2 if "\n" in question or wcwidth.width(question) > 80 else self.columns
        hint = f"Enter to select · ↑/↓ to navigate · n to add notes{' · Tab to switch questions' * multi} · Esc to cancel"
        room = max(2, self.lines - 14 - sum(_height(line, cols) for line in question.split("\n")) - _height(hint, self.columns) - _height("press n to add notes", max(8, self.columns - 41)))
        return (tallest - room + 1, f"hidden {tallest - room + 1} of {tallest} lines, rows {room}") if tallest > room else (0, "")

    @classmethod
    def of(cls, *, plain: bool) -> Self:
        host = os.environ.get("CLAUDE_CODE_ENTRYPOINT") or "cli"
        if plain or host != "cli":
            return cls(previews=not plain and host == "claude-vscode", webview=not plain and host == "claude-vscode", entrypoint=host)
        try:
            with Path(next(p for proc in psutil.Process().parents() if (p := proc.as_dict(("terminal",))["terminal"]))).open("rb", buffering=0) as tty:
                return cls(previews=True, webview=False, columns=(sz := os.get_terminal_size(tty.fileno()))[0], lines=sz[1], entrypoint=host)
        except StopIteration, OSError, psutil.Error:
            return cls(previews=True, webview=False, entrypoint=host)


# --- [ERRORS] ---------------------------------------------------------------------------


class _RefusedError(Exception):
    def __init__(self, kind: str = "", /, *, faults: tuple[_Fault, ...] = (), **facts: object) -> None:
        self.faults: tuple[_Fault, ...] = faults or (((), ", ".join((kind, *(f"{k} {_quoted(v)}" for k, v in facts.items())))),)
        super().__init__(self.faults[0][1])


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TEXT]


@cache
def _md_options(*, document: bool = False) -> pyromark.Options:
    base = pyromark.Options.ENABLE_TABLES | pyromark.Options.ENABLE_STRIKETHROUGH
    return base | pyromark.Options.ENABLE_YAML_STYLE_METADATA_BLOCKS | pyromark.Options.ENABLE_WIKILINKS if document else base


def _clean(text: str, /) -> str:
    return regex.sub(_HIDDEN_PATTERN, "", wcwidth.strip_sequences(text.replace("\r\n", "\n")), flags=regex.V1)


def _units(text: str, /) -> int:
    return len(text.encode("utf-16-le")) // 2


def _flat(text: str, /, *, squash: bool = False) -> str:
    if not (source := _clean(text).expandtabs() if squash else text):
        return ""
    parts, links = list[str](), list[tuple[str, int]]()
    for event in pyromark.events(f"\x01{source.replace('\n', ' ')}", options=_md_options()):
        match event:
            case {"Start": {"Link": {"dest_url": str(href)}}}:
                links.append((href, len(parts)))
            case {"End": "Link"} if links:
                href, start = links.pop()
                parts.append(f" ({href})" if "".join(parts[start:]) != href else "")
            case {"Text": str(s)} | {"Code": str(s)} | {"InlineHtml": str(s)} | {"Html": str(s)}:
                parts.append(s)
            case "SoftBreak" | "HardBreak":
                parts.append(" ")
    return " ".join(s.split()) if squash and (s := "".join(parts).removeprefix("\x01")) else "".join(parts).removeprefix("\x01")


def _quoted(value: object, /) -> str:
    return msgspec.json.encode(value, enc_hook=str).decode()


def _escaped(text: str, /) -> str:
    return re.sub(r"([\\`*_\[\]~<>|#])", r"\\\1", text)


def _spanned(text: str, /) -> str:
    return f"{(r := '`' * (max(map(len, re.findall(r'`+', text)), default=0) + 1))}{(p := ' ' * (text.startswith('`') or text.endswith('`')))}{text}{p}{r}"


def _fenced(info: str, lines: Iterable[str], /) -> str:
    held = "\n".join(lines)
    return f"{(f := '`' * max(3, max(map(len, re.findall(r'`+', held)), default=0) + 1))}{info}\n{held}\n{f}"


def _fences(markdown: str, /) -> dict[int, str | None]:
    raw, result = markdown.encode("utf-8"), dict[int, str | None]()
    for event, rng in pyromark.events_with_range(markdown, options=_md_options()):
        match event:
            case {"Start": {"CodeBlock": {"Fenced": str(info)}}}:
                s, e = raw.count(b"\n", 0, rng["start"]), raw.count(b"\n", 0, rng["end"] - int(raw[rng["start"] : rng["end"]].endswith(b"\n"))) + 1
                result |= dict.fromkeys(range(s, e), info.strip()) | {s: None, e - 1: None}
    return result


def _height(line: str, width: int, /) -> int:
    rows, used = 1, 0
    for index, word in enumerate(line.split(" ")):
        if index:
            rows, used = (rows + 1, 1) if used >= width else (rows, used + 1)
        if (size := wcwidth.width(word)) <= width:
            rows, used = (rows + 1, size) if used + size > width and used and size else (rows, used + size)
            continue
        rows, used = (rows + 1, 0) if (size - 1) // width < 1 + (size - (width - used) - 1) // width else (rows, used)
        for cells in map(wcwidth.width, word):
            rows, used = (rows + 1, cells) if used + cells > width else (rows, used + cells)
    return rows


def _extent(markdown: str, width: int, /) -> tuple[int, int]:
    fences = _fences(markdown)
    lines = [(fences.get(n), line if n in fences else _flat(line)) for n, line in enumerate(markdown.split("\n")) if fences.get(n, "") is not None]
    shown = lines[: next((end for end in range(len(lines), 0, -1) if lines[end - 1][1].strip()), 0)]
    return sum(_height(line, width) for _, line in shown), max((wcwidth.width(line) for info, line in shown if info in {"", "text"} or (info is None and line.startswith("|"))), default=0)


# --- [PARSING]


def _yaml(node: str | yaml.Node | None, /) -> object:
    match yaml.compose(node, Loader=CBaseLoader) if isinstance(node, str) else node:
        case yaml.ScalarNode(value=value):
            return value
        case yaml.SequenceNode(value=items):
            return [_yaml(item) for item in items]
        case yaml.MappingNode(value=pairs):
            mapping: dict[str, object] = {}
            for key_node, value_node in pairs:
                if not isinstance(key := _yaml(key_node), str):
                    raise yaml.YAMLError(f"unhashable key {key!r}")
                if key in mapping:
                    raise yaml.YAMLError(f"duplicate key {key!r}")
                mapping[key] = _yaml(value_node)
            return mapping
        case _:
            return None


def _line(text: object, /, *, limit: int = 0, label: bool = False, fact: bool = False) -> str:
    if not isinstance(text, str):
        raise TypeError(f"Expected `str`, got `{type(text).__name__}`")
    if regex.search(_EMOJI_PATTERN, text) is not None:
        raise ValueError(f"emoji, line {_quoted(text)}")
    if not (cleaned := _flat(text, squash=True)):
        raise ValueError("string_too_short, min_length 1")
    if limit and len(cleaned) > limit:
        raise ValueError(f"string_too_long, max_length {limit}")
    if fact and "=" in cleaned:
        raise ValueError(f"string_pattern_mismatch, pattern {_quoted(r'^[^=]+$')}")
    if label and (", " in cleaned or cleaned.casefold() in {_NEXT.casefold(), _PICK.casefold(), "other"}):
        raise ValueError(f"label_{'comma' if ', ' in cleaned else 'reserved'}, label {_quoted(cleaned)}")
    if label and (cells := wcwidth.width(cleaned)) > _LABEL_CELLS:
        raise ValueError(f"label_cells, cells {cells}, limit {_LABEL_CELLS}")
    return cleaned


def _clean_map(key_fn: Callable[[object], str], val_fn: Callable[[object], object], raw: object, /) -> object:
    if not isinstance(raw, dict):
        return raw
    if len(cleaned := {key_fn(key): val_fn(val) for key, val in raw.items()}) < len(raw):
        raise ValueError("key_repeated")
    return cleaned


def _path(raw: object, /, *, directory: bool = False) -> Path:
    if not isinstance(raw, str):
        raise TypeError(f"Expected `str`, got `{type(raw).__name__}`")
    path = Path(raw)
    if not (path.is_dir() if directory else path.is_file()):
        raise ValueError(f"path_not_{'directory' if directory else 'file'}, path {_quoted(raw)}")
    return path


def _norm_show(raw: object, /) -> object:
    if raw is None or raw == "null" or not isinstance(raw, dict) or len(raw) != 1 or next(iter(raw.values())) is None:
        if isinstance(raw, dict) and raw.keys() <= set(_Show.__struct_fields__):
            raise ValueError(f"show_form, expected {_quoted(' '.join(_Show.__struct_fields__))}")
        return None if raw is None or raw == "null" else raw
    k, v = next(iter(raw.items()))
    if k == "diff" and isinstance(v, dict):
        if v.keys() != {"path", "before", "after"} or not isinstance(v["path"], str) or not (s := v["path"].strip()):
            raise ValueError("diff_form" if v.keys() != {"path", "before", "after"} else "string_too_short, min_length 1")
        return {k: (s, v["before"], v["after"])}
    if k == "git" and isinstance(v, dict):
        if (v.keys() - {"range", "repo", "paths"}) or "range" not in v:
            raise ValueError("git_form")
        return {k: (_path(v["repo"], directory=True) if "repo" in v else Path(), v["range"], v.get("paths", ()))}
    ops: dict[str, Callable[[object], object]] = {
        "fields": (f := partial(_clean_map, partial(_line, fact=True), _line)),
        "records": lambda rs: [f(r) for r in rs] if isinstance(rs, list) else rs,
        "steps": lambda ss: [_line(s) for s in ss] if isinstance(ss, list) else ss,
        "file": _path,
    }
    return {k: ops[k](v)} if k in ops else raw


def _parse_spec(raw: object, /) -> tuple[_Ask, ...]:
    if not isinstance(raw, list) or not raw:
        raise _RefusedError("list_type") if not isinstance(raw, list) else _RefusedError("too_short", min_length=1)
    head, label, fact_k = partial(_line, limit=_HEADER_CHARACTERS), partial(_line, label=True), partial(_line, fact=True)
    facts, lines = partial(_clean_map, fact_k, _line), partial(_clean_map, label, _line)

    def _detail(v: object, /) -> object:
        if isinstance(v, str):
            return _line(v), frozendict(), None
        if isinstance(v, dict) and ((v.keys() - {"does", "facts", "show"}) or "does" not in v):
            raise ValueError("detail_form")
        return (_line(v["does"]), facts(v["facts"]) if "facts" in v else frozendict(), _norm_show(v["show"]) if "show" in v else None) if isinstance(v, dict) else v

    common: dict[str, Callable[[object], object]] = (
        dict.fromkeys(("decide", "select", "consent", "review", "noun"), _line)
        | dict.fromkeys(("action", "safe", "actions"), lines)
        | dict.fromkeys(("changes", "into"), partial(_path, directory=True))
        | {"header": head, "when": partial(_clean_map, head, _line), "recommended": label, "show": _norm_show, "facts": facts}
    )
    asks, faults = list[_Ask](), list[_Fault]()
    for index, item in enumerate(raw):
        if not isinstance(item, dict) or (key := next((k for k in _FORMS if k in item), None)) is None:
            faults.append(((index,), f"ask_form, expected {_quoted(' '.join(_FORMS))}"))
            continue
        model = _FORMS[key]
        nullable = {"when", "show", "actions", "range", "into"} | (set() if model is _Consent else {"recommended"})
        rules = common | {"options": partial(_clean_map, label, _detail) if model is _Decide else lines}
        try:
            prepared = {k: None if k in nullable and (v is None or v == "null") else (rules[k](v) if k in rules and k in model.__struct_fields__ else v) for k, v in item.items()}
            asks.append(msgspec.convert(prepared, type=model, strict=False, builtin_types=(Path,)))
        except (TypeError, ValueError, msgspec.ValidationError) as error:
            faults.append(((index,), str(error)))
    if faults:
        raise _RefusedError(faults=tuple(faults))
    return tuple(asks)


# --- [CONTENT]


def _git(repo: Path, /, *arguments: str) -> str:
    try:
        return subprocess.run(("git", "-C", repo, *arguments), capture_output=True, check=True).stdout.decode(errors="surrogateescape")
    except subprocess.CalledProcessError as error:
        raise _RefusedError("git", command=shlex.join(("git", *arguments)), cause=error.stderr.decode(errors="replace").strip()) from None


def _ends(repo: Path, revision: str | None, /) -> tuple[str, ...]:
    if revision is None:
        try:
            return (_git(repo, "rev-parse", "--verify", "@{upstream}").strip(),)
        except _RefusedError:
            return (_git(repo, "rev-parse", "--verify", "HEAD").strip(),)
    match sorted(_git(repo, "rev-parse", "--revs-only", "--end-of-options", revision).split(), key=lambda line: line.startswith("^")):
        case [tip, base] if base.startswith("^"):
            return base[1:], tip
        case [tip] if not tip.startswith("^"):
            return next(iter(_git(repo, "rev-parse", "--revs-only", f"{tip}^").split()), None) or _git(repo, "hash-object", "-t", "tree", os.devnull).strip(), tip
        case ends:
            raise _RefusedError("range", range=revision, revisions=len(ends))


def _paired(old: str, new: str, box: _Box, /, *, markdown: bool) -> tuple[tuple[bool, str], ...]:
    before, after = re.findall(r"\s+|\S+", old), re.findall(r"\s+|\S+", new)
    spans = [(tag == "equal", "".join(before[s:e]), "".join(after[f:last])) for tag, s, e, f, last in difflib.SequenceMatcher(None, before, after, autojunk=False).get_opcodes()]
    if box.fits(f"-{old}", f"+{new}") or sum(max(len(g), len(c)) for same, g, c in spans if not same) > 0.4 * max(len(old), len(new)):
        return (True, f"-{old}"), (True, f"+{new}")
    if markdown:
        s = "".join(
            _escaped(g) if eq else f"{' ' * (e := c or g)[:1].isspace()}{' '.join(f'{m}{_escaped(t.strip())}{m}' for m, t in (('~~', g), ('**', c)) if t.strip())}{' ' * e[-1:].isspace()}"
            for eq, g, c in spans
        )
        return ((False, f"◆ {s}"),)
    line = ""
    for w in range(4, -1, -1):
        line = "~" + "".join(
            "".join(f"{o}{t}{cl}" for o, t, cl in (("[-", g, "-]"), ("{+", c, "+}")) if t)
            if not eq
            else g
            if len(ks := g.split()) <= (h := w * (n > 0)) + (t := w * (n < len(spans) - 1)) + 2
            else f"{' ' * g[:1].isspace()}{' '.join((*ks[:h], '…', *ks[len(ks) - t :]))}{' ' * g[-1:].isspace()}"
            for n, (eq, g, c) in enumerate(spans)
        )
        if box.fits(line):
            break
    return ((True, line),)


def _lexer(path: str, /) -> str | None:
    return "text" if (x := find_lexer_class_for_filename(Path(path).name)) is None else None if issubclass(x, MarkdownLexer) else next(iter(x.aliases), "text")


def _patched(diff: str | Sequence[unidiff.PatchedFile], source: _Row | None, box: _Box, /) -> tuple[_Block, ...]:
    if not (files := [f for f in unidiff.PatchSet(_clean(diff)) if f] if isinstance(diff, str) else diff):
        raise _RefusedError("diff_empty")
    pieces: list[str] = []
    for file, n, hunk in ((f, i, h) for f in files for i, h in enumerate(f)):
        runs = [(k, [ln.value.rstrip("\n").expandtabs() for ln in ls]) for k, ls in groupby((ln for ln in hunk if ln.line_type in {" ", "-", "+"}), key=lambda ln: ln.line_type)]
        paired = {i for i, ((k, g), (k2, c)) in enumerate(pairwise(runs)) if (k, k2) == ("-", "+") and len(g) == len(c)}
        head, ctx = f"@@ -{hunk.source_start},{hunk.source_length} +{hunk.target_start},{hunk.target_length} @@", f" {t}" if (t := hunk.section_header.strip()) else ""
        md, top = _lexer(file.path) is None, head + (ctx if box.fits(head + ctx) else f"{wcwidth.clip(ctx, 0, max(0, box.width - wcwidth.width(head) - 1))}…")
        body = [(True, top)]
        for i, (k, vs) in ((i, r) for i, r in enumerate(runs) if i - 1 not in paired):
            body += (*_paired(o, nw, box, markdown=md) for o, nw in zip(vs, runs[i + 1][1], strict=True)) if i in paired else ((True, f"{k}{v}") for v in vs)
        drawn = "\n\n".join(_fenced("diff", (t for _, t in grp)) if inside else "\n".join(t for _, t in grp) for inside, grp in groupby(body, key=lambda x: x[0]))
        pieces.append(f"{f'▸ {_spanned(file.path)} · +{file.added} \N{MINUS SIGN}{file.removed}\n\n' if len(files) > 1 and n == 0 else ''}{drawn}")
    named = _spanned(files[0].path) if len(files) == 1 else f"{len(files)} files"
    return f"{named} · +{sum(f.added for f in files)} \N{MINUS SIGN}{sum(f.removed for f in files)}", _Cut(pieces=tuple(pieces), noun="hunks", source=source)


def _leaves(tree: object, prefix: str = "", /) -> Iterator[_Row]:
    for k, v in tree.items() if isinstance(tree, dict) else ():
        yield from (_leaves(v, f"{prefix}{k}.") if isinstance(v, dict) else ((f"{prefix}{k}", _flat(f"[{', '.join(map(str, v))}]" if isinstance(v, list) else str(v), squash=True)),))


def _decoded(path: Path, source: _Row, raw: bytes, /) -> _Document | None:
    if b"\0" in raw:
        return None
    try:
        text = _clean(raw.decode()).expandtabs()
    except UnicodeDecodeError:
        return None
    if (fence := _lexer(path.name)) is not None:
        return _Document(path=path, body=_Cut(pieces=tuple(text.strip("\n").splitlines()), noun="lines", source=source, fence=fence))
    raw_utf8, pieces, meta, paths, names, depth, in_meta = text.encode("utf-8"), list[str](), list[str](), set[str](), set[str](), 0, False
    for event, rng in pyromark.events_with_range(text, options=_md_options(document=True)):
        match event:
            case {"Start": {"MetadataBlock": _}} | {"End": {"MetadataBlock": _}}:
                in_meta = "Start" in event
            case {"Text": str(chunk)} if in_meta:
                meta.append(chunk)
            case {"Start": ({"Link": {"link_type": {"WikiLink": _}, "dest_url": str(dest)}} | {"Image": {"link_type": {"WikiLink": _}, "dest_url": str(dest)}})}:
                names.update((t,) if (t := dest.partition("#")[0].strip()) else ())
            case {"Start": {"Link": {"dest_url": str(dest)}}}:
                paths.update((os.path.normpath(path.parent / t),) if (t := dest.partition("#")[0]) and "://" not in t else ())
            case {"Start": _} | "Rule" if depth == 0:
                pieces.append(raw_utf8[rng["start"] : rng["end"]].decode("utf-8").strip("\n"))
        depth += ("Start" in event) - ("End" in event) if isinstance(event, dict) else 0
    leaves = tuple(_leaves(_yaml("".join(meta)))) if meta else ()
    return _Document(path=path, body=_Cut(pieces=tuple(pieces), noun="blocks", source=source), leaves=leaves, paths=frozenset(paths), names=frozenset(names))


def _shown(show: _Show | None, box: _Box, /) -> tuple[_Block, ...]:
    match show:
        case _Show(text=str(text)):
            source = _clean(text).expandtabs().strip("\n")
            if (hit := regex.search(_EMOJI_PATTERN, source)) is not None:
                raise _RefusedError("markdown_source", source=hit[0])
            for event in pyromark.events(source, options=_md_options()):
                match event:
                    case {"Start": "HtmlBlock"} | {"InlineHtml": _} | {"Start": {"Image": _}}:
                        raise _RefusedError("markdown_source", source={"HtmlBlock": "html_block", "InlineHtml": "html_inline"}.get(str(event.get("Start", "InlineHtml")), "image"))
                    case {"Start": {"CodeBlock": {"Fenced": str(info)}}} if info.strip().lower() == "mermaid":
                        raise _RefusedError("markdown_source", source="mermaid")
            return (source,)
        case _Show(fields=frozendict() as fields):
            return (_Rows((("", tuple(fields.items())),), "rows"),)
        case _Show(records=tuple(records)):
            keys = tuple(records[0])
            if len(records) > 1 and all(tuple(r) == keys for r in records):
                cells = (tuple(map(_escaped, keys)), *(tuple(map(_escaped, r.values())) for r in records))
                widths = tuple(max(3, *(wcwidth.width(row[i]) for row in cells)) for i in range(len(keys)))
                head, *body = (f"| {' | '.join(map(wcwidth.ljust, row, widths, strict=True))} |" for row in cells)
                if box.fits(head):
                    return (_Cut(pieces=tuple(body), noun="records", head=(head, f"| {' | '.join('-' * w for w in widths)} |")),)
            return (_Rows(tuple((next(iter(r.values())), tuple(r.items())[1:]) for r in records), "records"),)
        case _Show(steps=tuple(steps)):
            w = max(map(wcwidth.width, steps))
            boxes = [(f"┌{'─' * (n + 2)}┐", f"│ {s} │", f"└{'─' * (n + 2)}┘") for s in steps for n in (wcwidth.width(s),)]
            across = [g.join(row) for g, row in zip(("   ", "──▶", "   "), zip(*boxes, strict=True), strict=True)]
            stacked = [f"┌{'─' * (w + 2)}┐\n│ {wcwidth.ljust(s, w)} │\n└{'─' * (w + 2)}┘" for s in steps]
            return (_fenced("text", across if box.fits(across[1]) else (f"\n{' ' * (w // 2 + 2)}▼\n".join(stacked),)),)
        case _Show(diff=(path, before, after)):
            return _patched("\n".join(difflib.unified_diff(before.splitlines(), after.splitlines(), f"a/{path}", f"b/{path}", n=1, lineterm="")), None, box)
        case _Show(git=(repo, revision, paths)):
            cmd = shlex.join(("git", "diff", revision, *(("--", *paths) if paths else ())))
            return _patched(_git(repo, *_DIFF, "--unified=1", "--relative", "--end-of-options", *_ends(repo, revision), "--", *paths), (cmd, cmd), box)
        case _Show(file=Path() as path):
            raw, name = path.read_bytes(), _spanned(path.name)
            doc = _decoded(path, (str(path), str(path.resolve())), raw)
            return (f"{name} · binary, {len(raw)} bytes",) if doc is None else (f"{name} · {doc.body.size} {doc.body.noun}", *((_Rows((("", doc.leaves),)),) if doc.leaves else ()), doc.body)
        case _:
            return ()


# --- [CHANGES]


def _commands(ask: _Changes, ends: tuple[str, ...], change: _Change, path: str, /) -> tuple[str, str]:
    tree, base = ask.changes / path, ("git", "-C", str(ask.changes))
    mk = () if (d := (ask.into / path).parent if ask.into is not None else tree.parent).is_dir() else (shlex.join(("mkdir", "-p", "--", str(d))),)
    match ask.into, change:
        case Path() as into, _Change.ADDED:
            return " && ".join((*mk, shlex.join(("cp", "--", str(tree), str(into / path))))), ""
        case Path() as into, _Change.MODIFIED:
            return f"{shlex.join((*base, *_DIFF, '--relative', '--end-of-options', *ends, '--', path))} | {shlex.join(('git', '-C', str(into), 'apply'))}", ""
        case Path() as into, _Change.DELETED:
            return shlex.join(("rm", "--", str(into / path))), ""
        case None, _Change.ADDED:
            return "", f"{shlex.join((*base, 'rm', '-q', '--cached', '--ignore-unmatch', '--', path))} && {shlex.join(('rm', '-f', '--', str(tree)))}"
        case _:
            return "", " && ".join((*mk, f"{shlex.join((*base, 'show', f'{ends[0]}:./{path}'))} > {shlex.quote(str(tree))}", shlex.join((*base, "add", "--", path))))


def _together(ask: _Changes, ends: tuple[str, ...], header: str, members: tuple[_Document, ...], /) -> tuple[_Asked, _Asked]:
    files = f"{len(members)} new {f'{ask.noun} files' if ask.noun != 'file' else 'files'}"
    linked, (_, (approve, _), (decline, _)) = f"{files} linked by {members[0].path.as_posix()}", (_COPY if ask.into is not None else _TREE if ask.range is None else _HISTORY)[_Change.ADDED]
    commands = [_commands(ask, ends, _Change.ADDED, doc.path.as_posix()) for doc in members]
    approving, declining = (" && ".join(filter(None, runs)) for runs in zip(*commands, strict=True))
    offers = (
        _Offer(f"{approve} all", f"{approve}s all {len(members)} files", recommended=True, runs=approving),
        _Offer(_PICK, "Opens one checkbox per file"),
        _Offer(f"{decline} all", "Writes nothing" if ask.into is not None else f"Removes all {len(members)} files", runs=declining),
    )
    shared = (f"{files} · linked by {_spanned(members[0].path.as_posix())}", *(*(_Rows(((d.path.as_posix(), d.rows(ask.keys)),)), d.body) for d in members))
    picks = tuple(_Offer(d.path.as_posix(), " · ".join(v for _, v in d.rows(ask.keys)) or d.path.name, runs=a or dec) for d, (a, dec) in zip(members, commands, strict=True))
    asked = _Asked(question=f"{approve} {linked}?", header=header, offers=offers, shared=shared)
    return asked, _Asked(question=f"{approve if ask.into is not None else decline} which of the {linked}?", header="Pick", offers=picks, multiple=True, after=(asked.question, _PICK))


def _changed(ask: _Changes, box: _Box, /) -> _Built:
    ends, verdicts = _ends(ask.changes, ask.range), _COPY if ask.into is not None else _TREE if ask.range is None else _HISTORY
    status = _git(ask.changes, "diff", "--name-status", "-z", "--no-renames", "--relative", "--diff-filter=AMTD", "--end-of-options", *ends, "--", *ask.paths).split("\0")
    untracked = _git(ask.changes, "ls-files", "-z", "--others", "--exclude-standard", "--", *ask.paths).split("\0") if ask.range is None else ()
    listed = sorted({*((_Change(c.replace("T", "M")), p) for c, p in batched(status[:-1], 2, strict=True)), *((_Change.ADDED, p) for p in untracked if p)})
    revisions = [(ch, p, ends[0] if ch is _Change.DELETED else next(iter(ends[1:]), None)) for ch, p in listed]
    blobs, pos = dict[str, bytes](), 0
    if specs := [f"{rev}:./{p}" for _, p, rev in revisions if rev is not None]:
        try:
            data = "".join(f"{s}\0" for s in specs).encode("utf-8", "surrogateescape")
            out = subprocess.run(("git", "-C", ask.changes, "cat-file", "--batch", "-Z"), input=data, capture_output=True, check=True).stdout
        except subprocess.CalledProcessError as error:
            raise _RefusedError("git", command="git cat-file --batch -Z", cause=error.stderr.decode(errors="replace").strip()) from None
        for spec in specs:
            nul = out.index(b"\0", pos)
            match (hdr := out[pos:nul].decode(errors="replace")).rsplit(" ", 2):
                case [_, "blob", n]:
                    blobs[spec], pos = out[nul + 1 : nul + 1 + (size := int(n))], nul + 2 + size
                case _:
                    raise _RefusedError("git", command=shlex.join(("git", "show", spec)), cause=hdr)
    reads = [
        (ch, p, _decoded(Path(p), (p, str((ask.changes / p).resolve()) if rev is None else f"git show {rev[:9]}:{p}"), raw), len(raw))
        for ch, p, rev in revisions
        for raw in ((ask.changes / p).read_bytes() if rev is None else blobs[f"{rev}:./{p}"],)
    ]
    files = [(ch, doc) for ch, _, doc, _ in reads if doc is not None]
    added = [doc for ch, doc in files if ask.group and ch is _Change.ADDED]
    paths = {doc.path.as_posix(): n for n, doc in enumerate(added)}
    named = {
        (n, name): [o for o, _ in fnd if added[o].path.parent == d.path.parent] or [o for o, _ in fnd]
        for n, d in enumerate(added)
        for name in sorted(d.names)
        if (fnd := [(o, t) for o, t in enumerate(added) if name in {t.path.stem, t.path.with_suffix("").as_posix()}])
    }
    edges = [e for e in (*((n, paths[ln]) for n, d in enumerate(added) for ln in d.paths & paths.keys()), *((n, f[0]) for (n, _), f in named.items() if len(f) == 1)) if e[0] != e[1]]
    linking, linked = Counter(s for s, _ in edges), Counter(e for _, e in edges)
    components = reduce(lambda gs, e: [*(g for g in gs if g.isdisjoint(e)), frozenset[int]().union(*(g for g in gs if not g.isdisjoint(e)))], edges, [frozenset({n}) for n in range(len(added))])
    trials = [
        (members, next(iter(cuts), box.hidden(q, max((_extent(c, box.width)[0] for c in cards), default=0), multi=len(files) > 1)[1]))
        for comp in sorted(sorted(c, key=lambda n: (-linking[n], -linked[n], added[n].path)) for c in components if len(c) > 1)
        for members in (tuple(added[n] for n in comp),)
        for asked in (_together(ask, ends, "", members)[0],)
        for q, cards, cuts, _ in (_cards(asked, _forms((asked,))[0], box),)
    ]
    kept = [m for m, reason in trials if not reason]
    grouped, repo = {d.path for m in kept for d in m}, ask.changes
    loose = sorted(((ch, d) for ch, d in files if d.path not in grouped), key=lambda item: (tuple(_Change).index(item[0]), item[1].path))
    mod = tuple(d.path.as_posix() for ch, d in loose if ch is _Change.MODIFIED)
    patches = {f.path: f for f in unidiff.PatchSet(_clean(_git(repo, "-c", "core.quotepath=false", *_DIFF, "--unified=1", "--relative", "--end-of-options", *ends, "--", *mod))) if f} if mod else {}
    total, cap = len(kept) + len(loose), ask.noun.capitalize()
    headers = [f"{cap[: _HEADER_CHARACTERS - len(s)].rstrip()}{s}" for n in range(1, total + 1) for s in (f" {n}/{total}" if total > 1 else "",)]
    steps = [*_together(ask, ends, header, members) for header, members in zip(headers, kept, strict=False)]
    for header, (change, doc) in zip(headers[len(kept) :], loose, strict=True):
        path, rows = doc.path.as_posix(), (_Rows((("", leaves),)),) if (leaves := doc.rows(ask.keys)) else ()
        q, (approve, does), (decline, undone) = verdicts[change]
        approving, declining = _commands(ask, ends, change, path)
        cmd, head = shlex.join(("git", "diff", *(end[:9] for end in ends), "--", path)), f"{_spanned(path)} · {'new' if change is _Change.ADDED else 'deleted'} {ask.noun}"
        shared = (*rows, *_patched((patches[path],) if path in patches else (), (cmd, cmd), box)) if change is _Change.MODIFIED else (head, *rows, doc.body)
        offers = (_Offer(approve, does, recommended=True, runs=approving), _Offer(decline, undone, runs=declining))
        steps.append(_Asked(question=q.format(noun=ask.noun, path=path, range=ask.range), header=header, offers=offers, shared=shared))
    notes = (
        *(f"{_quoted(path)}: skipped, binary {size} bytes" for _, path, doc, size in reads if doc is None),
        *(f"keys: {_quoted(key)} names no front matter leaf" for key in ask.keys if files and not any(doc.rows((key,)) for _, doc in files)),
        *(f"{_quoted(added[n].path.as_posix())}: link {_quoted(name)} matches {len(fnd)} files" for (n, name), fnd in named.items() if len(fnd) > 1),
        *(f"{_quoted(members[0].path.as_posix())}: group split, {reason}" for members, reason in trials if reason),
        *(() if reads else (f"{_quoted(ask.changes)}: no changes",)),
    )
    return tuple(steps), "", None, notes


# --- [PREVIEWS]


def _forms(asked: Iterable[_Asked], /) -> tuple[frozenset[str], tuple[str, ...]]:
    rows = [row for step in asked for offer in step.offers for block in (*offer.blocks, *step.shared) if isinstance(block, _Rows) for _, section in block.sections for row in section]
    keys = dict.fromkeys(key for key, _ in rows if not re.fullmatch(r"[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*", key))
    values = {key: (value, hit[0]) for key, value in reversed(rows) if key not in keys and (hit := re.search(r"(?i)\bon|off|true|false|yes|no\b|[;#\"']", value))}
    return frozenset((*keys, *values)), (
        *(f"code rows {_quoted(key)}: key outside ini keys" for key in keys),
        *(f"code rows {_quoted(key)}: value {_quoted(value)} holds ini token {_quoted(token)}" for key, (value, token) in values.items()),
    )


def _section(title: str, rows: tuple[_Row, ...], code: frozenset[str] | None, /) -> str:
    w = max((wcwidth.width(key) for key, _ in rows), default=0)
    if code is None or code.isdisjoint(key for key, _ in rows):
        return "\n".join((*((f"{title}:" if code is None else f"[{title}]",) if title else ()), *(f"{wcwidth.ljust(k, w)} = {v}" for k, v in rows)))
    spans = (f"{_spanned(k)}{' ' * (w - wcwidth.width(k))} = {_escaped(v)}" for k, v in rows if k in code)
    plain = [f"{wcwidth.ljust(k, w)} = {v}" for k, v in rows if k not in code]
    return "\n".join((*((f"**{_escaped(title)}**",) if title else ()), *spans, *((_fenced("ini", plain),) if plain else ())))


def _drawn(blocks: tuple[_Block, ...], code: frozenset[str] | None, kept: int, /) -> tuple[str, list[str]]:
    sizes, parts, cuts = [0 if isinstance(b, str) else b.size for b in blocks], list[str](), list[str]()
    for block, size, start in zip(blocks, sizes, accumulate(sizes, initial=0), strict=False):
        share = min(size, max(0, kept - start))
        source: _Row | None
        match block:
            case str():
                text, noun, source = block, "", None
            case _Rows(sections=sections, noun=noun):
                cut = [(t, rs if t or not noun else rs[:share]) for t, rs in (sections[:share] if noun and sections[0][0] else sections)]
                drawn = [(_section(t, rs, code), code is not None and code.isdisjoint(k for k, _ in rs)) for t, rs in cut if t or rs]
                whole = bool(drawn) and all(ini for _, ini in drawn)
                body = "\n\n".join(_fenced("ini", (t,)) if ini and not whole else t for t, ini in drawn)
                text, source = _fenced("ini", (body,)) if whole else body, None
            case _Cut(pieces=pieces, head=head, fence=fence, noun=noun, source=source):
                body = ("\n" if head or fence is not None else "\n\n").join((*head, *pieces[:share]))
                text = _fenced(fence, (body,)) if fence is not None and body else body
        parts += (text, f"✂ {size - share} of {size} {noun} cut{f' · full: {_spanned(source[0])}' if source is not None else ''}" if share < size else "")
        cuts += (f"cut {size - share} of {size} {noun}{f', full {source[1]}' if source is not None else ''}",) if share < size else ()
    return "\n\n".join(filter(None, parts)), cuts


def _fit(blocks: tuple[_Block, ...], code: frozenset[str] | None, room: int, /) -> tuple[str, list[str]]:
    total = sum(0 if isinstance(b, str) else b.size for b in blocks)
    return full if _units((full := _drawn(blocks, code, total))[0]) <= room else _drawn(blocks, code, bisect_left(range(1, total), x=True, key=lambda k: _units(_drawn(blocks, code, k)[0]) > room))


def _cards(asked: _Asked, code: frozenset[str], box: _Box, /) -> tuple[str, list[str], list[str], list[list[str]]]:
    if not box.previews:
        text, cuts = _fit((*asked.shared, *(*(f"{o.name}:", *o.show) for o in asked.offers if o.show)), None, _PREVIEW_UNITS)
        fences = _fences(text)
        return "\n\n".join(filter(None, (asked.question, "\n".join(ln for n, ln in enumerate(text.split("\n")) if fences.get(n, "") is not None)))), [], cuts, []
    owns = [o.blocks for o in asked.offers] if not asked.multiple and (asked.shared or any(o.show or o.facts for o in asked.offers)) else []
    shared, cuts = _fit(asked.shared, code, _PREVIEW_UNITS - max((_units(_drawn(bs, code, sys.maxsize)[0]) + 2 for bs in owns), default=0)) if asked.shared else ("", [])
    fitted = [_fit(bs, code, _PREVIEW_UNITS - _units(shared) - 2 * bool(shared)) for bs in owns]
    cards = ["\n\n".join(filter(None, (t, shared))) for t, _ in fitted]
    if box.webview:
        rx = r"(?m)^ {0,3}`{3,}[^`]*$"
        cards = [c if re.search(rx, c) else "\n\n".join(filter(None, (_fenced("text", (_flat(h, squash=True),)), r.lstrip("\n")))) for c in cards for h, _, r in (c.partition("\n"),)]
    return asked.question, cards, cuts, [c for _, c in fitted]


def _rendered(asked: _Asked, code: frozenset[str], box: _Box, /, *, multi: bool) -> tuple[dict[str, object], tuple[str, ...]]:
    question, cards, cuts, owned = _cards(asked, code, box)
    if any(regex.search(r"… \[\+\d+ graphemes\]|\p{M}{9,}", card) is not None for card in cards):
        raise _RefusedError("preview_withheld", header=asked.header)
    if (most := max(map(_units, cards), default=0)) > _PREVIEW_UNITS:
        raise _RefusedError("preview_units", header=asked.header, units=most, limit=_PREVIEW_UNITS, route="artifact page the question links")
    extents = [_extent(card, box.width) for card in cards]
    tallest = max((h for h, _ in extents), default=0)
    lines, hidden = box.hidden(f"{question} Enlarge the pane to show {n} hidden lines." if (n := box.hidden(question, tallest, multi=multi)[0]) else question, tallest, multi=multi)
    widths = [(o.label, cells) for o, (_, cells) in zip(asked.offers, extents, strict=False) if cells > box.width]
    alike = len(widths) == len(cards) and len({cells for _, cells in widths}) == 1
    previews = ({"preview": card} for card in cards) if cards else ({} for _ in asked.offers)
    options = [{"label": o.label, "description": " · ".join((o.does, *(f"{k} {v}" for k, v in o.facts if not box.previews))), **p} for o, p in zip(asked.offers, previews, strict=True)]
    q = f"{question} Enlarge the pane to show {lines} hidden lines." if lines else question
    wire: dict[str, object] = {"question": q, "header": asked.header, "options": options, **({"multiSelect": True} if asked.multiple else {})}
    return wire, (
        *(f"{asked.header}: {cut}" for cut in cuts),
        *(f"{asked.header} {_quoted(o.label)}: {cut}" for o, oc in zip(asked.offers, owned, strict=False) for cut in oc),
        *((f"{asked.header}: {hidden}",) if hidden else ()),
        *(f"{asked.header}{'' if alike else f' {_quoted(label)}'}: wide {cells} cells, box {box.width}" for label, cells in widths[: 1 if alike else None]),
        *(f"{asked.header} {_quoted(o.label)}: runs {o.runs}" for o in asked.offers if o.runs),
    )


# --- [ASKS]


def _paged(question: str, header: str, recommended: str | None, offers: Iterable[_Offer], shared: tuple[_Block, ...] = (), /) -> tuple[_Asked, ...]:
    first, *rest = sorted((msgspec.structs.replace(o, recommended=o.name == recommended) for o in offers), key=lambda o: not o.recommended)
    if recommended is not None and not first.recommended:
        raise _RefusedError("recommended_unknown", label=recommended)
    if (cells := wcwidth.width(first.label)) > _LABEL_CELLS:
        raise _RefusedError("label_cells", label=first.label, cells=cells, limit=_LABEL_CELLS)
    ordered, page, count = (first, *rest), _OPTIONS - 1, 1 + len(rest)
    bounds = [*pairwise((*range(0, math.ceil(max(0, count - _OPTIONS) / page) * page + 1, page), count))]
    spans = [f"options {s + 1} to {e} of {count}" if e - s > 1 else f"option {e} of {count}" for s, e in bounds]
    titles = [question, *(f"{question} ({span})" for span in spans[1:])]
    return tuple(
        _Asked(question=title, header=header, offers=(*ordered[s:e], *(_Offer(_NEXT, f"Shows {sp}") for sp in spans[n + 1 : n + 2])), shared=shared, after=(titles[n - 1], _NEXT) if n else None)
        for n, (title, (s, e)) in enumerate(zip(titles, bounds, strict=True))
    )


def _built(asks: Iterable[_Ask], box: _Box, /) -> list[_Built]:
    built, faults = list[_Built](), list[_Fault]()
    for n, ask in enumerate(asks):
        try:
            match ask:
                case _Changes():
                    built.append(_changed(ask, box))
                    continue
                case _Select(select=q, header=header, options=options):
                    offers, c = list(starmap(_Offer, options.items())), math.ceil(len(options) / _OPTIONS)
                    steps = tuple(
                        _Asked(question=f"{q} ({i} of {c})" if c > 1 else q, header=f"{header[: _HEADER_CHARACTERS - len(s)].rstrip()}{s}", offers=tuple(offers[a:b]), multiple=True)
                        for i, (a, b) in enumerate(pairwise(len(offers) * k // c for k in range(c + 1)), 1)
                        for s in (f" {i}/{c}" if c > 1 else "",)
                    )
                case _Decide(decide=q, header=header, options=options):
                    steps = _paged(q, header, ask.recommended, (_Offer(k, does, tuple(facts.items()), _shown(show, box)) for k, (does, facts, show) in options.items()), _shown(ask.show, box))
                case _Consent(consent=q, header=header, facts=facts):
                    steps = _paged(q, header, ask.recommended, starmap(_Offer, (ask.action | ask.safe).items()), (*((_Rows((("", tuple(facts.items())),)),) if facts else ()), *_shown(ask.show, box)))
                case _Review(review=q, header=header, show=show):
                    choices, g = ask.actions or _REVIEW.get(next(k for k in show.__struct_fields__ if getattr(show, k) is not None), _REVIEW[""]), show.git if ask.actions is None else None
                    rev = f"{shlex.join(('git', '-C', str(g[0]), *_DIFF, '--binary', '--end-of-options', *_ends(g[0], g[1]), '--', *g[2]))} | " if g is not None else ""
                    rev = f"{rev}{shlex.join(('git', '-C', _git(g[0], 'rev-parse', '--show-toplevel').strip(), 'apply', '-R', '--index'))}" if g is not None else ""
                    steps = _paged(q, header, ask.recommended or next(iter(choices)), (_Offer(k, d, runs=rev if i else "") for i, (k, d) in enumerate(choices.items())), _shown(show, box))
            built.append((steps, header, ask.when, ()))
        except _RefusedError as error:
            faults.extend(((n, *loc), detail) for loc, detail in error.faults)
    if faults:
        raise _RefusedError(faults=tuple(faults))
    return built


def _batches(asks: Iterable[_Built], /) -> Iterator[tuple[tuple[str, str] | None, tuple[_Asked, ...]]]:
    headed, batches = dict[str, tuple[_Asked, ...]](), dict[tuple[str, str] | None, list[_Asked]]({None: []})
    for steps, header, when, _ in asks:
        gate = None
        if when is not None:
            ((target, label),) = when.items()
            if target not in headed:
                raise _RefusedError("when_unknown", header=target)
            if headed[target][0].multiple:
                raise _RefusedError("when_multiple", header=target)
            if (gate := next(((s.question, o.label) for s in headed[target] for o in s.offers if o.name == label), None)) is None:
                raise _RefusedError("when_label", header=target, label=label)
        if header in headed:
            raise _RefusedError("header_repeated", header=header)
        if header:
            headed[header] = steps
        for step in steps:
            batches.setdefault(step.after or gate, []).append(step)
    if (text := next((t for t, n in Counter(s.question for ss in batches.values() for s in ss).items() if n > 1), None)) is not None:
        raise _RefusedError("question_repeated", question=text)
    for after, batch in ((a, b) for a, ss in batches.items() for b in batched(ss, _OPTIONS, strict=False)):
        if (hdr := next((h for h, n in Counter(s.header for s in batch).items() if n > 1), None)) is not None:
            raise _RefusedError("header_repeated", header=hdr)
        yield after, batch


# --- [COMPOSITION] ----------------------------------------------------------------------


def main(argv: Sequence[str] | None = None, /) -> int:
    """Print one AskUserQuestion input per line in calling order, and report rows on stderr."""
    parser = argparse.ArgumentParser(description=main.__doc__)
    parser.add_argument("spec", help="YAML or JSON spec, `-` for stdin.")
    parser.add_argument("--plain", action=argparse.BooleanOptionalAction, default=False, help="Drop previews.")
    ns = parser.parse_intermixed_args(argv)
    spec, plain, box, calls, rows, titles = str(ns.spec), bool(ns.plain), _Box.of(plain=bool(ns.plain)), list[dict[str, object]](), list[str](), dict[str, str]()
    try:
        built = _built(_parse_spec(_yaml(sys.stdin.read() if spec == "-" else Path(spec).read_text(encoding="utf-8"))), box)
        for after, batch in _batches(built):
            code, why = _forms(batch)
            rendered = [_rendered(step, code, box, multi=len(batch) > 1) for step in batch]
            calls.append({"questions": [wire for wire, _ in rendered]})
            titles |= {step.question: str(wire["question"]).partition("\n")[0] for step, (wire, _) in zip(batch, rendered, strict=True)}
            rows += (*((f"call {len(calls)}: after {_quoted(titles[after[0]])} answers {_quoted(after[1])}",) if after is not None else ()), *why, *(*held for _, held in rendered))
        rows += (*notes for _, _, _, notes in built)
    except (OSError, yaml.YAMLError) as error:
        sys.stderr.write(f"ask: refused\n  spec: {type(error).__name__}, {' '.join(str(error).split())}\n")
        return 1
    except _RefusedError as error:
        sys.stderr.writelines(("ask: refused\n", *(f"  {'.'.join(map(str, loc)) or 'spec'}: {detail}\n" for loc, detail in error.faults)))
        return 1
    sys.stdout.buffer.writelines(msgspec.json.encode(call) + b"\n" for call in calls)
    if not box.previews:
        rows.append(f"previews: none, {'flag --plain' if plain else f'host {box.entrypoint}'}")
    if len(calls) != 1 or rows:
        sys.stderr.writelines((f"ask: calls {len(calls)}\n", *(f"  {row}\n" for row in rows)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
