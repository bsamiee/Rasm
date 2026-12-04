#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["cyclopts", "markdown-it-py", "mdformat", "mdformat-gfm", "mdit-py-plugins", "msgspec", "psutil", "pydantic", "pydantic-core", "pygments", "regex", "ruamel.yaml", "unidiff", "wcwidth"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Builds AskUserQuestion input from a spec of what the owner is asked."""

from bisect import bisect_left
from collections import Counter
from enum import StrEnum
from functools import partial, reduce
from itertools import accumulate, batched, groupby, pairwise, starmap
import math
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
from typing import Annotated, LiteralString, Self
lazy from collections.abc import Iterable, Iterator, Mapping
lazy import difflib

import cyclopts
from cyclopts.types import StdioPath
from markdown_it import MarkdownIt
from markdown_it.tree import SyntaxTreeNode
from mdit_py_plugins.front_matter import front_matter_plugin
import msgspec
from msgspec.structs import replace
from pydantic import AfterValidator, BaseModel, BeforeValidator, DirectoryPath, Discriminator, Field, FilePath, model_validator, StringConstraints, Tag, TypeAdapter, ValidationError
from pydantic_core import InitErrorDetails, PydanticCustomError
import regex
import wcwidth
lazy import mdformat
lazy import psutil
lazy from pygments.lexers import get_lexer_for_filename
lazy from pygments.lexers.markup import MarkdownLexer
lazy from pygments.util import ClassNotFound
lazy from ruamel.yaml import YAML
lazy from ruamel.yaml.error import YAMLError
lazy import unidiff

# --- [TYPES] ----------------------------------------------------------------------------


class _Change(StrEnum):
    ADDED = "A"
    MODIFIED = "M"
    DELETED = "D"


type _Row = tuple[str, str]
type _Verdict = tuple[str, _Row, _Row]
type _Block = str | _Rows | _Cut

# --- [CONSTANTS] ------------------------------------------------------------------------

_HEADER_CHARACTERS = 12
_LABEL_CELLS = 30 - len("\N{HEAVY RIGHT-POINTING ANGLE QUOTATION MARK ORNAMENT} 1. ")
_PREVIEW_UNITS = 2000
_OPTIONS = 4
_NEXT = "More options"
_PICK = "Let me pick"
_FORMS = ("decide", "select", "consent", "review", "changes")
_HIDDEN = regex.compile(r"[[\p{Cc}\p{Cf}\p{Default_Ignorable_Code_Point}\p{Zl}\p{Zp}\u2800]--[\n\t\u200c-\u200f\u061c\ufe00-\ufe0e\u180b-\u180f]]", regex.V1)
_EMOJI = regex.compile(r"\p{Emoji_Presentation}|\ufe0f")
_WITHHELD = regex.compile(r"… \[\+\d+ graphemes\]|\p{M}{9,}")
_MARKDOWN = MarkdownIt("commonmark").enable(["table", "strikethrough"])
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

# --- [MODELS] ---------------------------------------------------------------------------

# --- [TEXT]


def _clean(text: str, /) -> str:
    return _HIDDEN.sub("", wcwidth.strip_sequences(text.replace("\r\n", "\n")))


def _units(text: str, /) -> int:
    return len(text.encode("utf-16-le")) // 2


def _flat(text: str, /) -> str:
    def inner(node: SyntaxTreeNode, /) -> str:
        held = "".join(map(inner, node.children))
        match node.type:
            case "link" if held != (href := node.attrs.get("href")):
                return f"{held} ({href})"
            case "softbreak" | "hardbreak":
                return " "
            case "text" | "code_inline" | "html_inline" | "text_special":
                return node.content
            case _:
                return held

    return inner(SyntaxTreeNode(_MARKDOWN.parseInline(text)))


def _quoted(value: object, /) -> str:
    return msgspec.json.encode(value, enc_hook=str).decode()


def _fact(kind: str, facts: Mapping[str, object] | None, /) -> str:
    return ", ".join((kind, *(f"{name} {_quoted(value)}" for name, value in (facts or {}).items())))


def _refused(kind: LiteralString, /, **facts: object) -> PydanticCustomError:
    return PydanticCustomError(kind, "refused", facts)


def _line(text: str, /) -> str:
    if _EMOJI.search(text):
        raise _refused("emoji", line=text)
    return " ".join(_flat(_clean(text).expandtabs()).split())


def _label(text: str, /) -> str:
    if ", " in text:
        raise _refused("label_comma", label=text)
    if text.casefold() in {_NEXT.casefold(), _PICK.casefold(), "other"}:
        raise _refused("label_reserved", label=text)
    if (cells := wcwidth.width(text)) > _LABEL_CELLS:
        raise _refused("label_cells", cells=cells, limit=_LABEL_CELLS)
    return text


def _distinct(value: object, /) -> object:
    if isinstance(value, dict) and len({" ".join(str(key).split()) for key in value}) < len(value):
        raise _refused("key_repeated")
    return value


def _nullable(value: object, /) -> object:
    return None if value == "null" else value


type _Line = Annotated[str, AfterValidator(_line), StringConstraints(min_length=1)]
type _Header = Annotated[_Line, StringConstraints(max_length=_HEADER_CHARACTERS)]
type _Name = Annotated[_Line, AfterValidator(_label)]
type _Keyed[K, V] = Annotated[frozendict[K, V], BeforeValidator(_distinct)]
type _Facts = _Keyed[Annotated[_Line, StringConstraints(pattern=r"^[^=]+$")], _Line]
type _Single[K] = Annotated[frozendict[K, _Line], Field(min_length=1, max_length=1)]
type _Lines = Annotated[_Keyed[_Name, _Line], Field(min_length=2)]


# --- [SPEC]


class _Model(BaseModel, frozen=True, extra="forbid"): ...


class _Pair(_Model):
    path: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1)]
    before: str
    after: str


class _Range(_Model):
    repo: DirectoryPath = Path()
    range: str
    paths: tuple[str, ...] = ()


