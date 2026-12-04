#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["cyclopts", "markdown-it-py", "mdit-py-plugins", "msgspec", "pyyaml"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Validates memory files, regenerates MEMORY.md from their descriptions, and commits the folder."""

from collections import Counter
import glob
from itertools import accumulate, groupby, takewhile
import os
from pathlib import Path
import re
import subprocess
import sys
from typing import Annotated, Literal
lazy from collections.abc import Iterator, Mapping
lazy import tempfile
lazy import textwrap

import cyclopts
from markdown_it import MarkdownIt
from markdown_it.token import Token
from mdit_py_plugins.front_matter import front_matter_plugin
import msgspec
import yaml
from yaml.cyaml import CSafeLoader

# --- [TYPES] ----------------------------------------------------------------------------

type _Text = Annotated[str, msgspec.Meta(pattern=r"\S")]
type _Program = Annotated[str, msgspec.Meta(pattern=r"^[^\s-]\S*(?: \S+)*$")]

# --- [CONSTANTS] ------------------------------------------------------------------------

_BLOCKS = MarkdownIt("commonmark").disable(["inline", "text_join"]).use(front_matter_plugin)
_INLINE = MarkdownIt("commonmark").disable("text_join")

# --- [MODELS] ---------------------------------------------------------------------------


class _Tool(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    name: Annotated[str, msgspec.Meta(pattern=r"^mcp__\S+$")]
    input: frozendict[str, tuple[_Text, ...]] = frozendict()


class _Refusal(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    programs: tuple[_Program, ...] = ()
    tools: tuple[_Tool, ...] = ()


class _Triggers(_Refusal, frozen=True):
    paths: tuple[Annotated[str, msgspec.Meta(pattern=r"^[^{}\s]+$")], ...] = ()
    output: tuple[_Text, ...] = ()
    refuse: _Refusal = _Refusal()


class _Metadata(msgspec.Struct, frozen=True):
    type: Literal["user", "feedback", "project", "reference"]


class _Frontmatter(msgspec.Struct, frozen=True):
    name: str
    description: _Text
    metadata: _Metadata
    triggers: _Triggers = _Triggers()


class _Row(msgspec.Struct, frozen=True, order=True):
    memory: str
    description: str
    file: str
    triggers: _Triggers


class _Finding(msgspec.Struct, frozen=True, order=True):
    path: str
    line: int
    message: str
    blocking: bool = True


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [REPOSITORY]


def _git(folder: Path, /, *args: str) -> str:
    return subprocess.run(("git", "-C", folder, *args), stdout=subprocess.PIPE, check=True, text=True).stdout


# --- [VALIDATION]


def _entry(stems: frozenset[str], listed: Mapping[str, str], top: Path, tracked: tuple[str, ...], path: Path, /) -> tuple[str, tuple[_Finding, ...], str, _Row | None]:
    raw = path.read_bytes()
    blocks = _BLOCKS.parse(raw.decode())
    found = (
        *(
            _Finding(path.name, line, f"link {hit[0]}: no memory file")
            for block in blocks
            if block.type == "inline" and block.map is not None and "[[" in block.content
            for children in (_INLINE.parseInline(block.content)[0].children or (),)
            for line, child in zip(accumulate((child.type in {"softbreak", "hardbreak"} for child in children), initial=block.map[0] + 1), children, strict=False)
            if child.type == "text"
            for hit in re.finditer(r"\[\[([^\[\]]+)\]\]", child.content)
            if hit[1] not in stems
        ),
        *((_Finding(path.name, 1, f"file: {len(raw)} bytes, recall limit 4096", blocking=False),) if len(raw) > 4096 else ()),
    )
    decoded: _Frontmatter | yaml.YAMLError | msgspec.ValidationError | str
    match blocks:
        case [Token(type="front_matter", map=[0, end], content=content), *_] if end <= 30:
            try:
                decoded = msgspec.convert(yaml.load(content, Loader=CSafeLoader), type=_Frontmatter)
            except (yaml.YAMLError, msgspec.ValidationError) as error:
                decoded = error
        case [Token(type="front_matter"), *_]:
            decoded = "past line 30, where the harness stops reading"
        case _:
            decoded = "absent"
    match decoded:
        case _Frontmatter(name=name, description=description, metadata=_Metadata(type=kind), triggers=triggers):
            hook, placed = " ".join(description.split()), tuple(top / Path(pattern).expanduser() for pattern in triggers.paths)
            unreached = tuple(
                f"trigger path {pattern}: no {'path' if Path(pattern).expanduser().is_absolute() else 'tracked file'}"
                for pattern, at in zip(triggers.paths, placed, strict=True)
                if not (
                    Path(*takewhile(lambda part: re.search(r"[*?\[]", part) is None, at.parts)).exists()
                    if Path(pattern).expanduser().is_absolute()
                    else any(map(re.compile(glob.translate(pattern, recursive=True, include_hidden=True)).match, tracked))
                )
            )
            messages = (
                *((f"name: {name}, file stem {path.stem}",) if name != path.stem else ()),
                *(("description: more than one line",) if "\n" in description.strip() else ()),
                *((f"description: {len(hook)} characters, limit 150",) if len(hook) > 150 else ()),
                *unreached,
            )
            row = None if unreached or triggers == _Triggers() else _Row(path.stem, hook, str(path), msgspec.structs.replace(triggers, paths=tuple(map(str, placed))))
            return f"- [{path.stem}]({path.name}) — {hook}", (*(_Finding(path.name, 1, message) for message in messages), *found), kind, row
        case yaml.MarkedYAMLError(problem=str(problem), problem_mark=mark) if mark is not None:
            line, reason = mark.line + 2, problem
        case refused:
            line, reason = 1, str(refused)
    refusal = _Finding(path.name, line, f"frontmatter: {reason}, index line {'kept' if path.stem in listed else 'bare'}")
    return listed.get(path.stem, f"- [{path.stem}]({path.name})"), (refusal, *found), "", None


def _measured(name: str, text: str, /) -> Iterator[_Finding]:
    for size, limit, unit in ((text.strip().count("\n") + 1, 200, "lines"), (len(text.strip().encode("utf-16-le")) // 2, 25_000, "characters")):
        if size * 5 >= limit * 4:
            yield _Finding(name, 1, f"index: {size} {unit}, {f'load limit {limit}' if size > limit else f'compaction from {limit * 4 // 5}'}", blocking=size > limit)


# --- [COMPOSITION] ----------------------------------------------------------------------


def index(memory: Path, root: Path, /, *, table: bool = False) -> int:
    """Validate memory files, regenerate MEMORY.md, and commit the folder, its first run creating the repository.

    Args:
        memory: Memory folder.
        root: Project root relative trigger paths start from.
        table: Write trigger rows on stdout as JSON, and the report on stderr.

    Returns:
        1 when a changed file holds an error, else 0.
    """
    if fresh := not (memory / ".git").exists():
        _git(memory, "init", "-q")
        _git(memory, "config", "commit.gpgsign", "false")
    target = memory / "MEMORY.md"
    previous = "".join(path.read_text(encoding="utf-8") for path in memory.glob(target.name))
    lines = tuple((number, line, re.fullmatch(r"## [^\s#]+|- \[([^\]\n]+)\]\(\1\.md\)(?: — .+)?", line)) for number, line in enumerate(previous.split("\n"), 1) if line.strip())
    listed = frozendict({hit[1]: line for _, line, hit in lines if hit})
    foreign = (_Finding(target.name, number, f"line dropped: {textwrap.shorten(line, 150)}", blocking=False) for number, line, hit in lines if not hit)
    paths = tuple(path for path in memory.glob("[!.]*.md") if path.name != target.name)
    repository = subprocess.run(("git", "-C", root, "rev-parse", "--show-toplevel"), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False, text=True).stdout.strip()
    top, tracked = Path(repository or root), tuple(_git(root, "ls-files", "-z", "--full-name", ":/").split("\0")[:-1]) if repository else ()
    stems = frozenset(path.stem for path in paths)
    read = tuple((path.stem.partition("-")[0], path.stem, *_entry(stems, listed, top, tracked, path)) for path in paths)
    shared, specific = Counter(word for word, *_ in read), frozenset(word for word, *_, kind, _ in read if kind in {"project", "reference"})
    entries = sorted((word if shared[word] > 1 and word in specific else "", stem, line) for word, stem, line, *_ in read)
    text = "\n".join((f"## {field}\n" if field else "") + "".join(f"{line}\n" for *_, line in group) for field, group in groupby(entries, key=lambda entry: entry[0]))
    if written := text != previous:
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=memory, prefix=f".{target.name}.", delete=False) as staged:
            staged.write(text)
        Path(staged.name).replace(target)
    changed = frozenset(entry[3:] for entry in _git(memory, "--no-optional-locks", "status", "--porcelain", "-z", "--untracked-files=all", "--no-renames").split("\0") if entry)
    if changed:
        match sorted(changed - {target.name}):
            case []:
                subject = target.name
            case [only]:
                subject = only.removesuffix(".md")
            case many:
                subject = f"{len(many)} files"
        _git(memory, "add", "-A")
        _git(memory, "commit", "-q", *(f"--trailer=Session: {session}" for session in (os.environ.get("CLAUDE_CODE_SESSION_ID", ""),) if session), "-m", f"Update {subject}")
    findings = sorted((*foreign, *(finding for _, _, _, found, *_ in read for finding in found), *_measured(target.name, text)))
    graded = tuple((finding.blocking and not fresh and finding.path in changed, finding) for finding in findings)
    errors = sum(error for error, _ in graded)
    if table:
        sys.stdout.buffer.write(msgspec.json.encode(sorted(row for *_, row in read if row is not None)))
    (sys.stderr if table else sys.stdout).writelines((
        *(f"{'error' if error else 'warning'}: {finding.path}:{finding.line}: {finding.message}\n" for error, finding in graded),
        f"index: errors={errors} warnings={len(graded) - errors} {target.name}={'written' if written else 'unchanged'} commit={_git(memory, 'rev-parse', '--short', 'HEAD').strip() if changed else 'none'}\n",
    ))
    return int(errors > 0)


if __name__ == "__main__":
    try:
        cyclopts.run(index)
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode)
