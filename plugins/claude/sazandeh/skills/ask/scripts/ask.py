#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["expression", "msgspec", "psutil", "pygments", "pyromark", "pyyaml", "regex", "types-psutil", "types-pygments", "types-pyyaml", "types-regex", "types-unidiff", "unidiff", "wcwidth"]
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
lazy from itertools import accumulate, batched, groupby, islice, pairwise, starmap
lazy import math
lazy import re
lazy import shlex
lazy import subprocess

from expression import Error, Ok, Result
from expression.extra.result import catch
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
        match len({frozenset(facts) for _, facts, _ in self.options.values()}) > 1:
            case True:
                raise ValueError(f"facts_keys, {', '.join(f'{name} {_quoted(" ".join(facts))}' for name, (_, facts, _) in self.options.items())}")
            case _:
                pass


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
        match self.into, self.range:
            case Path(), str():
                raise ValueError("into_range")
            case _:
                pass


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
        match plain, host:
            case False, "cli":

                def terminal() -> os.terminal_size:
                    with Path(next(p for proc in psutil.Process().parents() if isinstance(p := proc.as_dict(("terminal",))["terminal"], str) and p)).open("rb", buffering=0) as tty:
                        return os.get_terminal_size(tty.fileno())

                sized = catch(catch(catch(terminal, exception=StopIteration), exception=OSError), exception=psutil.Error)()
                return sized.map(lambda size: cls(previews=True, webview=False, columns=size.columns, lines=size.lines, entrypoint=host)).default_with(
                    lambda _: cls(previews=True, webview=False, entrypoint=host)
                )
            case _:
                visible = not plain and host == "claude-vscode"
                return cls(previews=visible, webview=visible, entrypoint=host)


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
    return regex.sub(
        r"[[\p{Cc}\p{Cf}\p{Default_Ignorable_Code_Point}\p{Zl}\p{Zp}\u2800]--[\n\t\u200c-\u200f\u061c\ufe00-\ufe0e\u180b-\u180f]]",
        "",
        wcwidth.strip_sequences(text.replace("\r\n", "\n")),
        flags=regex.V1,
    )


def _units(text: str, /) -> int:
    return len(text.encode("utf-16-le")) // 2


def _flat(text: str, /, *, squash: bool = False) -> str:
    source = _clean(text).expandtabs() if squash else text
    events = iter(pyromark.events(f"\x01{source.replace('\n', ' ')}", options=_md_options()))
    close = {"End": "Link"}

    def rendered(event: object, /) -> str:
        match event:
            case {"Start": {"Link": {"dest_url": str(href)}}}:
                label = "".join(rendered(child) for child in iter(lambda: next(events, close), close))
                return f"{label} ({href})" if label != href else label
            case {"Text": str(value)} | {"Code": str(value)} | {"InlineHtml": str(value)} | {"Html": str(value)}:
                return value
            case "SoftBreak" | "HardBreak":
                return " "
            case _:
                return ""

    held = "".join(map(rendered, events)).removeprefix("\x01") if source else ""
    return " ".join(held.split()) if squash else held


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
    raw = markdown.encode("utf-8")

    def fenced(event: object, /) -> str | None:
        match event:
            case {"Start": {"CodeBlock": {"Fenced": str(info)}}}:
                return info.strip()
            case _:
                return None

    return {
        n: None if n in {start, end - 1} else info
        for event, rng in pyromark.events_with_range(markdown, options=_md_options())
        if (info := fenced(event)) is not None
        for start, end in ((raw.count(b"\n", 0, rng["start"]), raw.count(b"\n", 0, rng["end"] - int(raw[rng["start"] : rng["end"]].endswith(b"\n"))) + 1),)
        for n in range(start, end)
    }


def _height(line: str, width: int, /) -> int:
    def placed(state: tuple[int, int], cells: int, /) -> tuple[int, int]:
        rows, used = state
        return (rows + 1, cells) if used + cells > width else (rows, used + cells)

    def wrapped(state: tuple[int, int], entry: tuple[int, str], /) -> tuple[int, int]:
        index, word = entry
        rows, used = placed(state, 1) if index else state
        size = wcwidth.width(word)
        match size <= width:
            case True:
                return placed((rows, used), size) if used and size else (rows, used + size)
            case False:
                start = (rows + 1, 0) if (size - 1) // width < 1 + (size - (width - used) - 1) // width else (rows, used)
                return reduce(placed, map(wcwidth.width, word), start)

    return reduce(wrapped, enumerate(line.split(" ")), (1, 0))[0]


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

            def key(node: yaml.Node, /) -> str:
                match _yaml(node):
                    case str(name):
                        return name
                    case invalid:
                        raise yaml.YAMLError(f"unhashable key {invalid!r}")

            names = tuple(key(key_node) for key_node, _ in pairs)
            first = {name: index for index, name in reversed(list(enumerate(names)))}
            match next((name for index, name in enumerate(names) if first[name] < index), None):
                case str(duplicate):
                    raise yaml.YAMLError(f"duplicate key {duplicate!r}")
                case _:
                    return {name: _yaml(value_node) for name, (_, value_node) in zip(names, pairs, strict=True)}
        case _:
            return None