class _Show(_Model):
    text: str | None = None
    fields: Annotated[_Facts, Field(min_length=1)] | None = None
    records: Annotated[tuple[Annotated[_Facts, Field(min_length=1)], ...], Field(min_length=1)] | None = None
    diff: _Pair | None = None
    git: _Range | None = None
    file: FilePath | None = None
    steps: Annotated[tuple[_Line, ...], Field(min_length=2)] | None = None

    @model_validator(mode="after")
    def one(self) -> Self:
        if len(self.model_fields_set) != 1:
            raise _refused("show_form", expected=" ".join(type(self).model_fields))
        return self


class _Detail(_Model):
    does: _Line
    facts: _Facts = frozendict()
    show: _Show | None = None

    @model_validator(mode="before")
    @classmethod
    def short(cls, value: object, /) -> object:
        return {"does": value} if isinstance(value, str) else value


class _Question(_Model):
    header: _Header
    when: _Single[_Header] | None = None


class _Decide(_Question):
    decide: _Line
    recommended: Annotated[_Name | None, BeforeValidator(_nullable)]
    show: _Show | None = None
    options: Annotated[_Keyed[_Name, _Detail], Field(min_length=2)]

    @model_validator(mode="after")
    def compared(self) -> Self:
        if len({frozenset(detail.facts) for detail in self.options.values()}) > 1:
            raise _refused("facts_keys", **{name: " ".join(detail.facts) for name, detail in self.options.items()})
        return self


class _Select(_Question):
    select: _Line
    options: _Lines


class _Consent(_Question):
    consent: _Line
    recommended: _Name
    action: _Single[_Name]
    safe: _Single[_Name] = frozendict({"Not yet": "Leaves everything as it is"})
    facts: _Facts = frozendict()
    show: _Show | None = None


class _Review(_Question):
    review: _Line
    show: _Show
    actions: _Lines | None = None
    recommended: _Name | None = None

    @property
    def choices(self) -> frozendict[str, str]:
        match self:
            case _Review(actions=frozendict() as actions):
                return actions
            case _Review(show=_Show(diff=_Pair())):
                return frozendict({"Apply edit": "Writes the change", "Leave as is": "Changes nothing"})
            case _Review(show=_Show(git=_Range())):
                return frozendict({"Keep": "Leaves the commits as they are", "Revert": "Stages the reverse of the range for a commit"})
            case _Review(show=_Show(file=Path())):
                return frozendict({"Save": "Writes the file", "Skip": "Writes nothing"})
            case _:
                return frozendict({"Accept": "Uses the content as shown", "Reject": "Drops the content"})


class _Changes(_Model):
    changes: DirectoryPath
    paths: tuple[str, ...] = ()
    range: str | None = None
    into: DirectoryPath | None = None
    noun: _Line = "file"
    keys: tuple[str, ...] = ()
    group: bool = False

    @model_validator(mode="after")
    def placed(self) -> Self:
        if self.into is not None and self.range is not None:
            raise _refused("into_range")
        return self

    @property
    def verdicts(self) -> frozendict[_Change, _Verdict]:
        return _COPY if self.into is not None else _TREE if self.range is None else _HISTORY


def _form(value: object, /) -> str | None:
    return next((form for form in _FORMS if isinstance(value, dict) and form in value), None)


type _Ask = Annotated[
    Annotated[_Decide, Tag("decide")] | Annotated[_Select, Tag("select")] | Annotated[_Consent, Tag("consent")] | Annotated[_Review, Tag("review")] | Annotated[_Changes, Tag("changes")],
    Discriminator(_form, custom_error_type="ask_form", custom_error_message="refused", custom_error_context={"expected": " ".join(_FORMS)}),
]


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


class _Box(msgspec.Struct, frozen=True):
    previews: bool
    webview: bool
    columns: int = sys.maxsize
    lines: int = sys.maxsize

    @property
    def width(self) -> int:
        return max(1, self.columns - 38)

    def fits(self, *lines: str) -> bool:
        return all(wcwidth.width(line) <= self.width for line in lines)

    def height(self, question: str, /, *, multi: bool) -> int:
        columns = self.columns - 2 if "\n" in question or wcwidth.width(question) > 80 else self.columns
        hint = f"Enter to select · ↑/↓ to navigate · n to add notes{' · Tab to switch questions' * multi} · Esc to cancel"
        return max(2, self.lines - 14 - sum(_height(line, columns) for line in question.split("\n")) - _height(hint, self.columns) - _height("press n to add notes", max(8, self.columns - 41)))

    @classmethod
    def of(cls, *, plain: bool) -> Self:
        match os.environ.get("CLAUDE_CODE_ENTRYPOINT") or "cli":
            case "claude-vscode" if not plain:
                return cls(previews=True, webview=True)
            case "cli" if not plain:
                try:
                    terminal = next(path for process in psutil.Process().parents() if (path := process.as_dict(("terminal",))["terminal"]))
                    with Path(terminal).open("rb", buffering=0) as tty:
                        columns, lines = os.get_terminal_size(tty.fileno())
                except StopIteration, OSError, psutil.Error:
                    return cls(previews=True, webview=False)
                return cls(previews=True, webview=False, columns=columns, lines=lines)
            case _:
                return cls(previews=False, webview=False)


class _Built(msgspec.Struct, frozen=True, kw_only=True):
    steps: tuple[_Asked, ...]
    header: str = ""
    when: frozendict[str, str] | None = None
    notes: tuple[str, ...] = ()


_SPEC = TypeAdapter(Annotated[tuple[_Ask, ...], Field(min_length=1)])

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MARKDOWN]


def _escaped(text: str, /) -> str:
    return re.sub(r"([\\`*_\[\]~<>|#])", r"\\\1", text)


def _spanned(text: str, /) -> str:
    run = "`" * (max(map(len, re.findall(r"`+", text)), default=0) + 1)
    pad = " " * (text.startswith("`") or text.endswith("`"))
    return f"{run}{pad}{text}{pad}{run}"


def _fenced(info: str, lines: Iterable[str], /) -> str:
    held = "\n".join(lines)
    fence = "`" * max(3, max(map(len, re.findall(r"`+", held)), default=0) + 1)
    return f"{fence}{info}\n{held}\n{fence}"


