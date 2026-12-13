#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["msgspec", "pygit2", "pyromark", "pyyaml"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Validates memory files, regenerates MEMORY.md from their descriptions, and commits or reverts the folder."""

from contextlib import contextmanager
import os
import sys
from typing import Annotated, Literal
lazy import argparse
lazy from bisect import bisect_left
lazy from collections import Counter
lazy from collections.abc import Callable, Container, Generator, Iterator, Mapping, Sequence
lazy import errno
lazy from itertools import accumulate, groupby
lazy from pathlib import Path
lazy import re
lazy import tempfile
lazy import textwrap

import msgspec
lazy import pygit2
lazy import pyromark
lazy import yaml
lazy from yaml.cyaml import CSafeLoader

if sys.platform == "win32":
    from msvcrt import LK_LOCK, locking  # ty: ignore[possibly-missing-import]
else:
    from fcntl import flock, LOCK_EX  # ty: ignore[possibly-missing-import]

# --- [TYPES] ----------------------------------------------------------------------------

type _Kind = Literal["user", "feedback", "project", "reference"]
type _Text = Annotated[str, msgspec.Meta(pattern=r"\S")]

# --- [CONSTANTS] ------------------------------------------------------------------------

_INDEX_NAME = "MEMORY.md"
_LOCK_NAME = ".dreamweave.lock"
_FRONTMATTER_LIMIT = 30
_DESCRIPTION_LIMIT = 150
_RECALL_BYTES = 4096
_INDEX_LIMITS = ((200, "lines"), (25_000, "characters"))

# --- [MODELS] ---------------------------------------------------------------------------


class _Metadata(msgspec.Struct, frozen=True, gc=False):
    type: _Kind | None = None


class _Frontmatter(msgspec.Struct, frozen=True, gc=False):
    name: _Text
    description: _Text
    type: _Kind | None = None
    metadata: _Metadata | None = None

    def __post_init__(self) -> None:
        match self.type, self.metadata and self.metadata.type:
            case None, None:
                raise ValueError("missing type or metadata.type")
            case None, meta:
                msgspec.structs.force_setattr(self, "type", meta)
            case top, str(meta) if top != meta:
                raise ValueError(f"conflicting type ({top}) and metadata.type ({meta})")


class _Finding(msgspec.Struct, frozen=True, order=True, gc=False):
    path: str
    line: int
    message: str
    blocking: bool = True


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOCK]


@contextmanager
def _locked(memory: Path, /) -> Generator[None]:
    with (memory / _LOCK_NAME).open("ab") as handle:
        while sys.platform == "win32":
            try:
                locking(handle.fileno(), LK_LOCK, 1)
                break
            except OSError as error:
                if error.errno not in {errno.EACCES, errno.EDEADLK}:
                    raise
        else:
            flock(handle, LOCK_EX)
        yield


# --- [REPOSITORY]


def _ensure_excludes(repo: pygit2.Repository, /) -> None:
    exclude = Path(repo.path, "info", "exclude")
    exclude.parent.mkdir(exist_ok=True)
    with exclude.open("a", encoding="utf-8") as handle:
        handle.writelines(f"\n{entry}\n" for entry in (_LOCK_NAME, ".consolidate-lock") if not repo.path_is_ignored(entry))


def _commit(repo: pygit2.Repository, tree_id: pygit2.Oid, headline: str, /, *, source: str, reverts: str) -> None:
    try:
        sig = repo.default_signature
    except KeyError:
        sig = pygit2.Signature("dreamweave", "dreamweave@localhost")
    trailers = {"Session": os.environ.get("CLAUDE_CODE_SESSION_ID", ""), "Source": source, "Reverts": reverts}
    message = f"{headline}\n\n{''.join(f'{key}: {value}\n' for key, value in trailers.items() if value)}"
    repo.create_commit("HEAD", sig, sig, message, tree_id, [] if repo.head_is_unborn else [repo.head.peel(pygit2.Commit).id])