def _line(text: object, /, *, limit: int = 0, label: bool = False, fact: bool = False) -> str:
    match text:
        case str() if regex.search(_EMOJI_PATTERN, text) is not None:
            raise ValueError(f"emoji, line {_quoted(text)}")
        case str():
            cleaned = _flat(text, squash=True)
        case _:
            raise ValueError(f"Expected `str`, got `{type(text).__name__}`")
    match cleaned:
        case "":
            raise ValueError("string_too_short, min_length 1")
        case _ if limit and len(cleaned) > limit:
            raise ValueError(f"string_too_long, max_length {limit}")
        case _ if fact and "=" in cleaned:
            raise ValueError(f"string_pattern_mismatch, pattern {_quoted(r'^[^=]+$')}")
        case _ if label and (", " in cleaned or cleaned.casefold() in {_NEXT.casefold(), _PICK.casefold(), "other"}):
            raise ValueError(f"label_{'comma' if ', ' in cleaned else 'reserved'}, label {_quoted(cleaned)}")
        case _ if label and (cells := wcwidth.width(cleaned)) > _LABEL_CELLS:
            raise ValueError(f"label_cells, cells {cells}, limit {_LABEL_CELLS}")
        case _:
            return cleaned


def _clean_map(key_fn: Callable[[object], str], val_fn: Callable[[object], object], raw: object, /) -> object:
    match raw:
        case dict():
            cleaned = {key_fn(key): val_fn(val) for key, val in raw.items()}
            match len(cleaned) < len(raw):
                case True:
                    raise ValueError("key_repeated")
                case _:
                    pass
            return cleaned
        case _:
            return raw


def _path(raw: object, /, *, directory: bool = False) -> Path:
    match raw:
        case str() if (Path.is_dir if directory else Path.is_file)(path := Path(raw)):
            return path
        case str():
            raise ValueError(f"path_not_{'directory' if directory else 'file'}, path {_quoted(raw)}")
        case _:
            raise ValueError(f"Expected `str`, got `{type(raw).__name__}`")


def _norm_show(raw: object, /) -> object:
    match raw:
        case None | "null":
            return None
        case dict() if len(raw) == 1 and next(iter(raw.values())) is not None:
            key, value = next(iter(raw.items()))
        case dict() if raw.keys() <= set(_Show.__struct_fields__):
            raise ValueError(f"show_form, expected {_quoted(' '.join(_Show.__struct_fields__))}")
        case _:
            return raw
    match key, value:
        case "diff", dict() if value.keys() != {"path", "before", "after"}:
            raise ValueError("diff_form")
        case "diff", {"path": str(path), "before": before, "after": after} if name := path.strip():
            return {key: (name, before, after)}
        case "diff", dict():
            raise ValueError("string_too_short, min_length 1")
        case "git", {"range": revision} as git if git.keys() <= {"range", "repo", "paths"}:
            return {key: (_path(git.get("repo"), directory=True) if "repo" in git else Path(), revision, git.get("paths", ()))}
        case "git", dict():
            raise ValueError("git_form")
        case "fields", _:
            return {key: _clean_map(partial(_line, fact=True), _line, value)}
        case "records", list(records):
            return {key: [_clean_map(partial(_line, fact=True), _line, record) for record in records]}
        case "steps", list(steps):
            return {key: list(map(_line, steps))}
        case "file", _:
            return {key: _path(value)}
        case _:
            return raw


def _accepted[T](results: Iterable[Result[T, tuple[_Fault, ...]]], /) -> tuple[T, ...]:
    held = tuple(results)
    match tuple(((index, *location), detail) for index, result in enumerate(held) if isinstance(result, Error) for location, detail in result.error):
        case (first, *rest):
            raise _RefusedError(faults=(first, *rest))
        case _:
            return tuple(result.ok for result in held if isinstance(result, Ok))


def _ask(item: object, /) -> _Ask:
    head, label, fact = partial(_line, limit=_HEADER_CHARACTERS), partial(_line, label=True), partial(_line, fact=True)
    facts, lines = partial(_clean_map, fact, _line), partial(_clean_map, label, _line)

    def detail(value: object, /) -> object:
        match value:
            case str():
                return _line(value), frozendict(), None
            case {"does": does} if value.keys() <= {"does", "facts", "show"}:
                return _line(does), facts(value.get("facts")) if "facts" in value else frozendict(), _norm_show(value.get("show")) if "show" in value else None
            case dict():
                raise ValueError("detail_form")
            case _:
                return value

    match item:
        case dict() if (key := next((k for k in _FORMS if k in item), None)) is not None:
            model = _FORMS[key]
            nullable = {"when", "show", "actions", "range", "into"} | (set() if model is _Consent else {"recommended"})
            rules: dict[str, Callable[[object], object]] = (
                dict.fromkeys(("decide", "select", "consent", "review", "noun"), _line)
                | dict.fromkeys(("action", "safe", "actions"), lines)
                | dict.fromkeys(("changes", "into"), partial(_path, directory=True))
                | {"header": head, "when": partial(_clean_map, head, _line), "recommended": label, "show": _norm_show, "facts": facts}
                | {"options": partial(_clean_map, label, detail) if model is _Decide else lines}
            )
            prepared = {k: None if k in nullable and (v is None or v == "null") else (rules[k](v) if k in rules and k in model.__struct_fields__ else v) for k, v in item.items() if isinstance(k, str)}
            return msgspec.convert(prepared, type=model, strict=False, builtin_types=(Path,))
        case _:
            raise ValueError(f"ask_form, expected {_quoted(' '.join(_FORMS))}")


# --- [CONTENT]


