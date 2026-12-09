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
lazy from collections import Counter
lazy from collections.abc import Generator, Iterator, Mapping, Sequence
lazy import errno
lazy from itertools import groupby
lazy from pathlib import Path
lazy import re
lazy import stat
lazy import tempfile
lazy import textwrap

import msgspec
lazy import pygit2
lazy import pyromark
lazy import yaml
lazy from yaml.cyaml import CSafeLoader

if sys.platform == "win32":
    from msvcrt import LK_LOCK, LK_UNLCK, locking  # ty: ignore[possibly-missing-import]
else:
    from fcntl import flock, LOCK_EX, LOCK_UN  # ty: ignore[possibly-missing-import]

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
_HEX_OID = r"[0-9a-fA-F]{40}"

# --- [MODELS] ---------------------------------------------------------------------------


class _Metadata(msgspec.Struct, frozen=True, gc=False):
    type: _Kind | None = None


class _Frontmatter(msgspec.Struct, frozen=True, gc=False):
    name: _Text
    description: _Text
    type: _Kind | None = None
    metadata: _Metadata | None = None

    def __post_init__(self) -> None:
        _ = self.kind

    @property
    def kind(self) -> _Kind:
        match self.type, self.metadata.type if self.metadata is not None else None:
            case top, meta if top is not None and meta is not None and top != meta:
                raise ValueError(f"conflicting type ({top}) and metadata.type ({meta})")
            case _, str() as meta:
                return meta
            case str() as top, None:
                return top
            case _:
                raise ValueError("missing type or metadata.type")


class _Finding(msgspec.Struct, frozen=True, order=True, gc=False):
    path: str
    line: int
    message: str
    blocking: bool = True


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOCK]


@contextmanager
def _locked(memory: Path, /) -> Generator[None]:
    with (memory / _LOCK_NAME).open("a+b") as handle:
        fd = handle.fileno()
        if sys.platform != "win32":
            flock(fd, LOCK_EX)
            try:
                yield
            finally:
                flock(fd, LOCK_UN)
            return
        while True:
            handle.seek(0)
            try:
                locking(fd, LK_LOCK, 1)
                break
            except OSError as error:
                if error.errno not in {errno.EACCES, errno.EDEADLK}:
                    raise
        try:
            yield
        finally:
            handle.seek(0)
            locking(fd, LK_UNLCK, 1)


# --- [REPOSITORY]


def _ensure_excludes(memory: Path, /) -> None:
    exclude = memory / ".git" / "info" / "exclude"
    try:
        current = exclude.read_text(encoding="utf-8")
    except FileNotFoundError:
        current = ""
    existing = frozenset(line.strip() for line in current.splitlines())
    missing = tuple(entry for entry in (_LOCK_NAME, ".consolidate-lock") if entry not in existing)
    if missing:
        exclude.parent.mkdir(parents=True, exist_ok=True)
        with exclude.open("a", encoding="utf-8") as handle:
            handle.write(("\n" if current and not current.endswith("\n") else "") + "".join(f"{entry}\n" for entry in missing))


def _commit(repo: pygit2.Repository, tree_id: pygit2.Oid, headline: str, /, *, source: str, reverts: str = "") -> None:
    try:
        sig = repo.default_signature
    except KeyError:
        sig = pygit2.Signature("dreamweave", "dreamweave@localhost")
    session = os.environ.get("CLAUDE_CODE_SESSION_ID", "")
    trailers = (*((f"Session: {session}",) if session else ()), f"Source: {source}", *((f"Reverts: {reverts}",) if reverts else ()))
    parents = [] if repo.head_is_unborn else [repo.head.peel(pygit2.Commit).id]
    repo.create_commit("HEAD", sig, sig, f"{headline}\n\n" + "\n".join(trailers) + "\n", tree_id, parents)


def _write_atomic(target: Path, data: bytes, /, *, mode: int | None = None) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    try:
        final_mode = stat.S_IMODE(target.stat().st_mode)
    except FileNotFoundError:
        final_mode = 0o644 if mode is None else mode & 0o777
    staged_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile("wb", dir=target.parent, prefix=f".{target.name}.", delete=False) as staged:
            staged_path = Path(staged.name)
            staged.write(data)
            staged.flush()
            os.fsync(staged.fileno())
        staged_path.chmod(final_mode)
        staged_path.replace(target)
    except BaseException:
        if staged_path is not None:
            staged_path.unlink(missing_ok=True)
        raise