def _write_atomic(target: Path, held: str, text: str, /) -> None:
    if text == held:
        return
    with tempfile.TemporaryDirectory(dir=target.parent, prefix=f".{target.name}.") as directory:
        staged = Path(directory, target.name)
        with staged.open("wb") as handle:
            handle.write(text.encode())
            handle.flush()
            os.fsync(handle.fileno())
        try:
            staged.chmod(target.stat().st_mode)
        except FileNotFoundError:
            staged.chmod(0o644)
        staged.replace(target)


# --- [VALIDATION]


def _slice_frontmatter(text: str, /) -> tuple[_Frontmatter | tuple[int, str], str]:
    if (hit := re.match(r"---\r?\n((?s:.*?))(?:^(---|\.\.\.)\r?(?:\n|\Z)|\Z)", text, re.MULTILINE)) is None:
        return (1, "absent"), text
    closing, body = hit[1].count("\n") + 2, "\n" * hit[0].count("\n") + text[hit.end() :]
    match hit[2]:
        case None:
            return (1, "unclosed opening '---'"), body
        case "...":
            return (closing, "closed with '...' instead of '---'"), body
        case _ if closing > _FRONTMATTER_LIMIT:
            return (1, f"past line {_FRONTMATTER_LIMIT}, where the harness stops reading"), body
        case _:
            try:
                return msgspec.convert(yaml.load(hit[1], Loader=CSafeLoader), _Frontmatter), body
            except (yaml.YAMLError, msgspec.ValidationError, ValueError) as error:
                match error:
                    case yaml.MarkedYAMLError(problem=str(problem), problem_mark=mark) if mark is not None:
                        return (mark.line + 2, problem), body
                    case _:
                        return (1, str(error)), body


def _wikilink_findings(body: str, stems: Container[str], /) -> Iterator[tuple[bool, int, str]]:
    if "[[" not in body:
        return
    newlines = tuple(hit.start() for hit in re.finditer(rb"\n", body.encode()))
    for event, rng in pyromark.events_with_range(body, options=pyromark.Options.ENABLE_WIKILINKS):
        match event:
            case {
                "Start": (
                    {"Link": {"link_type": {"WikiLink": {"has_pothole": bool(pothole)}}, "dest_url": str(dest)}}
                    | {"Image": {"link_type": {"WikiLink": {"has_pothole": bool(pothole)}}, "dest_url": str(dest)}}
                )
            }:
                line = bisect_left(newlines, rng["start"]) + 1
                yield pothole, line, f"link [[{dest}|...]]: aliased wikilink forbidden"
                yield "#" in dest, line, f"link [[{dest}]]: section anchor forbidden"
                yield "#" not in dest and dest not in stems, line, f"link [[{dest}]]: no memory file"


def _read_entry(stems: Container[str], listed: Mapping[str, str], path: Path, /) -> tuple[str, tuple[_Finding, ...], _Kind | None]:
    raw = path.read_bytes()
    index_line = listed.get(path.stem, f"- [{path.stem}]({path.name})")
    oversize = (_Finding(path.name, 1, f"file: {len(raw)} bytes, recall limit {_RECALL_BYTES}", blocking=False),) if len(raw) > _RECALL_BYTES else ()
    try:
        parsed, body = _slice_frontmatter(raw.decode("utf-8-sig"))
    except UnicodeDecodeError:
        return index_line, (_Finding(path.name, 1, "encoding: invalid UTF-8"), *oversize), None
    match parsed:
        case _Frontmatter(name=name, description=description, type=kind):
            hook = " ".join(description.split())
            index_line = f"- [{path.stem}]({path.name}) — {hook}"
            checks = (
                (name != path.stem, 1, f"name: {name}, file stem {path.stem}"),
                ("\n" in description.strip(), 1, "description: more than one line"),
                (len(hook) > _DESCRIPTION_LIMIT, 1, f"description: {len(hook)} characters, limit {_DESCRIPTION_LIMIT}"),
            )
        case line, reason:
            kind, checks = None, ((True, line, f"frontmatter: {reason}, index line {'kept' if path.stem in listed else 'bare'}"),)
    return index_line, (*(_Finding(path.name, line, message) for refused, line, message in (*checks, *_wikilink_findings(body, stems)) if refused), *oversize), kind