def _git(repo: Path, /, *arguments: str) -> str:
    @catch(exception=subprocess.CalledProcessError)
    def output() -> bytes:
        return subprocess.run(("git", "-C", repo, *arguments), capture_output=True, check=True).stdout

    match output():
        case Ok(ok=out):
            return out.decode(errors="surrogateescape")
        case Error(error=error):
            raise _RefusedError("git", command=shlex.join(("git", *arguments)), cause=error.stderr.decode(errors="replace").strip()) from None


def _ends(repo: Path, revision: str | None, /) -> tuple[str, ...]:
    match revision:
        case None:
            tip = catch(_git, exception=_RefusedError)(repo, "rev-parse", "--verify", "@{upstream}").default_with(lambda _: _git(repo, "rev-parse", "--verify", "HEAD"))
            return (tip.strip(),)
        case _:
            pass
    match sorted(_git(repo, "rev-parse", "--revs-only", "--end-of-options", revision).split(), key=lambda line: line.startswith("^")):
        case [tip, base] if base.startswith("^"):
            return base[1:], tip
        case [tip] if not tip.startswith("^"):
            return next(iter(_git(repo, "rev-parse", "--revs-only", f"{tip}^").split()), None) or _git(repo, "hash-object", "-t", "tree", os.devnull).strip(), tip
        case ends:
            raise _RefusedError("range", range=revision, revisions=len(ends))


def _lexer(path: str, /) -> str | None:
    return "text" if (x := find_lexer_class_for_filename(Path(path).name)) is None else None if issubclass(x, MarkdownLexer) else next(iter(x.aliases), "text")


def _patched(diff: str | Sequence[unidiff.PatchedFile], source: _Row | None, box: _Box, /) -> tuple[_Block, ...]:
    files = [f for f in unidiff.PatchSet(_clean(diff)) if f] if isinstance(diff, str) else diff
    match files:
        case []:
            raise _RefusedError("diff_empty")
        case _:
            pass

    def drawn(file: unidiff.PatchedFile, n: int, hunk: unidiff.Hunk, /) -> str:
        runs = [(k, [ln.value.rstrip("\n").expandtabs() for ln in ls]) for k, ls in groupby((ln for ln in hunk if ln.line_type in {" ", "-", "+"}), key=lambda ln: ln.line_type)]
        paired = {i for i, ((k, g), (k2, c)) in enumerate(pairwise(runs)) if (k, k2) == ("-", "+") and len(g) == len(c)}
        head, ctx = f"@@ -{hunk.source_start},{hunk.source_length} +{hunk.target_start},{hunk.target_length} @@", f" {t}" if (t := hunk.section_header.strip()) else ""
        md, top = _lexer(file.path) is None, head + (ctx if box.fits(head + ctx) else f"{wcwidth.clip(ctx, 0, max(0, box.width - wcwidth.width(head) - 1))}…")
        words = {
            (old, new): tuple(
                (tag == "equal", "".join(before[start:stop]), "".join(after[first:last]))
                for tag, start, stop, first, last in difflib.SequenceMatcher(None, before, after, autojunk=False).get_opcodes()
            )
            for i in paired
            for old, new in zip(runs[i][1], runs[i + 1][1], strict=True)
            for before, after in ((re.findall(r"\s+|\S+", old), re.findall(r"\s+|\S+", new)),)
        }
        inline = {
            pair: (
                "◆ "
                + "".join(
                    _escaped(g)
                    if eq
                    else f"{' ' * (edge := c or g)[:1].isspace()}{' '.join(f'{m}{_escaped(t.strip())}{m}' for m, t in (('~~', g), ('**', c)) if t.strip())}{' ' * edge[-1:].isspace()}"
                    for eq, g, c in spans
                )
                if md
                else next(
                    view
                    for width in (4, 3, 2, 1, 0)
                    for view in (
                        "~"
                        + "".join(
                            "".join(f"{o}{t}{cl}" for o, t, cl in (("[-", g, "-]"), ("{+", c, "+}")) if t)
                            if not eq
                            else g
                            if len(kept) <= lead + trail + 2
                            else f"{' ' * g[:1].isspace()}{' '.join((*kept[:lead], '…', *kept[len(kept) - trail :]))}{' ' * g[-1:].isspace()}"
                            for index, (eq, g, c) in enumerate(spans)
                            for kept, lead, trail in ((g.split(), width * (index > 0), width * (index < len(spans) - 1)),)
                        ),
                    )
                    if not width or box.fits(view)
                )
            )
            for pair, spans in words.items()
            if not box.fits(f"-{pair[0]}", f"+{pair[1]}") and sum(max(len(g), len(c)) for same, g, c in spans if not same) <= 0.4 * max(map(len, pair))
        }
        body = (
            (True, top),
            *(
                *(
                    (line for pair in zip(vs, runs[i + 1][1], strict=True) for line in (((not md, inline[pair]),) if pair in inline else ((True, f"-{pair[0]}"), (True, f"+{pair[1]}"))))
                    if i in paired
                    else ((True, f"{k}{v}") for v in vs)
                )
                for i, (k, vs) in enumerate(runs)
                if i - 1 not in paired
            ),
        )
        text = "\n\n".join(_fenced("diff", (t for _, t in grp)) if inside else "\n".join(t for _, t in grp) for inside, grp in groupby(body, key=lambda x: x[0]))
        return f"▸ {_spanned(file.path)} · +{file.added} \N{MINUS SIGN}{file.removed}\n\n{text}" if len(files) > 1 and n == 0 else text

    pieces = tuple(drawn(file, n, hunk) for file in files for n, hunk in enumerate(file))
    named = _spanned(files[0].path) if len(files) == 1 else f"{len(files)} files"
    return f"{named} · +{sum(f.added for f in files)} \N{MINUS SIGN}{sum(f.removed for f in files)}", _Cut(pieces=pieces, noun="hunks", source=source)


