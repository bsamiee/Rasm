#!/usr/bin/env -S uv run --no-config --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["cyclopts", "expression", "msgspec", "portalocker", "pygit2", "pyromark", "pyyaml", "types-pyyaml"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Validates memory files, regenerates MEMORY.md from their descriptions, commits or reverts the folder, and prints JSON Lines rows."""

from contextlib import contextmanager
import os
import sys
from typing import Annotated, Literal
lazy from collections import Counter
lazy from collections.abc import Callable, Container, Generator, Iterable, Iterator, Mapping
lazy import copy
lazy from datetime import date, datetime, UTC
lazy from functools import partial
lazy from itertools import accumulate, groupby, pairwise
lazy from pathlib import Path, PurePosixPath
lazy import re
lazy import tempfile
lazy import textwrap

from cyclopts import App, Parameter
from expression import Error, fst, Ok, Result, snd
from expression.extra.result import catch
import msgspec
lazy import portalocker
lazy import pygit2
lazy import pyromark
lazy import yaml

# --- [VALUES] ---------------------------------------------------------------------------

_INDEX_NAME = "MEMORY.md"
_TOPIC = "[!.]*.md"
_LOCK_NAME = ".dreamweave.lock"
_FRONTMATTER_LIMIT = 30
_DESCRIPTION_LIMIT = 150
_RECALL_BYTES = 4096

# --- [TYPES] ----------------------------------------------------------------------------

type _Kind = Literal["user", "feedback", "project", "reference"]
type _Text = Annotated[str, msgspec.Meta(pattern=r"\S")]
type _Oid = Annotated[str, msgspec.Meta(pattern=r"^(?:[0-9a-fA-F]{40})?$")]
type _Source = Annotated[str, Parameter(env_var="DREAMWEAVE_SOURCE")]
type _Audit = Callable[[Mapping[str, object] | None, str], Iterable[tuple[int, str]]] | None


class _Metadata(msgspec.Struct, frozen=True, gc=False):
    type: _Kind | None = None


class _Frontmatter(msgspec.Struct, frozen=True, gc=False):
    name: _Text
    description: _Text
    type: _Kind | None = None
    metadata: _Metadata | None = None

    def __post_init__(self) -> None:
        match self.type, self.metadata:
            case None, None | _Metadata(type=None):
                raise ValueError("missing type or metadata.type")
            case str(top), _Metadata(type=str(meta)) if top != meta:
                raise ValueError(f"conflicting type ({top}) and metadata.type ({meta})")
            case _:
                pass

    @property
    def kind(self) -> _Kind | None:
        return self.type or (None if self.metadata is None else self.metadata.type)


class _Issue(msgspec.Struct, frozen=True, gc=False, tag="Finding", tag_field="_tag"):
    severity: Literal["error", "warning"]
    path: str
    line: int
    message: str


class _Change(msgspec.Struct, frozen=True, gc=False, tag="Change", tag_field="_tag"):
    path: str
    stem: str
    status: Literal["added", "modified", "deleted"]
    insertions: int
    deletions: int
    bytes: int
    uncommitted: bool


class _Head(msgspec.Struct, frozen=True, gc=False, tag="Head", tag_field="_tag"):
    commit: str


class _Reverted(msgspec.Struct, frozen=True, gc=False, tag="Reverted", tag_field="_tag"):
    commit: str


class _Refusal(msgspec.Struct, frozen=True, gc=False, tag="Refusal", tag_field="_tag"):
    message: str


type _Row = _Issue | _Change | _Head | _Reverted | _Refusal

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [VALIDATION]