def _fences(markdown: str, /) -> dict[int, str | None]:
    return {
        n: None if n in {start, end - 1} else token.info.strip()
        for token in _MARKDOWN.parse(markdown)
        if token.type == "fence" and token.map is not None
        for start, end in (token.map,)
        for n in range(start, end)
    }


def _height(line: str, width: int, /) -> int:
    rows, used = 1, 0
    for index, word in enumerate(line.split(" ")):
        size = wcwidth.width(word)
        if index:
            rows, used = (rows + 1, 1) if used >= width else (rows, used + 1)
        if size > width:
            if (size - 1) // width < 1 + (size - (width - used) - 1) // width:
                rows, used = rows + 1, 0
            for cells in map(wcwidth.width, word):
                wraps = used + cells > width
                rows, used = rows + wraps, cells + used * (not wraps)
        else:
            rows, used = (rows + 1, size) if used + size > width and used and size else (rows, used + size)
    return rows


def _extent(markdown: str, width: int, /) -> tuple[int, int]:
    fences = _fences(markdown)
    lines = [(fences.get(n), line if n in fences else _flat(line)) for n, line in enumerate(markdown.split("\n")) if fences.get(n, "") is not None]
    shown = lines[: next((end for end in range(len(lines), 0, -1) if lines[end - 1][1].strip()), 0)]
    return sum(_height(line, width) for _, line in shown), max((wcwidth.width(line) for info, line in shown if info in {"", "text"} or (info is None and line.startswith("|"))), default=0)


# --- [CONTENT]


def _shell(*words: str) -> str:
    return shlex.join(words)


def _git(repo: Path, /, *arguments: str) -> str:
    try:
        return subprocess.run(("git", "-C", repo, *arguments), capture_output=True, check=True).stdout.decode(errors="surrogateescape")
    except subprocess.CalledProcessError as error:
        raise _refused("git", command=_shell("git", *arguments), cause=error.stderr.decode(errors="replace").strip()) from None


def _ends(repo: Path, revision: str | None, /) -> tuple[str, ...]:
    if revision is None:
        try:
            return (_git(repo, "rev-parse", "--verify", "@{upstream}").strip(),)
        except PydanticCustomError:
            return (_git(repo, "rev-parse", "--verify", "HEAD").strip(),)
    match sorted(_git(repo, "rev-parse", "--revs-only", "--end-of-options", revision).split(), key=lambda line: line.startswith("^")):
        case [tip, base] if base.startswith("^"):
            return base[1:], tip
        case [tip] if not tip.startswith("^"):
            return next(iter(_git(repo, "rev-parse", "--revs-only", f"{tip}^").split()), None) or _git(repo, "hash-object", "-t", "tree", os.devnull).strip(), tip
        case ends:
            raise _refused("range", range=revision, revisions=len(ends))


def _diff(*options: str) -> tuple[str, ...]:
    return ("diff", "--no-color", "--no-ext-diff", *options, "--end-of-options")


def _authored(text: str, /) -> str:
    source = _clean(text).expandtabs().strip("\n")
    for token in _MARKDOWN.parse(source):
        held = {token.type, *(child.type for child in token.children or ())} & {"html_block", "html_inline", "image"}
        if held or _EMOJI.search(token.content) or (token.type == "fence" and token.info.strip().lower() == "mermaid"):
            raise _refused("markdown_source", source=" ".join(held) or token.content)
    return mdformat.text(source, options={"wrap": "no"}, extensions={"gfm"}).rstrip("\n")


def _merged(span: tuple[bool, str, str], /) -> str:
    same, gone, came = span
    if same:
        return _escaped(gone)
    edge = came or gone
    marks = " ".join(f"{mark}{_escaped(text.strip())}{mark}" for mark, text in (("~~", gone), ("**", came)) if text.strip())
    return f"{' ' * edge[:1].isspace()}{marks}{' ' * edge[-1:].isspace()}"


def _paired(old: str, new: str, box: _Box, /, *, markdown: bool) -> tuple[tuple[bool, str], ...]:
    before, after = re.findall(r"\s+|\S+", old), re.findall(r"\s+|\S+", new)
    codes = difflib.SequenceMatcher(None, before, after, autojunk=False).get_opcodes()
    spans = [(tag == "equal", "".join(before[start:stop]), "".join(after[first:last])) for tag, start, stop, first, last in codes]
    changed = sum(max(len(gone), len(came)) for same, gone, came in spans if not same)
    if box.fits(f"-{old}", f"+{new}") or changed > 0.4 * max(len(old), len(new)):
        return (True, f"-{old}"), (True, f"+{new}")
    if markdown:
        return ((False, f"◆ {''.join(map(_merged, spans))}"),)
    line = ""
    for words in range(4, -1, -1):
        line = "~"
        for n, (same, gone, came) in enumerate(spans):
            head, tail, kept = words * (n > 0), words * (n < len(spans) - 1), gone.split()
            if not same:
                line += "".join(f"{opening}{text}{closing}" for opening, text, closing in (("[-", gone, "-]"), ("{+", came, "+}")) if text)
            elif len(kept) <= head + tail + 2:
                line += gone
            else:
                line += f"{' ' * gone[:1].isspace()}{' '.join((*kept[:head], '…', *kept[len(kept) - tail :]))}{' ' * gone[-1:].isspace()}"
        if box.fits(line):
            break
    return ((True, line),)


def _lexer(path: str, /) -> str | None:
    try:
        lexer = get_lexer_for_filename(Path(path).name)
    except ClassNotFound:
        return "text"
    return None if isinstance(lexer, MarkdownLexer) else next(iter(lexer.aliases), "text")