def _leaves(tree: object, prefix: str = "", /) -> Iterator[_Row]:
    return (
        leaf
        for k, v in (tree.items() if isinstance(tree, dict) else ())
        for leaf in (_leaves(v, f"{prefix}{k}.") if isinstance(v, dict) else ((f"{prefix}{k}", _flat(f"[{', '.join(map(str, v))}]" if isinstance(v, list) else str(v), squash=True)),))
    )


def _decoded(path: Path, source: _Row, raw: bytes, /) -> _Document | None:
    match b"\0" in raw:
        case True:
            return None
        case _:
            pass
    match catch(raw.decode, exception=UnicodeDecodeError)():
        case Error():
            return None
        case Ok(ok=decoded):
            text = _clean(decoded).expandtabs()
    match _lexer(path.name):
        case str(fence):
            return _Document(path=path, body=_Cut(pieces=tuple(text.strip("\n").splitlines()), noun="lines", source=source, fence=fence))
        case _:
            pass

    def metadata(active: str, event: object, /) -> str:
        match event:
            case {"Start": {"MetadataBlock": _}}:
                return "MetadataBlock"
            case {"End": {"MetadataBlock": _}}:
                return ""
            case _:
                return active

    def destinations(event: object, /) -> tuple[str, str, bool]:
        match event:
            case {"Start": ({"Link": {"link_type": {"WikiLink": _}, "dest_url": str(dest)}} | {"Image": {"link_type": {"WikiLink": _}, "dest_url": str(dest)}})}:
                return "", dest.partition("#")[0].strip(), False
            case {"Start": {"Link": {"dest_url": str(dest)}}}:
                relative = dest.partition("#")[0]
                return (os.path.normpath(path.parent / relative) if relative and "://" not in relative else ""), "", False
            case {"Start": {"MetadataBlock": _}}:
                return "", "", False
            case {"Start": _} | "Rule":
                return "", "", True
            case _:
                return "", "", False

    raw_utf8 = text.encode("utf-8")
    ranged = tuple(pyromark.events_with_range(text, options=_md_options(document=True)))
    events = tuple(event for event, _ in ranged)
    depth = accumulate((("Start" in event) - ("End" in event) if isinstance(event, dict) else 0 for event in events), initial=0)
    addressed = tuple(map(destinations, events))
    pieces = tuple(raw_utf8[rng["start"] : rng["end"]].decode("utf-8").strip("\n") for (_, rng), level, (_, _, block) in zip(ranged, depth, addressed, strict=False) if level == 0 and block)
    meta = "".join(
        content for event, active in zip(events, accumulate(events, metadata, initial=""), strict=False) if active and isinstance(event, dict) and isinstance(content := event.get("Text"), str)
    )
    paths, names = (frozenset(entry[i] for entry in addressed if entry[i]) for i in (0, 1))
    leaves = tuple(_leaves(_yaml(meta))) if meta else ()
    return _Document(path=path, body=_Cut(pieces=pieces, noun="blocks", source=source), leaves=leaves, paths=paths, names=names)


def _shown(show: _Show | None, box: _Box, /) -> tuple[_Block, ...]:
    match show:
        case _Show(text=str(text)):
            source = _clean(text).expandtabs().strip("\n")

            def prohibited(event: object, /) -> str:
                match event:
                    case {"Start": "HtmlBlock"}:
                        return "html_block"
                    case {"InlineHtml": _}:
                        return "html_inline"
                    case {"Start": {"Image": _}}:
                        return "image"
                    case {"Start": {"CodeBlock": {"Fenced": str(info)}}} if info.strip().lower() == "mermaid":
                        return "mermaid"
                    case _:
                        return ""

            banned = next((kind for event in pyromark.events(source, options=_md_options()) if (kind := prohibited(event))), "") if (hit := regex.search(_EMOJI_PATTERN, source)) is None else hit[0]
            match banned:
                case str() if banned:
                    raise _RefusedError("markdown_source", source=banned)
                case _:
                    pass
            return (source,)
        case _Show(fields=frozendict() as fields):
            return (_Rows((("", tuple(fields.items())),), "rows"),)
        case _Show(records=tuple(records)):
            keys = tuple(records[0])
            match len(records) > 1 and all(tuple(r) == keys for r in records):
                case True:
                    cells = (tuple(map(_escaped, keys)), *(tuple(map(_escaped, r.values())) for r in records))
                    widths = tuple(max(3, *(wcwidth.width(row[i]) for row in cells)) for i in range(len(keys)))
                    head, *body = (f"| {' | '.join(map(wcwidth.ljust, row, widths, strict=True))} |" for row in cells)
                    match box.fits(head):
                        case True:
                            return (_Cut(pieces=tuple(body), noun="records", head=(head, f"| {' | '.join('-' * w for w in widths)} |")),)
                        case _:
                            pass
                case _:
                    pass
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


# --- [PREVIEWS]