def _entry(listed: Mapping[str, str], stems: Container[str], audit: _Audit, path: Path, /) -> tuple[str, tuple[_Issue, ...], _Kind | None]:
    raw = path.read_bytes()
    bare = f"- [{path.stem}]({path.name})"
    prior = listed.get(path.stem, "")
    oversize = (_Issue("warning", path.name, 1, f"file: {len(raw)} bytes, recall limit {_RECALL_BYTES}"),) if len(raw) > _RECALL_BYTES else ()
    try:
        text = raw.decode("utf-8-sig")
    except UnicodeDecodeError:
        return prior or bare, (_Issue("error", path.name, 1, "encoding: invalid UTF-8"), *oversize), None

    found, body = _parts(text)
    links = (
        _Issue("error", path.name, line, message)
        for dest, pothole, line in _links(body)
        for anchored in ("#" in dest,)
        for refused, message in (
            (pothole, f"link [[{dest}|...]]: aliased wikilink forbidden"),
            (anchored, f"link [[{dest}]]: section anchor forbidden"),
            (not anchored and dest not in stems, f"link [[{dest}]]: no memory file"),
        )
        if refused
    )
    parsed, header = _frontmatter(found)
    audited = (_Issue("warning", path.name, line, message) for line, message in audit(header, body)) if audit is not None else ()
    match parsed:
        case Ok(front):
            hook = " ".join(front.description.split())
            checks = (
                (front.name != path.stem, f"name: {front.name}, file stem {path.stem}"),
                ("\n" in front.description.strip(), "description: more than one line"),
                (len(hook) > _DESCRIPTION_LIMIT, f"description: {len(hook)} characters, limit {_DESCRIPTION_LIMIT}"),
            )
            issues = (_Issue("error", path.name, 1, message) for refused, message in checks if refused)
            return f"{bare} — {hook}", (*issues, *links, *oversize, *audited), front.kind
        case Error((line, message)):
            fallback = "kept" if prior else "bare"
            return prior or bare, (_Issue("error", path.name, line, f"frontmatter: {message}, index line {fallback}"), *links, *oversize, *audited), None


def _parts(text: str, /) -> tuple[re.Match[str] | None, str]:
    found = re.match(r"---\r?\n(?P<header>(?s:.*?))(?:^(?P<close>---|\.\.\.)\r?(?:\n|\Z)|\Z)", text, re.MULTILINE)
    return found, text if found is None else "\n" * text.count("\n", 0, found.end()) + text[found.end() :]


def _frontmatter(found: re.Match[str] | None, /) -> tuple[Result[_Frontmatter, tuple[int, str]], Mapping[str, object] | None]:
    if found is None:
        return Error((1, "absent")), None
    raw, close = found.groups("")
    line = raw.count("\n") + 2
    decoded = catch(lambda: msgspec.yaml.decode(raw, type=dict[str, object]), exception=msgspec.DecodeError)()
    fields = decoded.default_value(None)
    match close, decoded:
        case "", _:
            return Error((1, "unclosed opening '---'")), fields
        case "...", _:
            return Error((line, "closed with '...' instead of '---'")), fields
        case _ if line > _FRONTMATTER_LIMIT:
            return Error((1, f"past line {_FRONTMATTER_LIMIT}, where the harness stops reading")), fields
        case _, Error(msgspec.DecodeError(__context__=yaml.MarkedYAMLError(problem=str(problem), problem_mark=object(line=int(offset))))):
            return Error((offset + 2, problem)), None
        case _, Error(error):
            return Error((1, str(error))), None
        case _, Ok(values):
            return catch(lambda: msgspec.convert(values, _Frontmatter), exception=msgspec.ValidationError)().map_error(lambda error: (1, str(error))), values


def _links(body: str, /) -> Iterator[tuple[str, bool, int]]:
    if "[[" in body:
        encoded = body.encode()
        for event, span in pyromark.events_with_range(body, options=pyromark.Options.ENABLE_WIKILINKS):
            match event:
                case {
                    "Start": {"Link": {"link_type": {"WikiLink": {"has_pothole": bool(pothole)}}, "dest_url": str(dest)}}
                    | {"Image": {"link_type": {"WikiLink": {"has_pothole": bool(pothole)}}, "dest_url": str(dest)}}
                }:
                    yield dest, pothole, encoded.count(b"\n", 0, span["start"]) + 1
                case _:
                    pass