def _patched(text: str, source: _Row | None, box: _Box, /) -> tuple[_Block, ...]:
    patch = unidiff.PatchSet(_clean(text))
    files = [file for file in patch if file]
    if not files:
        raise _refused("diff_empty")
    pieces: list[str] = []
    for file, n, hunk in ((each, n, hunk) for each in files for n, hunk in enumerate(each)):
        runs = [
            (kind, [line.value.rstrip("\n").expandtabs() for line in lines]) for kind, lines in groupby((line for line in hunk if line.line_type in {" ", "-", "+"}), key=lambda line: line.line_type)
        ]
        paired = {n for n, ((kind, gone), (later, came)) in enumerate(pairwise(runs)) if (kind, later) == ("-", "+") and len(gone) == len(came)}
        head = f"@@ -{hunk.source_start},{hunk.source_length} +{hunk.target_start},{hunk.target_length} @@"
        context = f" {title}" if (title := hunk.section_header.strip()) else ""
        clipped = context if box.fits(head + context) else f"{wcwidth.clip(context, 0, max(0, box.width - wcwidth.width(head) - 1))}…"
        body = [(True, head + clipped)]
        for index, (kind, values) in ((index, run) for index, run in enumerate(runs) if index - 1 not in paired):
            if index in paired:
                body += (*_paired(old, new, box, markdown=_lexer(file.path) is None) for old, new in zip(values, runs[index + 1][1], strict=True))
            else:
                body += ((True, f"{kind}{value}") for value in values)
        drawn = "\n\n".join(_fenced("diff", (text for _, text in group)) if inside else "\n".join(text for _, text in group) for inside, group in groupby(body, key=lambda item: item[0]))
        pieces.append(f"{f'▸ {_spanned(file.path)} · +{file.added} \N{MINUS SIGN}{file.removed}\n\n' if len(files) > 1 and n == 0 else ''}{drawn}")
    named = _spanned(files[0].path) if len(files) == 1 else f"{len(files)} files"
    return f"{named} · +{patch.added} \N{MINUS SIGN}{patch.removed}", _Cut(pieces=tuple(pieces), noun="hunks", source=source)


def _leaves(tree: object, prefix: str = "", /) -> Iterator[_Row]:
    for key, value in tree.items() if isinstance(tree, dict) else ():
        if isinstance(value, dict):
            yield from _leaves(value, f"{prefix}{key}.")
        else:
            text = f"[{', '.join(map(str, value))}]" if isinstance(value, list) else str(value)
            yield f"{prefix}{key}", " ".join(_flat(_clean(text).expandtabs()).split())


def _decoded(path: Path, source: _Row, raw: bytes, /) -> _Document | None:
    try:
        text = _clean(raw.decode()).expandtabs()
    except UnicodeDecodeError:
        return None
    if b"\0" in raw:
        return None
    if (fence := _lexer(path.name)) is not None:
        return _Document(path=path, body=_Cut(pieces=tuple(text.strip("\n").splitlines()), noun="lines", source=source, fence=fence))
    tokens = MarkdownIt("commonmark").enable(["table", "strikethrough"]).use(front_matter_plugin).parse(text)
    children = [child for token in tokens for child in token.children or ()]
    links = [str(child.attrs.get("href", "")).partition("#")[0] for child in children if child.type == "link_open"]
    lines = text.split("\n")
    return _Document(
        path=path,
        body=_Cut(
            pieces=tuple("\n".join(lines[slice(*token.map)]).strip("\n") for token in tokens if token.map is not None and token.level == 0 and token.nesting >= 0 and token.type != "front_matter"),
            noun="blocks",
            source=source,
        ),
        leaves=tuple(leaf for token in tokens if token.type == "front_matter" for leaf in _leaves(YAML(typ="base").load(token.content))),
        paths=frozenset(os.path.normpath(path.parent / link) for link in links if link and "://" not in link),
        names=frozenset(name.strip() for child in children if child.type == "text" for name in re.findall(r"\[\[([^\[\]|#\n]+)[^\[\]\n]*\]\]", child.content)),
    )


def _records(records: tuple[frozendict[str, str], ...], box: _Box, /) -> _Block:
    keys = tuple(records[0])
    if len(records) > 1 and all(tuple(record) == keys for record in records):
        rows = (keys, ("---",) * len(keys), *(map(_escaped, record.values()) for record in records))
        head, rule, *body = mdformat.text("\n".join(f"| {' | '.join(row)} |" for row in rows), extensions={"gfm"}).rstrip("\n").split("\n")
        if box.fits(head):
            return _Cut(pieces=tuple(body), noun="records", head=(head, rule))
    return _Rows(tuple((next(iter(record.values())), tuple(record.items())[1:]) for record in records), "records")


def _shown(show: _Show | None, box: _Box, /) -> tuple[_Block, ...]:
    match show:
        case _Show(text=str(text)):
            return (_authored(text),)
        case _Show(fields=frozendict() as fields):
            return (_Rows((("", tuple(fields.items())),), "rows"),)
        case _Show(records=tuple(records)):
            return (_records(records, box),)
        case _Show(steps=tuple(steps)):
            arrow, widest = "──▶", max(map(wcwidth.width, steps))
            boxes = [(f"┌{'─' * (width + 2)}┐", f"│ {step} │", f"└{'─' * (width + 2)}┘") for step in steps for width in (wcwidth.width(step),)]
            across = [gap.join(row) for gap, row in zip(("   ", arrow, "   "), zip(*boxes, strict=True), strict=True)]
            stacked = [f"┌{'─' * (widest + 2)}┐\n│ {wcwidth.ljust(step, widest)} │\n└{'─' * (widest + 2)}┘" for step in steps]
            return (_fenced("text", across if box.fits(across[1]) else (f"\n{' ' * (widest // 2 + 2)}▼\n".join(stacked),)),)
        case _Show(diff=_Pair(path=path, before=before, after=after)):
            return _patched("\n".join(difflib.unified_diff(before.splitlines(), after.splitlines(), f"a/{path}", f"b/{path}", n=1, lineterm="")), None, box)
        case _Show(git=_Range(repo=repo, range=revision, paths=paths)):
            command = _shell("git", "diff", revision, *(("--", *paths) if paths else ()))
            return _patched(_git(repo, *_diff("--unified=1", "--relative"), *_ends(repo, revision), "--", *paths), (command, command), box)
        case _Show(file=Path() as path):
            raw = path.read_bytes()
            document = _decoded(path, (str(path), str(path.resolve())), raw)
            if document is None:
                return (f"{_spanned(path.name)} · binary, {len(raw)} bytes",)
            leaves = (_Rows((("", document.leaves),)),) if document.leaves else ()
            return f"{_spanned(path.name)} · {document.body.size} {document.body.noun}", *leaves, document.body
        case _:
            return ()