def _forms(asked: Iterable[_Asked], /) -> tuple[frozenset[str], tuple[str, ...]]:
    rows = [row for step in asked for offer in step.offers for block in (*offer.blocks, *step.shared) if isinstance(block, _Rows) for _, section in block.sections for row in section]
    keys = dict.fromkeys(key for key, _ in rows if not re.fullmatch(r"[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*", key))
    values = {key: (value, hit[0]) for key, value in reversed(rows) if key not in keys and (hit := re.search(r"(?i)\bon|off|true|false|yes|no\b|[;#\"']", value))}
    return frozenset((*keys, *values)), (
        *(f"code rows {_quoted(key)}: key outside ini keys" for key in keys),
        *(f"code rows {_quoted(key)}: value {_quoted(value)} holds ini token {_quoted(token)}" for key, (value, token) in values.items()),
    )


def _drawn(blocks: tuple[_Block, ...], code: frozenset[str] | None, kept: int, /) -> tuple[str, list[str]]:
    def display(block: _Block, size: int, start: int, /) -> tuple[str, str, str]:

        share = min(size, max(0, kept - start))
        source: _Row | None
        match block:
            case str():
                text, noun, source = block, "", None
            case _Rows(sections=sections, noun=noun):
                cut = [(t, rs if t or not noun else rs[:share]) for t, rs in (sections[:share] if noun and sections[0][0] else sections)]
                drawn = [
                    (
                        "\n".join((*((f"{t}:" if code is None else f"[{t}]",) if t else ()), *(f"{wcwidth.ljust(k, w)} = {v}" for k, v in rs)))
                        if code is None or ini
                        else "\n".join((
                            *((f"**{_escaped(t)}**",) if t else ()),
                            *(f"{_spanned(k)}{' ' * (w - wcwidth.width(k))} = {_escaped(v)}" for k, v in rs if k in code),
                            *(_fenced("ini", plain) for plain in ([f"{wcwidth.ljust(k, w)} = {v}" for k, v in rs if k not in code],) if plain),
                        )),
                        ini,
                    )
                    for t, rs in cut
                    if t or rs
                    for ini in (code is not None and code.isdisjoint(k for k, _ in rs),)
                    for w in (max((wcwidth.width(k) for k, _ in rs), default=0),)
                ]
                whole = bool(drawn) and all(ini for _, ini in drawn)
                body = "\n\n".join(_fenced("ini", (t,)) if ini and not whole else t for t, ini in drawn)
                text, source = _fenced("ini", (body,)) if whole else body, None
            case _Cut(pieces=pieces, head=head, fence=fence, noun=noun, source=source):
                body = ("\n" if head or fence is not None else "\n\n").join((*head, *pieces[:share]))
                text = _fenced(fence, (body,)) if fence is not None and body else body
        cut = f"{size - share} of {size} {noun}" if share < size else ""
        return (text, f"✂ {cut} cut{f' · full: {_spanned(source[0])}' if source is not None else ''}" if cut else "", f"cut {cut}{f', full {source[1]}' if source is not None else ''}" if cut else "")

    sizes = [0 if isinstance(block, str) else block.size for block in blocks]
    displays = tuple(map(display, blocks, sizes, accumulate(sizes, initial=0), strict=False))
    return "\n\n".join(part for text, annotation, _ in displays for part in (text, annotation) if part), [cut for _, _, cut in displays if cut]


def _fit(blocks: tuple[_Block, ...], code: frozenset[str] | None, room: int, /) -> tuple[str, list[str]]:
    total = sum(0 if isinstance(b, str) else b.size for b in blocks)
    return full if _units((full := _drawn(blocks, code, total))[0]) <= room else _drawn(blocks, code, bisect_left(range(1, total), x=True, key=lambda k: _units(_drawn(blocks, code, k)[0]) > room))


def _cards(asked: _Asked, code: frozenset[str], box: _Box, /) -> tuple[str, list[str], list[str], list[list[str]]]:
    match box.previews:
        case False:
            text, cuts = _fit((*asked.shared, *(*(f"{o.name}:", *o.show) for o in asked.offers if o.show)), None, _PREVIEW_UNITS)
            fences = _fences(text)
            return "\n\n".join(filter(None, (asked.question, "\n".join(ln for n, ln in enumerate(text.split("\n")) if fences.get(n, "") is not None)))), [], cuts, []
        case _:
            pass
    owns = [o.blocks for o in asked.offers] if not asked.multiple and (asked.shared or any(o.show or o.facts for o in asked.offers)) else []
    shared, cuts = _fit(asked.shared, code, _PREVIEW_UNITS - max((_units(_drawn(bs, code, sys.maxsize)[0]) + 2 for bs in owns), default=0)) if asked.shared else ("", [])
    fitted = [_fit(bs, code, _PREVIEW_UNITS - _units(shared) - 2 * bool(shared)) for bs in owns]
    cards = ["\n\n".join(filter(None, (t, shared))) for t, _ in fitted]
    match box.webview:
        case True:
            rx = r"(?m)^ {0,3}`{3,}[^`]*$"
            cards = [c if re.search(rx, c) else "\n\n".join(filter(None, (_fenced("text", (_flat(h, squash=True),)), r.lstrip("\n")))) for c in cards for h, _, r in (c.partition("\n"),)]
        case _:
            pass
    return asked.question, cards, cuts, [c for _, c in fitted]


# --- [ASKS]