def _trailers(message: str, /) -> tuple[str | None, tuple[str, ...]]:
    _, sep, paragraph = message.replace("\r\n", "\n").rstrip().rpartition("\n\n")
    if not sep:
        return None, ()
    pairs = tuple((key, value.strip()) for line in paragraph.splitlines() for key, colon, value in (line.partition(":"),) if colon)
    sources = tuple(value for key, value in pairs if key == "Source")
    reverts = tuple(value.lower() for key, value in pairs if key == "Reverts" and re.fullmatch(_HEX_OID, value))
    return (sources[-1] if sources else None), reverts


# --- [VALIDATION]


def _slice_frontmatter(text: str, /) -> tuple[str | None, tuple[int, str] | None, str, int]:
    start = 4 if text.startswith("---\n") else 5 if text.startswith("---\r\n") else 0
    if not start:
        return None, (1, "absent"), text, 0
    offset = start
    for line_no, line in enumerate(text[start:].splitlines(keepends=True), 2):
        end = offset + len(line)
        if line in {"---\n", "---\r\n", "---"}:
            body_offset = len(text[:end].encode("utf-8"))
            if line_no > _FRONTMATTER_LIMIT:
                return None, (1, f"past line {_FRONTMATTER_LIMIT}, where the harness stops reading"), text[end:], body_offset
            return text[start:offset], None, text[end:], body_offset
        if line in {"...\n", "...\r\n", "..."}:
            return None, (line_no, "closed with '...' instead of '---'"), text[end:], len(text[:end].encode("utf-8"))
        offset = end
    return None, (1, "unclosed opening '---'"), "", len(text.encode("utf-8"))


def _wikilink_findings(name: str, raw: bytes, body: str, prefix_byte_len: int, stems: frozenset[str], /) -> Iterator[_Finding]:
    for event, rng in pyromark.events_with_range(body, options=pyromark.Options.ENABLE_WIKILINKS):
        match event:
            case {
                "Start": (
                    {"Link": {"link_type": {"WikiLink": {"has_pothole": pothole}}, "dest_url": str(dest)}} | {"Image": {"link_type": {"WikiLink": {"has_pothole": pothole}}, "dest_url": str(dest)}}
                )
            }:
                line = raw.count(b"\n", 0, prefix_byte_len + rng["start"]) + 1
                if pothole:
                    yield _Finding(name, line, f"link [[{dest}|...]]: aliased wikilink forbidden")
                if "#" in dest:
                    yield _Finding(name, line, f"link [[{dest}]]: section anchor forbidden")
                elif dest not in stems:
                    yield _Finding(name, line, f"link [[{dest}]]: no memory file")


def _read_entry(stems: frozenset[str], listed: Mapping[str, str], path: Path, /) -> tuple[str, tuple[_Finding, ...], str]:
    raw = path.read_bytes()
    fallback = listed.get(path.stem, f"- [{path.stem}]({path.name})")
    oversize = (_Finding(path.name, 1, f"file: {len(raw)} bytes, recall limit {_RECALL_BYTES}", blocking=False),) if len(raw) > _RECALL_BYTES else ()
    bom_len = 3 if raw.startswith(b"\xef\xbb\xbf") else 0
    try:
        text = raw[bom_len:].decode("utf-8")
    except UnicodeDecodeError:
        return fallback, (_Finding(path.name, 1, "encoding: invalid UTF-8"), *oversize), ""
    fm_content, fm_error, body, body_byte_offset = _slice_frontmatter(text)
    found = (*(_wikilink_findings(path.name, raw, body, bom_len + body_byte_offset, stems) if "[[" in body else ()), *oversize)
    if fm_content is not None:
        try:
            fm = msgspec.convert(yaml.load(fm_content, Loader=CSafeLoader), type=_Frontmatter)
        except yaml.MarkedYAMLError as error:
            mark = error.problem_mark
            fm_error = (mark.line + 2 if mark is not None else 1, error.problem if isinstance(error.problem, str) else str(error))
        except (yaml.YAMLError, msgspec.ValidationError) as error:
            fm_error = (1, str(error))
        else:
            hook = " ".join(fm.description.split())
            messages = (
                *((f"name: {fm.name}, file stem {path.stem}",) if fm.name != path.stem else ()),
                *(("description: more than one line",) if "\n" in fm.description.strip() else ()),
                *((f"description: {len(hook)} characters, limit {_DESCRIPTION_LIMIT}",) if len(hook) > _DESCRIPTION_LIMIT else ()),
            )
            return f"- [{path.stem}]({path.name}) — {hook}", (*(_Finding(path.name, 1, message) for message in messages), *found), fm.kind
    line, reason = fm_error or (1, "absent")
    return fallback, (_Finding(path.name, line, f"frontmatter: {reason}, index line {'kept' if path.stem in listed else 'bare'}"), *found), ""