def _reversed(show: _Show, /) -> str:
    match show:
        case _Show(git=_Range(repo=repo, range=revision, paths=paths)):
            shown = _shell("git", "-C", str(repo), *_diff("--binary"), *_ends(repo, revision), "--", *paths)
            return f"{shown} | {_shell('git', '-C', _git(repo, 'rev-parse', '--show-toplevel').strip(), 'apply', '-R', '--index')}"
        case _:
            return ""


# --- [CHANGES]


def _made(folder: Path, /) -> tuple[str, ...]:
    return () if folder.is_dir() else (_shell("mkdir", "-p", "--", str(folder)),)


def _commands(ask: _Changes, ends: tuple[str, ...], change: _Change, path: str, /) -> tuple[str, str]:
    tree = ask.changes / path
    git = partial(_shell, "git", "-C", str(ask.changes))
    match ask.into, change:
        case Path() as into, _Change.ADDED:
            return " && ".join((*_made((into / path).parent), _shell("cp", "--", str(tree), str(into / path)))), ""
        case Path() as into, _Change.MODIFIED:
            return f"{git(*_diff('--relative'), *ends, '--', path)} | {_shell('git', '-C', str(into), 'apply')}", ""
        case Path() as into, _Change.DELETED:
            return _shell("rm", "--", str(into / path)), ""
        case None, _Change.ADDED:
            return "", f"{git('rm', '-q', '--cached', '--ignore-unmatch', '--', path)} && {_shell('rm', '-f', '--', str(tree))}"
        case _:
            return "", " && ".join((*_made(tree.parent), f"{git('show', f'{ends[0]}:./{path}')} > {shlex.quote(str(tree))}", git("add", "--", path)))


def _together(ask: _Changes, ends: tuple[str, ...], header: str, members: tuple[_Document, ...], /) -> tuple[_Asked, _Asked]:
    files = f"{len(members)} new {f'{ask.noun} files' if ask.noun != 'file' else 'files'}"
    linked = f"{files} linked by {members[0].path.as_posix()}"
    _, (approve, _), (decline, _) = ask.verdicts[_Change.ADDED]
    commands = [_commands(ask, ends, _Change.ADDED, document.path.as_posix()) for document in members]
    approving, declining = (" && ".join(filter(None, runs)) for runs in zip(*commands, strict=True))
    offers = (
        _Offer(f"{approve} all", f"{approve}s all {len(members)} files", recommended=True, runs=approving),
        _Offer(_PICK, "Opens one checkbox per file"),
        _Offer(f"{decline} all", "Writes nothing" if ask.into is not None else f"Removes all {len(members)} files", runs=declining),
    )
    blocks = (_Rows(((document.path.as_posix(), document.rows(ask.keys)),)) for document in members)
    shared = (f"{files} · linked by {_spanned(members[0].path.as_posix())}", *(*pair for pair in zip(blocks, (document.body for document in members), strict=True)))
    picks = tuple(
        _Offer(document.path.as_posix(), " · ".join(value for _, value in document.rows(ask.keys)) or document.path.name, runs=approval or decline)
        for document, (approval, decline) in zip(members, commands, strict=True)
    )
    asked = _Asked(question=f"{approve} {linked}?", header=header, offers=offers, shared=shared)
    return asked, _Asked(question=f"{approve if ask.into is not None else decline} which of the {linked}?", header="Pick", offers=picks, multiple=True, after=(asked.question, _PICK))


def _numbered(word: str, index: int, count: int, /) -> str:
    suffix = f" {index}/{count}" if count > 1 else ""
    return f"{word[: _HEADER_CHARACTERS - len(suffix)].rstrip()}{suffix}"