def _paged(question: str, header: str, recommended: str | None, offers: Iterable[_Offer], shared: tuple[_Block, ...] = (), /) -> tuple[_Asked, ...]:
    first, *rest = sorted((msgspec.structs.replace(o, recommended=o.name == recommended) for o in offers), key=lambda o: not o.recommended)
    match recommended, first:
        case str(), _Offer(recommended=False):
            raise _RefusedError("recommended_unknown", label=recommended)
        case _ if (cells := wcwidth.width(first.label)) > _LABEL_CELLS:
            raise _RefusedError("label_cells", label=first.label, cells=cells, limit=_LABEL_CELLS)
    ordered, page, count = (first, *rest), _OPTIONS - 1, 1 + len(rest)
    bounds = [*pairwise((*range(0, math.ceil(max(0, count - _OPTIONS) / page) * page + 1, page), count))]
    spans = [f"options {s + 1} to {e} of {count}" if e - s > 1 else f"option {e} of {count}" for s, e in bounds]
    titles = [question, *(f"{question} ({span})" for span in spans[1:])]
    return tuple(
        _Asked(question=title, header=header, offers=(*ordered[s:e], *(_Offer(_NEXT, f"Shows {sp}") for sp in spans[n + 1 : n + 2])), shared=shared, after=(titles[n - 1], _NEXT) if n else None)
        for n, (title, (s, e)) in enumerate(zip(titles, bounds, strict=True))
    )