# --- [INDEXING]


def _build_index(memory: Path, /) -> tuple[str, str, tuple[_Finding, ...]]:
    previous = "".join(path.read_text(encoding="utf-8") for path in memory.glob(_INDEX_NAME))
    lines = tuple((number, line, re.fullmatch(r"## [^\s#]+|- \[([^\]\n]+)\]\(\1\.md\)(?: — .+)?", line)) for number, line in enumerate(previous.split("\n"), 1) if line.strip())
    listed = frozendict({hit[1]: line for _, line, hit in lines if hit and hit[1]})
    foreign = (_Finding(_INDEX_NAME, number, f"line dropped: {textwrap.shorten(line, _DESCRIPTION_LIMIT)}", blocking=False) for number, line, hit in lines if not hit)
    paths = frozendict({path.stem: path for path in memory.glob("[!.]*.md") if path.name != _INDEX_NAME})
    read = tuple((stem.partition("-")[0], stem, *_read_entry(paths, listed, path)) for stem, path in paths.items())
    shared = Counter(field for field, *_ in read)
    headings = frozendict({field: f"## {field}\n" for field, *_, kind in read if shared[field] > 1 and kind in {"project", "reference"}})
    entries = sorted((headings.get(field, ""), stem, index_line) for field, stem, index_line, *_ in read)
    text = "\n".join(heading + "".join(f"{line}\n" for *_, line in group) for heading, group in groupby(entries, key=lambda entry: entry[0]))
    sized = (
        _Finding(_INDEX_NAME, 1, f"index: {size} {unit}, {f'load limit {limit}' if size > limit else f'compaction from {limit * 4 // 5}'}", blocking=size > limit)
        for size, (limit, unit) in zip((text.count("\n"), len(text.strip().encode("utf-16-le")) // 2), _INDEX_LIMITS, strict=True)
        if size * 5 >= limit * 4
    )
    return previous, text, tuple(sorted((*foreign, *(*found for *_, found, _ in read), *sized)))


def _emit_findings(findings: Sequence[_Finding], blocks: Callable[[_Finding], bool], /) -> bool:
    graded = tuple((blocks(finding), finding) for finding in findings)
    sys.stdout.writelines(f"{'error' if blocked else 'warning'}: {finding.path}:{finding.line}: {finding.message}\n" for blocked, finding in graded)
    return any(blocked for blocked, _ in graded)


def _run_default(memory: Path, /, *, source: str, reverts: str) -> int:
    with _locked(memory):
        fresh = not (memory / ".git").exists()
        if fresh:
            pygit2.init_repository(memory, initial_head="main").config["commit.gpgsign"] = False
        repo = pygit2.Repository(memory)
        _ensure_excludes(repo)
        previous, text, findings = _build_index(memory)
        _write_atomic(memory / _INDEX_NAME, previous, text)
        changed = repo.status().keys()
        if _emit_findings(findings, lambda finding: finding.blocking and not fresh and finding.path in changed):
            return 1
        match sorted(changed - {_INDEX_NAME}):
            case [] if not changed:
                return 0
            case []:
                subject = _INDEX_NAME
            case [only]:
                subject = only.removesuffix(".md")
            case many:
                subject = f"{len(many)} files"
        repo.index.add_all()
        repo.index.write()
        tree_id = repo.index.write_tree()
        if repo.head_is_unborn or repo.head.peel(pygit2.Tree).id != tree_id:
            _commit(repo, tree_id, f"Update {subject}", source=source, reverts=reverts)
        return 0


# --- [UNDO]


def _run_undo(memory: Path, /) -> int | str:
    if not (memory / ".git").exists():
        return f"undo: no git repository in {memory}"
    with _locked(memory):
        repo = pygit2.Repository(memory)
        _ensure_excludes(repo)
        match repo.head_is_unborn, sorted(repo.status()):
            case True, _:
                return "undo: repository has no commits"
            case _, [_, *_] as dirty:
                return f"undo: working tree has uncommitted changes: {', '.join(dirty)}"
        head = repo.head.peel(pygit2.Commit)
        newest = repo.walk(head.id, pygit2.enums.SortMode.TOPOLOGICAL | pygit2.enums.SortMode.TIME)
        walked = accumulate(newest, lambda held, commit: (held[0] | {commit.message_trailers.get("Reverts", "").lower()}, commit), initial=(frozenset[str](), head))
        target = next((commit for reverted, commit in walked if commit.message_trailers.get("Source") == "dream" and str(commit.id) not in reverted), None)
        if target is None:
            return "undo: no un-reverted dream commit found"
        before = target.parents[0].tree if target.parents else repo[repo.TreeBuilder().write()].peel(pygit2.Tree)
        undone = {delta.new_file.path: delta.status for delta in before.diff_to_tree(target.tree).deltas if delta.new_file.path != _INDEX_NAME}
        if drifted := sorted(undone.keys() & {delta.new_file.path for delta in target.tree.diff_to_tree(head.tree).deltas}):
            return "\n".join(f"undo: drifted since {target.short_id}: {path}" for path in drifted)
        if undone:
            repo.checkout_tree(before, strategy=pygit2.enums.CheckoutStrategy.SAFE | pygit2.enums.CheckoutStrategy.DISABLE_PATHSPEC_MATCH, paths=[*undone])
        previous, text, findings = _build_index(memory)
        _write_atomic(memory / _INDEX_NAME, previous, text)
        repo.index.add_all()
        repo.index.write()
        _commit(repo, repo.index.write_tree(), f"Undo dream {target.short_id}", source="undo", reverts=str(target.id))
        _emit_findings(findings, lambda _: False)
        removed = sum(status is pygit2.enums.DeltaStatus.ADDED for status in undone.values())
        sys.stdout.write(f"reverted {target.short_id}: restored {len(undone) - removed}, removed {removed}\n")
        return 0


# --- [COMPOSITION] ----------------------------------------------------------------------


def main(argv: Sequence[str] | None = None, /) -> int | str:
    """Validate memory files, regenerate MEMORY.md, and commit or revert the folder."""
    parser = argparse.ArgumentParser(description=main.__doc__)
    parser.add_argument("memory", type=Path, help="Memory directory.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="Audit all files without writing or committing.")
    mode.add_argument("--undo", action="store_true", help="Atomically revert the latest un-reverted dream commit.")
    parser.add_argument("--source", default=os.environ.get("DREAMWEAVE_SOURCE", "manual"), help="Commit Source trailer.")
    parser.add_argument("--reverts", default=os.environ.get("DREAMWEAVE_REVERTS", ""), help="Optional 40-hex Reverts trailer OID.")
    match parser.parse_args(argv):
        case argparse.Namespace(reverts=reverts) if re.fullmatch(r"(?:[0-9a-fA-F]{40})?", reverts) is None:
            return parser.error("--reverts must be a 40-character hexadecimal OID")
        case argparse.Namespace(undo=True, memory=memory):
            return _run_undo(memory)
        case argparse.Namespace(memory=memory) if not memory.is_dir():
            return f"error: {memory}: not a directory"
        case argparse.Namespace(check=True, memory=memory):
            return _emit_findings(_build_index(memory)[2], lambda finding: finding.blocking)
        case ns:
            return _run_default(ns.memory, source=ns.source, reverts=ns.reverts.lower())


if __name__ == "__main__":
    sys.exit(main())