def _changed(ask: _Changes, box: _Box, /) -> _Built:
    ends = _ends(ask.changes, ask.range)
    status = _git(ask.changes, "diff", "--name-status", "-z", "--no-renames", "--relative", "--diff-filter=AMTD", "--end-of-options", *ends, "--", *ask.paths).split("\0")
    untracked = _git(ask.changes, "ls-files", "-z", "--others", "--exclude-standard", "--", *ask.paths).split("\0") if ask.range is None else ()
    listed = sorted({*((_Change(code.replace("T", "M")), path) for code, path in batched(status[:-1], 2, strict=True)), *((_Change.ADDED, path) for path in untracked if path)})
    reads: list[tuple[_Change, str, _Document | None, int]] = []
    for change, path in listed:
        revision = ends[0] if change is _Change.DELETED else next(iter(ends[1:]), None)
        raw = (ask.changes / path).read_bytes() if revision is None else _git(ask.changes, "show", f"{revision}:./{path}").encode(errors="surrogateescape")
        source = str((ask.changes / path).resolve()) if revision is None else f"git show {revision[:9]}:{path}"
        reads.append((change, path, _decoded(Path(path), (path, source), raw), len(raw)))
    files = [(change, document) for change, _, document, _ in reads if document is not None]
    added = [document for change, document in files if ask.group and change is _Change.ADDED]
    paths = {document.path.as_posix(): n for n, document in enumerate(added)}
    named = {
        (n, name): [other for other, _ in found if added[other].path.parent == document.path.parent] or [other for other, _ in found]
        for n, document in enumerate(added)
        for name in sorted(document.names)
        if (found := [(other, target) for other, target in enumerate(added) if name in {target.path.stem, target.path.with_suffix("").as_posix()}])
    }
    links = [*((n, paths[link]) for n, document in enumerate(added) for link in document.paths & paths.keys()), *((n, found[0]) for (n, _), found in named.items() if len(found) == 1)]
    edges = [edge for edge in links if edge[0] != edge[1]]
    linking, linked = Counter(start for start, _ in edges), Counter(end for _, end in edges)
    merged = lambda groups, edge: [*(group for group in groups if group.isdisjoint(edge)), frozenset[int]().union(*(group for group in groups if not group.isdisjoint(edge)))]
    components = reduce(merged, edges, [frozenset({n}) for n in range(len(added))])
    trials: list[tuple[tuple[_Document, ...], str]] = []
    for component in sorted(sorted(component, key=lambda n: (-linking[n], -linked[n], added[n].path)) for component in components if len(component) > 1):
        members = tuple(added[n] for n in component)
        asked = _together(ask, ends, "", members)[0]
        question, cards, cuts, _ = _cards(asked, _forms((asked,))[0], box)
        trials.append((members, next(iter(cuts), _hidden(box, question, cards, multi=len(files) > 1)[1])))
    kept = [members for members, reason in trials if not reason]
    grouped = {document.path for members in kept for document in members}
    loose = sorted(((change, document) for change, document in files if document.path not in grouped), key=lambda item: (tuple(_Change).index(item[0]), item[1].path))
    headers = [_numbered(ask.noun.capitalize(), n, len(kept) + len(loose)) for n in range(1, len(kept) + len(loose) + 1)]
    steps = [*_together(ask, ends, header, members) for header, members in zip(headers, kept, strict=False)]
    for header, (change, document) in zip(headers[len(kept) :], loose, strict=True):
        path = document.path.as_posix()
        rows = (_Rows((("", leaves),)),) if (leaves := document.rows(ask.keys)) else ()
        question, (approve, does), (decline, undone) = ask.verdicts[change]
        approving, declining = _commands(ask, ends, change, path)
        command = _shell("git", "diff", *(end[:9] for end in ends), "--", path)
        shared = (
            (*rows, *_patched(_git(ask.changes, *_diff("--unified=1", "--relative"), *ends, "--", path), (command, command), box))
            if change is _Change.MODIFIED
            else (f"{_spanned(path)} · {'new' if change is _Change.ADDED else 'deleted'} {ask.noun}", *rows, document.body)
        )
        offers = (_Offer(approve, does, recommended=True, runs=approving), _Offer(decline, undone, runs=declining))
        steps.append(_Asked(question=question.format(noun=ask.noun, path=path, range=ask.range), header=header, offers=offers, shared=shared))
    return _Built(
        steps=tuple(steps),
        notes=(
            *(f"{_quoted(path)}: skipped, binary {size} bytes" for _, path, document, size in reads if document is None),
            *(f"keys: {_quoted(key)} names no front matter leaf" for key in ask.keys if files and not any(document.rows((key,)) for _, document in files)),
            *(f"{_quoted(added[n].path.as_posix())}: link {_quoted(name)} matches {len(found)} files" for (n, name), found in named.items() if len(found) > 1),
            *(f"{_quoted(members[0].path.as_posix())}: group split, {reason}" for members, reason in trials if reason),
            *(() if reads else (f"{_quoted(ask.changes)}: no changes",)),
        ),
    )


# --- [PREVIEWS]


def _forms(asked: Iterable[_Asked], /) -> tuple[frozenset[str], tuple[str, ...]]:
    rows = [row for step in asked for offer in step.offers for block in (*offer.blocks, *step.shared) if isinstance(block, _Rows) for _, section in block.sections for row in section]
    keys = dict.fromkeys(key for key, _ in rows if not re.fullmatch(r"[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*", key))
    values = {key: (value, hit[0]) for key, value in reversed(rows) if key not in keys and (hit := re.search(r"(?i)\bon|off|true|false|yes|no\b|[;#\"']", value))}
    return frozenset((*keys, *values)), (
        *(f"code rows {_quoted(key)}: key outside ini keys" for key in keys),
        *(f"code rows {_quoted(key)}: value {_quoted(value)} holds ini token {_quoted(token)}" for key, (value, token) in values.items()),
    )


def _ini(rows: Iterable[_Row], width: int, /) -> Iterator[str]:
    return (f"{wcwidth.ljust(key, width)} = {value}" for key, value in rows)


def _section(title: str, rows: tuple[_Row, ...], code: frozenset[str] | None, /) -> str:
    width = max((wcwidth.width(key) for key, _ in rows), default=0)
    if code is None:
        return "\n".join((*((f"{title}:",) if title else ()), *_ini(rows, width)))
    if code.isdisjoint(key for key, _ in rows):
        return "\n".join((*((f"[{title}]",) if title else ()), *_ini(rows, width)))
    spans = (f"{_spanned(key)}{' ' * (width - wcwidth.width(key))} = {_escaped(value)}" for key, value in rows if key in code)
    plain = [row for row in rows if row[0] not in code]
    return "\n".join((*((f"**{_escaped(title)}**",) if title else ()), *spans, *((_fenced("ini", _ini(plain, width)),) if plain else ())))


def _shares(blocks: tuple[_Block, ...], kept: int, /) -> Iterator[tuple[_Block, int]]:
    sizes = [0 if isinstance(block, str) else block.size for block in blocks]
    return ((block, min(size, max(0, kept - start))) for block, size, start in zip(blocks, sizes, accumulate(sizes, initial=0), strict=False))


def _drawn(blocks: tuple[_Block, ...], code: frozenset[str] | None, kept: int, /) -> str:
    parts: list[str] = []
    for block, share in _shares(blocks, kept):
        source: _Row | None
        match block:
            case str():
                text, size, noun, source = block, 0, "", None
            case _Rows(sections=sections, noun=noun, size=size):
                cut = [(title, rows if title or not noun else rows[:share]) for title, rows in (sections[:share] if noun and sections[0][0] else sections)]
                drawn = [(_section(title, rows, code), code is not None and code.isdisjoint(key for key, _ in rows)) for title, rows in cut if title or rows]
                whole = bool(drawn) and all(ini for _, ini in drawn)
                text = "\n\n".join(_fenced("ini", (text,)) if ini and not whole else text for text, ini in drawn)
                text, source = _fenced("ini", (text,)) if whole else text, None
            case _Cut(pieces=pieces, head=head, fence=fence, size=size, noun=noun, source=source):
                body = ("\n" if head or fence is not None else "\n\n").join((*head, *pieces[:share]))
                text = _fenced(fence, (body,)) if fence is not None and body else body
        parts += (text, f"✂ {size - share} of {size} {noun} cut{f' · full: {_spanned(source[0])}' if source is not None else ''}" if share < size else "")
    return "\n\n".join(filter(None, parts))