def _asked(box: _Box, ask: _Ask, /) -> _Built:
    match ask:
        case _Changes():
            ends, verdicts = _ends(ask.changes, ask.range), _COPY if ask.into is not None else _TREE if ask.range is None else _HISTORY
            status = _git(ask.changes, "diff", "--name-status", "-z", "--no-renames", "--relative", "--diff-filter=AMTD", "--end-of-options", *ends, "--", *ask.paths).split("\0")
            untracked = _git(ask.changes, "ls-files", "-z", "--others", "--exclude-standard", "--", *ask.paths).split("\0") if ask.range is None else ()
            listed = sorted({*((_Change(c.replace("T", "M")), p) for c, p in batched(status[:-1], 2, strict=True)), *((_Change.ADDED, p) for p in untracked if p)})
            revisions = [(ch, p, ends[0] if ch is _Change.DELETED else next(iter(ends[1:]), None)) for ch, p in listed]
            specs = [f"{rev}:./{p}" for _, p, rev in revisions if rev is not None]

            def batch_blobs() -> dict[str, bytes]:
                data = "".join(f"{spec}\0" for spec in specs).encode("utf-8", "surrogateescape")
                match subprocess.run(("git", "-C", ask.changes, "cat-file", "--batch", "-Z"), input=data, capture_output=True, check=False):
                    case subprocess.CompletedProcess(returncode=0, stdout=out):
                        pass
                    case failed:
                        raise _RefusedError("git", command="git cat-file --batch -Z", cause=failed.stderr.decode(errors="replace").strip())

                def blob(held: tuple[int, bytes], spec: str, /) -> tuple[int, bytes]:
                    start = held[0]
                    nul = out.index(b"\0", start)
                    header = out[start:nul].decode(errors="replace")
                    match header.rsplit(" ", 2):
                        case [_, "blob", size]:
                            end = nul + 1 + int(size)
                            return end + 1, out[nul + 1 : end]
                        case _:
                            raise _RefusedError("git", command=shlex.join(("git", "show", spec)), cause=header)

                return {spec: payload for spec, (_, payload) in zip(specs, islice(accumulate(specs, blob, initial=(0, b"")), 1, None), strict=True)}

            blobs = batch_blobs() if specs else {}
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
            components = reduce(
                lambda gs, e: [*(g for g in gs if g.isdisjoint(e)), frozenset[int]().union(*(g for g in gs if not g.isdisjoint(e)))], edges, [frozenset({n}) for n in range(len(added))]
            )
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
            patches = (
                {f.path: f for f in unidiff.PatchSet(_clean(_git(repo, "-c", "core.quotepath=false", *_DIFF, "--unified=1", "--relative", "--end-of-options", *ends, "--", *mod))) if f} if mod else {}
            )
            total, cap = len(kept) + len(loose), ask.noun.capitalize()
            headers = [f"{cap[: _HEADER_CHARACTERS - len(s)].rstrip()}{s}" for n in range(1, total + 1) for s in (f" {n}/{total}" if total > 1 else "",)]

            def checked(header: str, change: _Change, doc: _Document, /) -> _Asked:
                path, rows = doc.path.as_posix(), (_Rows((("", leaves),)),) if (leaves := doc.rows(ask.keys)) else ()
                ask_text, (approve, does), (decline, undone) = verdicts[change]
                approving, declining = _commands(ask, ends, change, path)
                cmd, head = shlex.join(("git", "diff", *(end[:9] for end in ends), "--", path)), f"{_spanned(path)} · {'new' if change is _Change.ADDED else 'deleted'} {ask.noun}"
                shared = (*rows, *_patched((patches[path],) if path in patches else (), (cmd, cmd), box)) if change is _Change.MODIFIED else (head, *rows, doc.body)
                offers = (_Offer(approve, does, recommended=True, runs=approving), _Offer(decline, undone, runs=declining))
                return _Asked(question=ask_text.format(noun=ask.noun, path=path, range=ask.range), header=header, offers=offers, shared=shared)

            steps = (
                *(*_together(ask, ends, header, members) for header, members in zip(headers, kept, strict=False)),
                *(checked(header, change, doc) for header, (change, doc) in zip(headers[len(kept) :], loose, strict=True)),
            )
            notes = (
                *(f"{_quoted(path)}: skipped, binary {size} bytes" for _, path, doc, size in reads if doc is None),
                *(f"keys: {_quoted(key)} names no front matter leaf" for key in ask.keys if files and not any(doc.rows((key,)) for _, doc in files)),
                *(f"{_quoted(added[n].path.as_posix())}: link {_quoted(name)} matches {len(fnd)} files" for (n, name), fnd in named.items() if len(fnd) > 1),
                *(f"{_quoted(members[0].path.as_posix())}: group split, {reason}" for members, reason in trials if reason),
                *(() if reads else (f"{_quoted(ask.changes)}: no changes",)),
            )
            return steps, "", None, notes
        case _Select(select=q, header=header, options=options):
            offers, c = list(starmap(_Offer, options.items())), math.ceil(len(options) / _OPTIONS)
            steps = tuple(
                _Asked(question=f"{q} ({i} of {c})" if c > 1 else q, header=f"{header[: _HEADER_CHARACTERS - len(s)].rstrip()}{s}", offers=tuple(offers[a:b]), multiple=True)
                for i, (a, b) in enumerate(pairwise(len(offers) * k // c for k in range(c + 1)), 1)
                for s in (f" {i}/{c}" if c > 1 else "",)
            )
            return steps, header, ask.when, ()
        case _Decide(decide=q, header=header, options=options):
            return (
                _paged(q, header, ask.recommended, (_Offer(k, does, tuple(facts.items()), _shown(show, box)) for k, (does, facts, show) in options.items()), _shown(ask.show, box)),
                header,
                ask.when,
                (),
            )
        case _Consent(consent=q, header=header, facts=facts):
            return (
                _paged(q, header, ask.recommended, starmap(_Offer, (ask.action | ask.safe).items()), (*((_Rows((("", tuple(facts.items())),)),) if facts else ()), *_shown(ask.show, box))),
                header,
                ask.when,
                (),
            )
        case _Review(review=q, header=header, show=show):
            choices, g = ask.actions or _REVIEW.get(next(k for k in show.__struct_fields__ if getattr(show, k) is not None), _REVIEW[""]), show.git if ask.actions is None else None
            rev = f"{shlex.join(('git', '-C', str(g[0]), *_DIFF, '--binary', '--end-of-options', *_ends(g[0], g[1]), '--', *g[2]))} | " if g is not None else ""
            rev = f"{rev}{shlex.join(('git', '-C', _git(g[0], 'rev-parse', '--show-toplevel').strip(), 'apply', '-R', '--index'))}" if g is not None else ""
            return _paged(q, header, ask.recommended or next(iter(choices)), (_Offer(k, d, runs=rev if i else "") for i, (k, d) in enumerate(choices.items())), _shown(show, box)), header, ask.when, ()


def _queued(
    held: tuple[dict[str, tuple[_Asked, ...]], dict[tuple[str, str] | None, tuple[_Asked, ...]]], built: _Built, /
) -> tuple[dict[str, tuple[_Asked, ...]], dict[tuple[str, str] | None, tuple[_Asked, ...]]]:
    headed, batches = held
    steps, header, when, _ = built
    match next(iter(when.items()), None) if when is not None else None:
        case None:
            gate = None
        case target, label:
            match headed.get(target):
                case None:
                    raise _RefusedError("when_unknown", header=target)
                case (_Asked(multiple=True), *_):
                    raise _RefusedError("when_multiple", header=target)
                case previous:
                    gate = next(((step.question, option.label) for step in previous for option in step.offers if option.name == label), None)
                    match gate:
                        case None:
                            raise _RefusedError("when_label", header=target, label=label)
                        case _:
                            pass
    match header in headed:
        case True:
            raise _RefusedError("header_repeated", header=header)
        case _:
            pass
    keys = dict.fromkeys(step.after or gate for step in steps)
    grouped = {after: (*batches.get(after, ()), *(step for step in steps if (step.after or gate) == after)) for after in keys}
    return headed | ({header: steps} if header else {}), batches | grouped


def _repeated(items: Iterable[str], /) -> str | None:
    return next((item for item, count in Counter(items).items() if count > 1), None)


# --- [COMPOSITION] ----------------------------------------------------------------------


def main(argv: Sequence[str] | None = None, /) -> int:
    """Print one AskUserQuestion input per line in calling order, and report rows on stderr."""
    parser = argparse.ArgumentParser(description=main.__doc__)
    parser.add_argument("spec", help="YAML or JSON spec, `-` for stdin.")
    parser.add_argument("--plain", action=argparse.BooleanOptionalAction, default=False, help="Drop previews.")
    ns = parser.parse_intermixed_args(argv)
    spec, plain = str(ns.spec), bool(ns.plain)
    box = _Box.of(plain=plain)

    def built() -> tuple[tuple[dict[str, object], ...], tuple[str, ...]]:
        match _yaml(sys.stdin.read() if spec == "-" else Path(spec).read_text(encoding="utf-8")):
            case []:
                raise _RefusedError("too_short", min_length=1)
            case list(items):
                asks = _accepted(catch(_ask, exception=ValueError)(item).map_error(lambda error: (((), str(error)),)) for item in items)
            case _:
                raise _RefusedError("list_type")
        made = _accepted(catch(_asked, exception=_RefusedError)(box, ask).map_error(lambda error: error.faults) for ask in asks)
        queued = reduce(_queued, made, (dict[str, tuple[_Asked, ...]](), dict[tuple[str, str] | None, tuple[_Asked, ...]]({None: ()})))[1]
        batches = tuple((after, batch, *_forms(batch)) for after, steps in queued.items() for batch in batched(steps, _OPTIONS, strict=False))
        drafts = tuple((after, why, len(batch) > 1, tuple((step, _cards(step, code, box)) for step in batch)) for after, batch, code, why in batches)
        shown = tuple((step.header, cards) for *_, steps in drafts for step, (_, cards, _, _) in steps)
        match (
            _repeated(step.question for _, batch, _, _ in batches for step in batch),
            next((header for _, batch, _, _ in batches for header in (_repeated(step.header for step in batch),) if header is not None), None),
            next((header for header, cards in shown if any(regex.search(r"… \[\+\d+ graphemes\]|\p{M}{9,}", card) is not None for card in cards)), None),
            next(((header, most) for header, cards in shown if (most := max(map(_units, cards), default=0)) > _PREVIEW_UNITS), None),
        ):
            case str(question), _, _, _:
                raise _RefusedError("question_repeated", question=question)
            case None, str(header), _, _:
                raise _RefusedError("header_repeated", header=header)
            case None, None, str(header), _:
                raise _RefusedError("preview_withheld", header=header)
            case None, None, None, (header, most):
                raise _RefusedError("preview_units", header=header, units=most, limit=_PREVIEW_UNITS, route="artifact page the question links")
            case _:
                pass
        calls = tuple(
            (
                after,
                why,
                tuple(
                    (step.question, wire, notes)
                    for step, (question, cards, cuts, owned) in steps
                    for extents in ([_extent(card, box.width) for card in cards],)
                    for tallest in (max((height for height, _ in extents), default=0),)
                    for first in (box.hidden(question, tallest, multi=multi)[0],)
                    for lines, hidden in (box.hidden(f"{question} Enlarge the pane to show {first} hidden lines." if first else question, tallest, multi=multi),)
                    for widths in ([(offer.label, cells) for offer, (_, cells) in zip(step.offers, extents, strict=False) if cells > box.width],)
                    for alike in (len(widths) == len(cards) and len({cells for _, cells in widths}) == 1,)
                    for previews in (({"preview": card} for card in cards) if cards else ({} for _ in step.offers),)
                    for wire in (
                        {
                            "question": f"{question} Enlarge the pane to show {lines} hidden lines." if lines else question,
                            "header": step.header,
                            "options": [
                                {"label": offer.label, "description": " · ".join((offer.does, *(f"{k} {v}" for k, v in offer.facts if not box.previews))), **preview}
                                for offer, preview in zip(step.offers, previews, strict=True)
                            ],
                            **({"multiSelect": True} if step.multiple else {}),
                        },
                    )
                    for notes in (
                        (
                            *(f"{step.header}: {cut}" for cut in cuts),
                            *(f"{step.header} {_quoted(offer.label)}: {cut}" for offer, offered in zip(step.offers, owned, strict=False) for cut in offered),
                            *((f"{step.header}: {hidden}",) if hidden else ()),
                            *(f"{step.header}{'' if alike else f' {_quoted(label)}'}: wide {cells} cells, box {box.width}" for label, cells in widths[: 1 if alike else None]),
                            *(f"{step.header} {_quoted(offer.label)}: runs {offer.runs}" for offer in step.offers if offer.runs),
                        ),
                    )
                ),
            )
            for after, why, multi, steps in drafts
        )
        titles = {question: str(wire["question"]).partition("\n")[0] for _, _, batch in calls for question, wire, _ in batch}
        rows = (
            *(
                *(*((f"call {index}: after {_quoted(titles[after[0]])} answers {_quoted(after[1])}",) if after is not None else ()), *why, *(line for _, _, held in batch for line in held))
                for index, (after, why, batch) in enumerate(calls, 1)
            ),
            *(line for _, _, _, notes in made for line in notes),
        )
        requests: tuple[dict[str, object], ...] = tuple({"questions": [wire for _, wire, _ in batch]} for _, _, batch in calls)
        return requests, rows

    def decoded() -> Result[tuple[tuple[dict[str, object], ...], tuple[str, ...]], OSError | yaml.YAMLError | _RefusedError]:
        try:
            return Ok(built())
        except (OSError, yaml.YAMLError, _RefusedError) as error:
            return Error(error)

    match decoded():
        case Error(error=_RefusedError(faults=faults)):
            sys.stderr.writelines(("ask: refused\n", *(f"  {'.'.join(map(str, loc)) or 'spec'}: {detail}\n" for loc, detail in faults)))
            return 1
        case Error(error=error):
            sys.stderr.write(f"ask: refused\n  spec: {type(error).__name__}, {' '.join(str(error).split())}\n")
            return 1
        case Ok(ok=output):
            calls, rows = output
            sys.stdout.buffer.writelines(msgspec.json.encode(call) + b"\n" for call in calls)
            notes = rows if box.previews else (*rows, f"previews: none, {'flag --plain' if plain else f'host {box.entrypoint}'}")
            match len(calls), notes:
                case 1, ():
                    return 0
                case _:
                    sys.stderr.writelines((f"ask: calls {len(calls)}\n", *(f"  {row}\n" for row in notes)))
                    return 0


if __name__ == "__main__":
    sys.exit(main())