def _measured(name: str, text: str, /) -> Iterator[_Finding]:
    stripped = text.strip()
    sizes = (stripped.count("\n") + 1 if stripped else 0, len(stripped.encode("utf-16-le")) // 2)
    for size, (limit, unit) in zip(sizes, _INDEX_LIMITS, strict=True):
        if size * 5 >= limit * 4:
            detail = f"load limit {limit}" if size > limit else f"compaction from {limit * 4 // 5}"
            yield _Finding(name, 1, f"index: {size} {unit}, {detail}", blocking=size > limit)


# --- [INDEXING]


def _build_index(memory: Path, /) -> tuple[str, str, tuple[_Finding, ...]]:
    target = memory / _INDEX_NAME
    try:
        previous = target.read_text(encoding="utf-8")
    except FileNotFoundError:
        previous = ""
    lines = tuple((number, line, re.fullmatch(r"## [^\s#]+|- \[([^\]\n]+)\]\(\1\.md\)(?: — .+)?", line)) for number, line in enumerate(previous.split("\n"), 1) if line.strip())
    listed = frozendict({hit[1]: line for _, line, hit in lines if hit and hit[1] is not None})
    foreign = (_Finding(target.name, number, f"line dropped: {textwrap.shorten(line, _DESCRIPTION_LIMIT)}", blocking=False) for number, line, hit in lines if not hit)
    paths = tuple(path for path in memory.glob("[!.]*.md") if path.name != _INDEX_NAME)
    stems = frozenset(path.stem for path in paths)
    read = tuple((path.stem.partition("-")[0], path.stem, *_read_entry(stems, listed, path)) for path in paths)
    shared = Counter(field for field, *_ in read)
    specific = frozenset(field for field, *_, kind in read if kind in {"project", "reference"})
    entries = sorted((field if shared[field] > 1 and field in specific else "", stem, index_line) for field, stem, index_line, *_ in read)
    text = "\n".join((f"## {field}\n" if field else "") + "".join(f"{line}\n" for *_, line in group) for field, group in groupby(entries, key=lambda entry: entry[0]))
    findings = tuple(sorted((*foreign, *(finding for _, _, _, found, _ in read for finding in found), *_measured(_INDEX_NAME, text))))
    return previous, text, findings


def _emit_findings(graded: Sequence[tuple[bool, _Finding]], /) -> None:
    if graded:
        sys.stdout.writelines(f"{'error' if is_error else 'warning'}: {finding.path}:{finding.line}: {finding.message}\n" for is_error, finding in graded)


def _run_default(memory: Path, /, *, source: str, reverts: str) -> int:
    with _locked(memory):
        fresh = not (memory / ".git").exists()
        if fresh:
            pygit2.init_repository(memory, bare=False, initial_head="main").config["commit.gpgsign"] = False
        _ensure_excludes(memory)
        repo = pygit2.Repository(memory)
        previous, text, findings = _build_index(memory)
        if text != previous:
            _write_atomic(memory / _INDEX_NAME, text.encode("utf-8"))
        status = repo.status(untracked_files="all")
        changed = frozenset(rel for rel, flags in status.items() if flags != pygit2.enums.FileStatus.IGNORED)
        graded = tuple((finding.blocking and not fresh and finding.path in changed, finding) for finding in findings)
        _emit_findings(graded)
        if any(is_error for is_error, _ in graded):
            return 1
        if not changed:
            return 0
        add_flags = pygit2.enums.FileStatus.WT_NEW | pygit2.enums.FileStatus.WT_MODIFIED | pygit2.enums.FileStatus.WT_TYPECHANGE
        for rel, flags in status.items():
            if flags & add_flags:
                repo.index.add(rel)
            elif flags & pygit2.enums.FileStatus.WT_DELETED:
                repo.index.remove(rel)
        repo.index.write()
        tree_id = repo.index.write_tree()
        if not repo.head_is_unborn and tree_id == repo.head.peel(pygit2.Tree).id:
            return 0
        match sorted(changed - {_INDEX_NAME}):
            case []:
                subject = _INDEX_NAME
            case [only]:
                subject = only.removesuffix(".md")
            case many:
                subject = f"{len(many)} files"
        _commit(repo, tree_id, f"Update {subject}", source=source, reverts=reverts)
        return 0


# --- [UNDO]


def _run_undo(memory: Path, /) -> int:
    if not (memory / ".git").exists():
        sys.stderr.write(f"undo: no git repository in {memory}\n")
        return 1
    with _locked(memory):
        _ensure_excludes(memory)
        repo = pygit2.Repository(memory)
        if repo.head_is_unborn:
            sys.stderr.write("undo: repository has no commits\n")
            return 1
        dirty = sorted(rel for rel, flags in repo.status(untracked_files="all").items() if flags != pygit2.enums.FileStatus.IGNORED)
        if dirty:
            sys.stderr.write(f"undo: working tree has uncommitted changes: {', '.join(dirty)}\n")
            return 1
        reverted: set[str] = set()
        target_commit: pygit2.Commit | None = None
        for commit in repo.walk(repo.head.peel(pygit2.Commit).id, pygit2.enums.SortMode.TOPOLOGICAL | pygit2.enums.SortMode.TIME):
            source, commit_reverts = _trailers(commit.message)
            reverted.update(commit_reverts)
            if source == "dream" and str(commit.id) not in reverted:
                target_commit = commit
                break
        if target_commit is None:
            sys.stderr.write("undo: no un-reverted dream commit found\n")
            return 1
        diff = target_commit.parents[0].tree.diff_to_tree(target_commit.tree) if target_commit.parents else target_commit.tree.diff_to_tree(swap=True)
        zero_oid = pygit2.Oid(hex=pygit2.GIT_OID_HEX_ZERO)
        deltas = tuple(delta for delta in diff.deltas if (delta.new_file.path if delta.new_file.id != zero_oid else delta.old_file.path) != _INDEX_NAME)
        drifted: list[str] = []
        for delta in deltas:
            if delta.new_file.id == zero_oid:
                if (memory / delta.old_file.path).exists(follow_symlinks=False):
                    drifted.append(delta.old_file.path)
                continue
            try:
                actual = (memory / delta.new_file.path).read_bytes()
            except FileNotFoundError:
                actual = None
            if actual != repo[delta.new_file.id].peel(pygit2.Blob).data:
                drifted.append(delta.new_file.path)
        if drifted:
            sys.stderr.writelines(f"undo: drifted since {target_commit.short_id}: {path}\n" for path in drifted)
            return 1
        restored, removed = 0, 0
        for delta in deltas:
            if delta.old_file.id == zero_oid:
                (memory / delta.new_file.path).unlink()
                repo.index.remove(delta.new_file.path)
                removed += 1
            else:
                _write_atomic(memory / delta.old_file.path, repo[delta.old_file.id].peel(pygit2.Blob).data, mode=delta.old_file.mode)
                repo.index.add(delta.old_file.path)
                restored += 1
        previous, text, findings = _build_index(memory)
        if text != previous:
            _write_atomic(memory / _INDEX_NAME, text.encode("utf-8"))
        if (memory / _INDEX_NAME).is_file():
            repo.index.add(_INDEX_NAME)
        repo.index.write()
        tree_id = repo.index.write_tree()
        _commit(repo, tree_id, f"Undo dream {target_commit.short_id}", source="undo", reverts=str(target_commit.id))
        _emit_findings(tuple((False, finding) for finding in findings))
        sys.stdout.write(f"reverted {target_commit.short_id}: restored {restored}, removed {removed}\n")
        return 0


# --- [COMPOSITION] ----------------------------------------------------------------------


def main(argv: Sequence[str] | None = None, /) -> int:
    """Validate memory files, regenerate MEMORY.md, and commit or revert the folder."""
    parser = argparse.ArgumentParser(description=main.__doc__)
    parser.add_argument("memory", help="Memory directory.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="Audit all files without writing or committing.")
    mode.add_argument("--undo", action="store_true", help="Atomically revert the latest un-reverted dream commit.")
    parser.add_argument("--source", default=os.environ.get("DREAMWEAVE_SOURCE", "manual"), help="Commit Source trailer.")
    parser.add_argument("--reverts", default=os.environ.get("DREAMWEAVE_REVERTS", ""), help="Optional 40-hex Reverts trailer OID.")
    ns = parser.parse_args(argv)
    reverts = str(ns.reverts)
    if reverts and re.fullmatch(_HEX_OID, reverts) is None:
        parser.error("--reverts must be a 40-character hexadecimal OID")
    memory = Path(str(ns.memory))
    if ns.undo:
        return _run_undo(memory)
    if not memory.is_dir():
        sys.stderr.write(f"error: {memory}: not a directory\n")
        return 1
    if ns.check:
        graded = tuple((finding.blocking, finding) for finding in _build_index(memory)[2])
        _emit_findings(graded)
        return int(any(is_error for is_error, _ in graded))
    return _run_default(memory, source=str(ns.source), reverts=reverts.lower())


if __name__ == "__main__":
    sys.exit(main())