def _fit(blocks: tuple[_Block, ...], code: frozenset[str] | None, room: int, /) -> tuple[str, list[str]]:
    total = sum(share for _, share in _shares(blocks, sys.maxsize))

    def over(kept: int, /) -> bool:
        return _units(_drawn(blocks, code, kept)) > room

    kept = bisect_left(range(1, total), x=True, key=over) if over(total) else total
    cuts = [
        f"cut {block.size - share} of {block.size} {block.noun}{f', full {block.source[1]}' if isinstance(block, _Cut) and block.source is not None else ''}"
        for block, share in _shares(blocks, kept)
        if not isinstance(block, str) and share < block.size
    ]
    return _drawn(blocks, code, kept), cuts


def _hidden(box: _Box, question: str, cards: Iterable[str], /, *, multi: bool) -> tuple[int, str]:
    room = box.height(question, multi=multi)
    tallest = max((_extent(card, box.width)[0] for card in cards), default=0)
    return (tallest - room + 1, f"hidden {tallest - room + 1} of {tallest} lines, rows {room}") if tallest > room else (0, "")


def _cards(asked: _Asked, code: frozenset[str], box: _Box, /) -> tuple[str, list[str], list[str], list[list[str]]]:
    if not box.previews:
        text, cuts = _fit((*asked.shared, *(*(f"{offer.name}:", *offer.show) for offer in asked.offers if offer.show)), None, _PREVIEW_UNITS)
        fences = _fences(text)
        body = "\n".join(line for n, line in enumerate(text.split("\n")) if fences.get(n, "") is not None)
        return "\n\n".join(filter(None, (asked.question, body))), [], cuts, []
    previewed = not asked.multiple and (asked.shared or any(offer.show or offer.facts for offer in asked.offers))
    owns = [offer.blocks for offer in asked.offers] if previewed else []
    shared, cuts = _fit(asked.shared, code, _PREVIEW_UNITS - max((_units(_drawn(blocks, code, sys.maxsize)) + 2 for blocks in owns), default=0))
    fitted = [_fit(blocks, code, _PREVIEW_UNITS - _units(shared) - 2 * bool(shared)) for blocks in owns]
    cards = ["\n\n".join(filter(None, (text, shared))) for text, _ in fitted]
    if box.webview:
        parted = [(card, *card.partition("\n")) for card in cards]
        cards = [card if re.search(r"(?m)^ {0,3}`{3,}[^`]*$", card) else "\n\n".join(filter(None, (_fenced("text", (_line(head),)), rest.lstrip("\n")))) for card, head, _, rest in parted]
    return asked.question, cards, cuts, [cuts for _, cuts in fitted]


def _rendered(asked: _Asked, code: frozenset[str], box: _Box, /, *, multi: bool) -> tuple[dict[str, object], tuple[str, ...]]:
    question, cards, cuts, owned = _cards(asked, code, box)
    if any(map(_WITHHELD.search, cards)):
        raise _refused("preview_withheld", header=asked.header)
    if (most := max(map(_units, cards), default=0)) > _PREVIEW_UNITS:
        raise _refused("preview_units", header=asked.header, units=most, limit=_PREVIEW_UNITS, route="artifact page the question links")

    def routed(lines: int, /) -> str:
        return f"{question} Enlarge the pane to show {lines} hidden lines." if lines else question

    lines, hidden = _hidden(box, routed(_hidden(box, question, cards, multi=multi)[0]), cards, multi=multi)
    widths = [(offer.label, cells) for offer, card in zip(asked.offers, cards, strict=False) if (cells := _extent(card, box.width)[1]) > box.width]
    alike = len(widths) == len(cards) and len({cells for _, cells in widths}) == 1
    previews = ({"preview": card} for card in cards) if cards else ({} for _ in asked.offers)
    described = [" · ".join((offer.does, *(f"{key} {value}" for key, value in offer.facts if not box.previews))) for offer in asked.offers]
    wire = {
        "question": routed(lines),
        "header": asked.header,
        "options": [{"label": offer.label, "description": does, **preview} for offer, does, preview in zip(asked.offers, described, previews, strict=True)],
        **({"multiSelect": True} if asked.multiple else {}),
    }
    return wire, (
        *(f"{asked.header}: {cut}" for cut in cuts),
        *(f"{asked.header} {_quoted(offer.label)}: {cut}" for offer, cuts in zip(asked.offers, owned, strict=False) for cut in cuts),
        *((f"{asked.header}: {hidden}",) if hidden else ()),
        *(f"{asked.header}{'' if alike else f' {_quoted(label)}'}: wide {cells} cells, box {box.width}" for label, cells in widths[: 1 if alike else None]),
        *(f"{asked.header} {_quoted(offer.label)}: runs {offer.runs}" for offer in asked.offers if offer.runs),
    )


# --- [ASKS]


def _paged(question: str, header: str, offers: tuple[_Offer, ...], shared: tuple[_Block, ...] = (), /) -> tuple[_Asked, ...]:
    page, count = _OPTIONS - 1, len(offers)
    bounds = [*pairwise((*range(0, math.ceil(max(0, count - _OPTIONS) / page) * page + 1, page), count))]
    spans = [f"options {start + 1} to {end} of {count}" if end - start > 1 else f"option {end} of {count}" for start, end in bounds]
    titles = [question, *(f"{question} ({span})" for span in spans[1:])]
    return tuple(
        _Asked(
            question=title, header=header, offers=(*offers[start:end], *(_Offer(_NEXT, f"Shows {span}") for span in spans[n + 1 : n + 2])), shared=shared, after=(titles[n - 1], _NEXT) if n else None
        )
        for n, (title, (start, end)) in enumerate(zip(titles, bounds, strict=True))
    )


def _ranked(recommended: str | None, offers: Iterable[_Offer], /) -> tuple[_Offer, ...]:
    first, *rest = sorted((replace(offer, recommended=offer.name == recommended) for offer in offers), key=lambda offer: not offer.recommended)
    if recommended is not None and not first.recommended:
        raise _refused("recommended_unknown", label=recommended)
    if (cells := wcwidth.width(first.label)) > _LABEL_CELLS:
        raise _refused("label_cells", label=first.label, cells=cells, limit=_LABEL_CELLS)
    return (first, *rest)