def _audited(header: Mapping[str, object] | None, body: str, /, *, root: Path | None, stale: int, today: date) -> Iterable[tuple[int, str]]:
    if header is not None:
        metadata = header.get("metadata")
        missing = [key for key in ("node_type", "modified", "originSessionId") if not isinstance(metadata, dict) or key not in metadata]
        yield from (
            (1, message)
            for held, message in ((missing, f"metadata: no {', '.join(missing)}"), ("triggers" in header, "triggers: retired key"), ("type" in header, "type: belongs under metadata"))
            if held
        )
    encoded = body.encode()
    blocks = (span for event, span in pyromark.events_with_range(body) if isinstance(event, dict) and "CodeBlock" in event.get("Start", ()))
    edges = (0, *(*(span["start"], span["end"]) for span in blocks), len(encoded))
    prose = b"".join(encoded[start:end] if at % 2 == 0 else b"\n" * encoded.count(b"\n", start, end) for at, (start, end) in enumerate(pairwise(edges))).decode()
    for mark in re.finditer(r"\(sourced:(?P<sources>[^\n)]+)\)|\(tried\s+(?P<tried>\d{4}-\d{2}-\d{2})\)", prose):
        line = prose.count("\n", 0, mark.start()) + 1
        named = (re.fullmatch(r"\s*`?(?P<path>(?!https?://|[/@])[^\s*`]+?)(?::L?\d+(?:-L?\d+)?)?`?\s*", entry) for entry in re.split(r"[,;]", mark["sources"] or ""))
        targets = ((source["path"], Path(os.path.normpath(root / source["path"]))) for source in named if root is not None and source is not None and "/" in source["path"])
        yield from ((line, f"sourced: {source} does not exist") for source, target in targets if root is not None and target.is_relative_to(root) and not target.exists())
        tried = catch(date.fromisoformat, exception=ValueError)(mark["tried"] or "")
        yield from ((line, f"tried: {day} is over {stale} days old") for day in tried.to_option().to_list() if (today - day).days > stale)


# --- [INDEXING]


def _topics(memory: Path, /) -> tuple[Path, ...]:
    return tuple(path for path in memory.glob(_TOPIC) if path.name != _INDEX_NAME)