def _built(asks: Iterable[_Ask], box: _Box, /) -> list[_Built]:
    built: list[_Built] = []
    faults: list[InitErrorDetails] = []
    for n, ask in enumerate(asks):
        try:
            match ask:
                case _Changes():
                    built.append(_changed(ask, box))
                    continue
                case _Select(select=question, header=header, options=options):
                    offers, count = list(starmap(_Offer, options.items())), math.ceil(len(options) / _OPTIONS)
                    bounds = enumerate(pairwise(len(offers) * n // count for n in range(count + 1)), 1)
                    steps = tuple(
                        _Asked(question=f"{question} ({n} of {count})" if count > 1 else question, header=_numbered(header, n, count), offers=tuple(offers[start:end]), multiple=True)
                        for n, (start, end) in bounds
                    )
                case _Decide(decide=question, header=header, options=options):
                    offers = (_Offer(name, detail.does, tuple(detail.facts.items()), _shown(detail.show, box)) for name, detail in options.items())
                    steps = _paged(question, header, _ranked(ask.recommended, offers), _shown(ask.show, box))
                case _Consent(consent=question, header=header, facts=facts):
                    offers = starmap(_Offer, (ask.action | ask.safe).items())
                    steps = _paged(question, header, _ranked(ask.recommended, offers), (*((_Rows((("", tuple(facts.items())),)),) if facts else ()), *_shown(ask.show, box)))
                case _Review(review=question, header=header, choices=choices, show=show):
                    reverting = "" if ask.actions is not None else _reversed(show)
                    offers = (_Offer(name, does, runs=reverting if n else "") for n, (name, does) in enumerate(choices.items()))
                    steps = _paged(question, header, _ranked(ask.recommended or next(iter(choices)), offers), _shown(show, box))
            built.append(_Built(steps=steps, header=header, when=ask.when))
        except PydanticCustomError as error:
            faults.append(InitErrorDetails(type=error, loc=(n,), input=None))
    if faults:
        raise ValidationError.from_exception_data("spec", faults)
    return built


def _batches(asks: Iterable[_Built], /) -> Iterator[tuple[tuple[str, str] | None, tuple[_Asked, ...]]]:
    headed: dict[str, _Built] = {}
    batches: dict[tuple[str, str] | None, list[_Asked]] = {None: []}
    for ask in asks:
        gate = None
        for header, label in (ask.when or {}).items():
            if header not in headed:
                raise _refused("when_unknown", header=header)
            if headed[header].steps[0].multiple:
                raise _refused("when_multiple", header=header)
            gate = next(((step.question, offer.label) for step in headed[header].steps for offer in step.offers if offer.name == label), None)
            if gate is None:
                raise _refused("when_label", header=header, label=label)
        if ask.header in headed:
            raise _refused("header_repeated", header=ask.header)
        if ask.header:
            headed[ask.header] = ask
        for step in ask.steps:
            batches.setdefault(step.after or gate, []).append(step)
    for text in (text for text, held in Counter(step.question for steps in batches.values() for step in steps).items() if held > 1):
        raise _refused("question_repeated", question=text)
    for after, batch in ((after, batch) for after, steps in batches.items() for batch in batched(steps, _OPTIONS, strict=False)):
        for header in (header for header, held in Counter(step.header for step in batch).items() if held > 1):
            raise _refused("header_repeated", header=header)
        yield after, batch


# --- [COMPOSITION] ----------------------------------------------------------------------


def ask(spec: Annotated[StdioPath, cyclopts.Parameter(allow_leading_hyphen=True)], /, *, plain: bool = False) -> int:
    """Print one AskUserQuestion input per line in calling order, and report rows on stderr.

    Args:
        spec: YAML or JSON spec, `-` for stdin.
        plain: Drop previews.

    Returns:
        1 for a refused spec, else 0.
    """
    box = _Box.of(plain=plain)
    calls: list[dict[str, object]] = []
    rows: list[str] = []
    titles: dict[str, str] = {}
    try:
        built = _built(_SPEC.validate_python(YAML(typ="base").load(spec.read_text(encoding="utf-8"))), box)
        for after, batch in _batches(built):
            code, why = _forms(batch)
            rendered = [_rendered(step, code, box, multi=len(batch) > 1) for step in batch]
            calls.append({"questions": [wire for wire, _ in rendered]})
            titles |= {step.question: str(wire["question"]).partition("\n")[0] for step, (wire, _) in zip(batch, rendered, strict=True)}
            rows += (*((f"call {len(calls)}: after {_quoted(titles[after[0]])} answers {_quoted(after[1])}",) if after is not None else ()), *why, *(*held for _, held in rendered))
        rows += (*each.notes for each in built)
    except (OSError, YAMLError) as error:
        sys.stderr.write(f"ask: refused\n  spec: {type(error).__name__}, {' '.join(str(error).split())}\n")
        return 1
    except PydanticCustomError as error:
        sys.stderr.write(f"ask: refused\n  spec: {_fact(error.type, error.context)}\n")
        return 1
    except ValidationError as error:
        details = error.errors(include_url=False, include_input=False)
        faults = [detail for detail in details if not any(other["loc"] != detail["loc"] and other["loc"][: len(detail["loc"])] == detail["loc"] for other in details)]
        sys.stderr.write("ask: refused\n")
        sys.stderr.writelines(f"  {'.'.join(str(part) for part, _ in groupby(fault['loc']) if part != '[key]') or 'spec'}: {_fact(fault['type'], fault.get('ctx'))}\n" for fault in faults)
        return 1
    sys.stdout.buffer.writelines(msgspec.json.encode(call) + b"\n" for call in calls)
    if not box.previews:
        rows.append(f"previews: none, {'flag --plain' if plain else f'host {os.environ["CLAUDE_CODE_ENTRYPOINT"]}'}")
    if len(calls) != 1 or rows:
        sys.stderr.writelines((f"ask: calls {len(calls)}\n", *(f"  {row}\n" for row in rows)))
    return 0


if __name__ == "__main__":
    cyclopts.run(ask)