def _indexed(memory: Path, audit: _Audit = None, /) -> tuple[str | None, tuple[_Issue, ...]]:
    previous = catch(Path.read_text, exception=FileNotFoundError)(memory / _INDEX_NAME, encoding="utf-8").default_value(None)
    lines = tuple((number, line, re.fullmatch(r"## [^\s#]+|- \[(?P<stem>[^\]\n]+)\]\((?P=stem)\.md\)(?: — .+)?", line)) for number, line in enumerate((previous or "").split("\n"), 1) if line.strip())
    listed = frozendict({stem: line for _, line, hit in lines if hit and (stem := hit["stem"])})
    foreign = (_Issue("warning", _INDEX_NAME, number, f"line dropped: {textwrap.shorten(line, _DESCRIPTION_LIMIT)}") for number, line, hit in lines if not hit)
    paths = _topics(memory)
    stems = frozenset(path.stem for path in paths)
    read = tuple((path.stem, path.stem.partition("-")[0], *_entry(listed, stems, audit, path)) for path in paths)
    shared = Counter(field for _, field, *_ in read)
    headings = frozenset(field for _, field, _, _, kind in read if shared[field] > 1 and kind in {"project", "reference"})
    entries = sorted((f"## {field}\n" if field in headings else "", (stem, index_line)) for stem, field, index_line, _, _ in read)
    text = "\n".join(heading + "".join(f"{line}\n" for _, (_, line) in group) for heading, group in groupby(entries, key=fst))
    sized = (
        _Issue("error" if size > limit else "warning", _INDEX_NAME, 1, f"index: {size} {unit}, {f'load limit {limit}' if size > limit else f'compaction from {limit * 4 // 5}'}")
        for size, (limit, unit) in zip((text.count("\n"), len(text.strip().encode("utf-16-le")) // 2), ((200, "lines"), (25_000, "characters")), strict=True)
        if size * 5 >= limit * 4
    )
    issues = (*foreign, *(*found for _, _, _, found, _ in read), *sized)
    return None if previous == text else text, tuple(sorted(issues, key=lambda issue: (issue.path, issue.line, issue.message)))


def _updated(memory: Path, /) -> tuple[_Issue, ...]:
    text, issues = _indexed(memory)
    if text is not None:
        target = memory / _INDEX_NAME
        with tempfile.TemporaryDirectory(dir=memory, prefix=f".{target.name}.") as staging:
            staged = Path(staging, target.name)
            with staged.open("wb") as handle:
                handle.write(text.encode())
                handle.flush()
                os.fsync(handle.fileno())
            staged.chmod(catch(target.stat, exception=FileNotFoundError)().map(lambda info: info.st_mode).default_value(0o644))
            staged.replace(target)
    return issues


def _graded(issues: Iterable[_Issue], blocking: Container[str], /) -> tuple[_Issue, ...]:
    return tuple(issue if issue.path in blocking else copy.replace(issue, severity="warning") for issue in issues)


def _emitted(rows: tuple[_Row, ...] | None, /) -> int:
    if rows is None:
        return 0
    sys.stdout.buffer.write(msgspec.json.Encoder().encode_lines(rows))
    return int(any(isinstance(row, _Refusal) or (isinstance(row, _Issue) and row.severity == "error") for row in rows))


# --- [REPOSITORY]


@contextmanager
def _opened(memory: Path, /) -> Generator[tuple[pygit2.Repository, bool]]:
    with portalocker.Lock(memory / _LOCK_NAME, "ab", flags=portalocker.LockFlags.EXCLUSIVE):
        fresh = not (memory / ".git").exists()
        repo = pygit2.init_repository(memory, initial_head="main") if fresh else pygit2.Repository(memory)
        exclude = Path(repo.path, "info", "exclude")
        exclude.parent.mkdir(exist_ok=True)
        with exclude.open("a", encoding="utf-8") as handle:
            handle.writelines(f"\n{entry}\n" for entry in (_LOCK_NAME, ".consolidate-lock") if not repo.path_is_ignored(entry))
        yield repo, fresh


def _tree(repo: pygit2.Repository, revision: pygit2.Commit | None, /) -> pygit2.Tree:
    return repo[repo.TreeBuilder().write()].peel(pygit2.Tree) if revision is None else revision.tree


def _staged(index: pygit2.Index, paths: list[str | os.PathLike[str]] | None, /) -> pygit2.Oid:
    index.add_all(paths)
    index.write()
    return index.write_tree()


def _commit(repo: pygit2.Repository, parent: pygit2.Commit | None, tree_id: pygit2.Oid, headline: str, /, *, source: str, reverts: str) -> None:
    sig = catch(lambda: repo.default_signature, exception=KeyError)().default_with(lambda _: pygit2.Signature("dreamweave", "dreamweave@localhost"))
    trailers = {"Session": os.environ.get("CLAUDE_CODE_SESSION_ID", ""), "Source": source, "Reverts": reverts}
    message = f"{headline}\n\n{''.join(f'{key}: {value}\n' for key, value in trailers.items() if value)}"
    repo.create_commit("HEAD", sig, sig, message, tree_id, [] if parent is None else [parent.id])


def _changes(diff: pygit2.Diff, held: Container[str], /) -> tuple[_Change, ...]:
    statuses: dict[pygit2.enums.DeltaStatus, Literal["added", "modified", "deleted"]] = {
        pygit2.enums.DeltaStatus.ADDED: "added",
        pygit2.enums.DeltaStatus.UNTRACKED: "added",
        pygit2.enums.DeltaStatus.DELETED: "deleted",
    }
    return tuple(
        _Change(side.path, side.path.removesuffix(".md"), status, insertions, deletions, side.size, side.path in held)
        for patch in diff
        if patch is not None
        for status in (statuses.get(patch.delta.status, "modified"),)
        for side in (patch.delta.old_file if status == "deleted" else patch.delta.new_file,)
        if side.path != _INDEX_NAME and PurePosixPath(side.path).full_match(_TOPIC)
        for _, insertions, deletions in (patch.line_stats,)
    )


def _committed(memory: Path, /, *, source: str, reverts: str = "", since: str | None = None, remove: str | None = None) -> tuple[_Row, ...]:
    if not memory.is_dir():
        return (_Refusal(f"{memory}: not a directory"),)
    with _opened(memory) as (repo, fresh):
        if remove is not None:
            paths = _topics(memory)
            if (target := next((path for path in paths if path.stem == remove), None)) is None:
                return (_Refusal(f"{remove}.md does not exist"),)
            linkers = sorted(path.stem for path in paths if path != target and any(dest.partition("#")[0] == remove for dest, _, _ in _links(snd(_parts(path.read_text("utf-8-sig", "replace"))))))
            if linkers:
                return (_Refusal(f"{remove} is still linked by {', '.join(linkers)}; update or remove those links first"),)
            target.unlink()
        issues = _updated(memory)
        statuses = repo.status()
        graded = _graded(issues, () if fresh else statuses)
        held = frozenset(issue.path for issue in graded if issue.severity == "error")
        parent = None if repo.head_is_unborn else repo.head.peel(pygit2.Commit)
        current = _tree(repo, parent)
        base = current if since is None else repo.revparse_single(since).peel(pygit2.Tree)
        changes = _changes(base.diff_to_workdir(pygit2.enums.DiffOption.INCLUDE_UNTRACKED | pygit2.enums.DiffOption.SHOW_UNTRACKED_CONTENT), held)
        committed = sorted(statuses.keys() - held)
        if committed and (tree_id := _staged(repo.index, [*committed])) != current.id:
            topics = [path.removesuffix(".md") for path in committed if path != _INDEX_NAME]
            _commit(repo, parent, tree_id, f"Update {next(iter(topics), _INDEX_NAME) if len(topics) < 2 else f'{len(topics)} files'}", source=source, reverts=reverts.lower())
        return (*graded, *changes, *_head(repo))


def _head(repo: pygit2.Repository, /) -> tuple[_Head, ...]:
    return () if repo.head_is_unborn else (_Head(str(repo.head.target)),)


def _reversal(repo: pygit2.Repository, /) -> Result[tuple[pygit2.Commit, pygit2.Commit, pygit2.Tree, list[str]], _Refusal]:
    match repo.head_is_unborn, sorted(repo.status()):
        case True, _:
            return Error(_Refusal("undo: repository has no commits"))
        case _, [_, *_] as dirty:
            return Error(_Refusal(f"undo: working tree has uncommitted changes: {', '.join(dirty)}"))
        case _:
            head = repo.head.peel(pygit2.Commit)
    newest = repo.walk(head.id, pygit2.enums.SortMode.TOPOLOGICAL | pygit2.enums.SortMode.TIME)
    trailers = ((commit, commit.message_trailers) for commit in newest)
    steps = ((frozenset({trailer.get("Reverts", "").lower()}), commit, trailer.get("Source")) for commit, trailer in trailers)
    walked = accumulate(steps, lambda previous, current: (previous[0] | current[0], current[1], current[2]))
    match next((commit for reverted, commit, source in walked if source == "dream" and str(commit.id) not in reverted), None):
        case None:
            return Error(_Refusal("undo: no un-reverted dream commit found"))
        case target:
            before = _tree(repo, next(iter(target.parents), None))
    undone = frozenset(delta.new_file.path for delta in before.diff_to_tree(target.tree).deltas) - {_INDEX_NAME}
    drifted = undone.intersection(delta.new_file.path for delta in target.tree.diff_to_tree(head.tree).deltas)
    match sorted(drifted):
        case []:
            return Ok((head, target, before, sorted(undone)))
        case paths:
            return Error(_Refusal(f"undo: drifted since {target.short_id}: {', '.join(paths)}"))


# --- [COMPOSITION] ----------------------------------------------------------------------

app = App(help=__doc__, result_action=(_emitted, "sys_exit"), default_parameter=Parameter(negative=()), version_flags=())


@app.default
def commit(
    memory: Path,
    /,
    *,
    source: _Source = "manual",
    reverts: Annotated[str, Parameter(env_var="DREAMWEAVE_REVERTS", validator=lambda _, value: msgspec.convert(value, _Oid))] = "",
    since: str | None = None,
) -> tuple[_Row, ...]:
    """Validate memory files, regenerate MEMORY.md, and commit every change free of errors under the folder lock.

    Args:
        memory: Memory directory.
        source: Commit Source trailer.
        reverts: Optional 40-hex Reverts trailer OID.
        since: Commit the Change rows diff from, HEAD when absent.

    Returns:
        Issue, change, and head rows, erring when an error holds a changed file back, or the refusal of a missing folder.
    """
    return _committed(memory, source=source, reverts=reverts, since=since)


@app.command(name="--remove")
def remove(memory: Path, stem: str, /, *, source: _Source = "manual") -> tuple[_Row, ...]:
    """Remove a memory file no other memory links to, then index and commit the folder under one lock.

    Args:
        memory: Memory directory.
        stem: File name of the memory without its extension.
        source: Commit Source trailer.

    Returns:
        Rows of the commit, or the refusal that kept the file.
    """
    return _committed(memory, source=source, remove=stem)


@app.command(name="--check")
def check(memory: Path, /, *, root: Path | None = None, stale: int = 60) -> tuple[_Row, ...]:
    """Audit all files without a lock, write, or commit.

    Args:
        memory: Memory directory.
        root: Workspace that (sourced: <path>) marks outside code blocks name files of.
        stale: Days after which a (tried <date>) mark is stale, as the memory skill states.

    Returns:
        Issue rows of every file, or the refusal of a missing folder.
    """
    return snd(_indexed(memory, partial(_audited, root=root, stale=stale, today=datetime.now(UTC).date()))) if memory.is_dir() else (_Refusal(f"{memory}: not a directory"),)


@app.command(name="--undo")
def undo(memory: Path, /) -> tuple[_Row, ...]:
    """Revert the latest un-reverted dream commit when no file it touched drifted since.

    Args:
        memory: Memory directory.

    Returns:
        Warning, change, reverted, and head rows, or the refusal that kept the commit.
    """
    if not (memory / ".git").exists():
        return (_Refusal(f"undo: no git repository in {memory}"),)
    with _opened(memory) as (repo, _):
        match _reversal(repo):
            case Error(refusal):
                return (refusal,)
            case Ok((head, target, before, undone)):
                if undone:
                    repo.checkout_tree(before, strategy=pygit2.enums.CheckoutStrategy.SAFE | pygit2.enums.CheckoutStrategy.DISABLE_PATHSPEC_MATCH, paths=undone)
                issues = _updated(memory)
                tree_id = _staged(repo.index, None)
                _commit(repo, head, tree_id, f"Undo dream {target.short_id}", source="undo", reverts=str(target.id))
                return (*_graded(issues, ()), *_changes(head.tree.diff_to_tree(repo[tree_id].peel(pygit2.Tree)), ()), _Reverted(target.short_id), *_head(repo))


# --- [ENTRY_POINTS] ---------------------------------------------------------------------

if __name__ == "__main__":
    app()
