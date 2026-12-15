#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["expression", "msgspec", "portalocker", "pygit2", "pyromark", "pyyaml", "types-pyyaml"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Validates memory files, regenerates MEMORY.md from their descriptions, commits or reverts the folder, and prints JSON Lines rows."""

from contextlib import contextmanager
import os
import sys
from typing import Annotated, Literal
lazy import argparse
lazy from bisect import bisect_left
lazy from collections import Counter
lazy from collections.abc import Callable, Container, Generator, Iterator, Sequence
lazy from itertools import accumulate, groupby
lazy from pathlib import Path
lazy import re
lazy import tempfile
lazy import textwrap

from expression import Error, Ok, Result
from expression.extra.result import catch
import msgspec
lazy import portalocker
lazy import pygit2
lazy import pyromark
lazy import yaml
lazy from yaml.cyaml import CSafeLoader

# --- [TYPES] ----------------------------------------------------------------------------

type _Kind = Literal["user", "feedback", "project", "reference"]
type _Text = Annotated[str, msgspec.Meta(pattern=r"\S")]
type _Row = _Issue | _Change | _Head | _Reverted | _Refusal

# --- [CONSTANTS] ------------------------------------------------------------------------

_INDEX_NAME = "MEMORY.md"
_LOCK_NAME = ".dreamweave.lock"
_FRONTMATTER_LIMIT = 30
_DESCRIPTION_LIMIT = 150
_RECALL_BYTES = 4096
_ENCODER = msgspec.json.Encoder()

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

    @property
    def hook(self) -> str:
        return " ".join(self.description.split())


class _Finding(msgspec.Struct, frozen=True, order=True, gc=False):
    path: str
    line: int
    message: str
    blocking: bool = True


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
    held: bool


class _Head(msgspec.Struct, frozen=True, gc=False, tag="Head", tag_field="_tag"):
    commit: str


class _Reverted(msgspec.Struct, frozen=True, gc=False, tag="Reverted", tag_field="_tag"):
    commit: str


class _Refusal(msgspec.Struct, frozen=True, gc=False, tag="Refusal", tag_field="_tag"):
    message: str


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOCK]


@contextmanager
def _locked(memory: Path, /) -> Generator[None]:
    with (memory / _LOCK_NAME).open("ab") as handle:
        portalocker.lock(handle, portalocker.LockFlags.EXCLUSIVE)
        yield


# --- [REPOSITORY]


def _ensure_excludes(repo: pygit2.Repository, /) -> None:
    exclude = Path(repo.path, "info", "exclude")
    exclude.parent.mkdir(exist_ok=True)
    with exclude.open("a", encoding="utf-8") as handle:
        handle.writelines(f"\n{entry}\n" for entry in (_LOCK_NAME, ".consolidate-lock") if not repo.path_is_ignored(entry))


def _tree(repo: pygit2.Repository, revision: pygit2.Object | pygit2.Commit | pygit2.Reference | None, /) -> pygit2.Tree:
    return repo[repo.TreeBuilder().write()].peel(pygit2.Tree) if revision is None else revision.peel(pygit2.Tree)


def _commit(repo: pygit2.Repository, tree_id: pygit2.Oid, headline: str, /, *, source: str, reverts: str) -> None:
    sig = catch(lambda: repo.default_signature, exception=KeyError)().default_with(lambda _: pygit2.Signature("dreamweave", "dreamweave@localhost"))
    trailers = {"Session": os.environ.get("CLAUDE_CODE_SESSION_ID", ""), "Source": source, "Reverts": reverts}
    message = f"{headline}\n\n{''.join(f'{key}: {value}\n' for key, value in trailers.items() if value)}"
    repo.create_commit("HEAD", sig, sig, message, tree_id, [] if repo.head_is_unborn else [repo.head.peel(pygit2.Commit).id])


def _write_atomic(target: Path, held: str, text: str, /) -> None:
    match text == held:
        case False:
            with tempfile.TemporaryDirectory(dir=target.parent, prefix=f".{target.name}.") as directory:
                staged = Path(directory, target.name)
                with staged.open("wb") as handle:
                    handle.write(text.encode())
                    handle.flush()
                    os.fsync(handle.fileno())
                mode = catch(target.stat, exception=FileNotFoundError)().map(lambda info: info.st_mode).default_value(0o644)
                staged.chmod(mode)
                staged.replace(target)
        case _:
            pass


# --- [VALIDATION]


def _parse_entry(text: str, /) -> tuple[Result[_Frontmatter, tuple[int, str]], tuple[tuple[str, bool, int], ...]]:
    def linked(event: object, /) -> tuple[str, bool] | None:
        match event:
            case {
                "Start": (
                    {"Link": {"link_type": {"WikiLink": {"has_pothole": bool(pothole)}}, "dest_url": str(dest)}}
                    | {"Image": {"link_type": {"WikiLink": {"has_pothole": bool(pothole)}}, "dest_url": str(dest)}}
                )
            }:
                return dest, pothole
            case _:
                return None

    found = re.match(r"---\r?\n((?s:.*?))(?:^(---|\.\.\.)\r?(?:\n|\Z)|\Z)", text, re.MULTILINE)
    body = text if found is None else "\n" * found[0].count("\n") + text[found.end() :]
    links = tuple(
        (dest, pothole, bisect_left(newlines, rng["start"]) + 1)
        for newlines in ((tuple(hit.start() for hit in re.finditer(rb"\n", body.encode())),) if "[[" in body else ())
        for event, rng in pyromark.events_with_range(body, options=pyromark.Options.ENABLE_WIKILINKS)
        if (link := linked(event)) is not None
        for dest, pothole in (link,)
    )
    match found:
        case None:
            return Error((1, "absent")), links
        case re.Match() as hit:
            closing = hit[1].count("\n") + 2
            match hit[2]:
                case None:
                    return Error((1, "unclosed opening '---'")), links
                case "...":
                    return Error((closing, "closed with '...' instead of '---'")), links
                case _ if closing > _FRONTMATTER_LIMIT:
                    return Error((1, f"past line {_FRONTMATTER_LIMIT}, where the harness stops reading")), links
                case _:

                    def parsed_header() -> Result[_Frontmatter, yaml.YAMLError | ValueError | msgspec.ValidationError]:
                        try:
                            return Ok(msgspec.convert(yaml.load(hit[1], Loader=CSafeLoader), _Frontmatter))
                        except (yaml.YAMLError, msgspec.ValidationError, ValueError) as error:
                            return Error(error)

                    match parsed_header():
                        case Ok(ok=parsed):
                            return Ok(parsed), links
                        case Error(error=yaml.MarkedYAMLError(problem=str(problem), problem_mark=mark)) if mark is not None:
                            return Error((mark.line + 2, problem)), links
                        case Error(error=error):
                            return Error((1, str(error))), links


# --- [INDEXING]


def _build_index(memory: Path, /) -> tuple[str, str, tuple[_Finding, ...]]:
    previous = "".join(path.read_text(encoding="utf-8") for path in memory.glob(_INDEX_NAME))
    lines = tuple((number, line, re.fullmatch(r"## [^\s#]+|- \[([^\]\n]+)\]\(\1\.md\)(?: — .+)?", line)) for number, line in enumerate(previous.split("\n"), 1) if line.strip())
    listed = frozendict({hit[1]: line for _, line, hit in lines if hit and hit[1]})
    foreign = (_Finding(_INDEX_NAME, number, f"line dropped: {textwrap.shorten(line, _DESCRIPTION_LIMIT)}", blocking=False) for number, line, hit in lines if not hit)
    paths = frozendict({path.stem: path for path in memory.glob("[!.]*.md") if path.name != _INDEX_NAME})
    read = tuple(
        (
            stem.partition("-")[0],
            stem,
            header.map(lambda front: f"- [{stem}]({path.name}) — {front.hook}").default_with(lambda _: listed.get(stem, f"- [{stem}]({path.name})")),
            (
                *(
                    _Finding(path.name, line, message)
                    for refused, line, message in (
                        *header.map(
                            lambda front: (
                                (front.name != stem, 1, f"name: {front.name}, file stem {stem}"),
                                ("\n" in front.description.strip(), 1, "description: more than one line"),
                                (len(front.hook) > _DESCRIPTION_LIMIT, 1, f"description: {len(front.hook)} characters, limit {_DESCRIPTION_LIMIT}"),
                            )
                        ).default_with(lambda refusal: ((True, *refusal),)),
                        *(
                            row
                            for dest, pothole, line in parsed.map(lambda entry: entry[1]).default_value(())
                            for row in (
                                (pothole, line, f"link [[{dest}|...]]: aliased wikilink forbidden"),
                                ("#" in dest, line, f"link [[{dest}]]: section anchor forbidden"),
                                ("#" not in dest and dest not in paths, line, f"link [[{dest}]]: no memory file"),
                            )
                        ),
                    )
                    if refused
                ),
                *((_Finding(path.name, 1, f"file: {len(raw)} bytes, recall limit {_RECALL_BYTES}", blocking=False),) if len(raw) > _RECALL_BYTES else ()),
            ),
            header.map(lambda front: front.type).default_value(None),
        )
        for stem, path in paths.items()
        for raw in (path.read_bytes(),)
        for parsed in (catch(raw.decode, exception=UnicodeDecodeError)("utf-8-sig").map(_parse_entry),)
        for header in (
            parsed.map_error(lambda _: (1, "encoding: invalid UTF-8")).bind(
                lambda entry: entry[0].map_error(lambda refused: (refused[0], f"frontmatter: {refused[1]}, index line {'kept' if stem in listed else 'bare'}"))
            ),
        )
    )
    shared = Counter(field for field, *_ in read)
    headings = frozendict({field: f"## {field}\n" for field, *_, kind in read if shared[field] > 1 and kind in {"project", "reference"}})
    entries = sorted((headings.get(field, ""), stem, index_line) for field, stem, index_line, *_ in read)
    text = "\n".join(heading + "".join(f"{line}\n" for *_, line in group) for heading, group in groupby(entries, key=lambda entry: entry[0]))
    sized = (
        _Finding(_INDEX_NAME, 1, f"index: {size} {unit}, {f'load limit {limit}' if size > limit else f'compaction from {limit * 4 // 5}'}", blocking=size > limit)
        for size, (limit, unit) in zip((text.count("\n"), len(text.strip().encode("utf-16-le")) // 2), ((200, "lines"), (25_000, "characters")), strict=True)
        if size * 5 >= limit * 4
    )
    return previous, text, tuple(sorted((*foreign, *(*found for *_, found, _ in read), *sized)))


def _graded(findings: Sequence[_Finding], blocks: Callable[[_Finding], bool], /) -> tuple[_Issue, ...]:
    return tuple(_Issue("error" if blocks(finding) else "warning", finding.path, finding.line, finding.message) for finding in findings)


def _fails(row: _Row, /) -> bool:
    match row:
        case _Issue(severity="error") | _Refusal():
            return True
        case _:
            return False


def _emit(*rows: _Row) -> int:
    sys.stdout.buffer.write(_ENCODER.encode_lines(rows))
    return int(any(map(_fails, rows)))


def _is_topic(path: str, /) -> bool:
    return path.endswith(".md") and not path.startswith(".") and "/" not in path and path != _INDEX_NAME


def _changes(diff: pygit2.Diff, held: Container[str], /) -> Iterator[_Change]:
    def change(patch: pygit2.Patch, /) -> _Change | None:
        match patch:
            case pygit2.Patch(delta=pygit2.DiffDelta(status=pygit2.enums.DeltaStatus.DELETED, old_file=side), line_stats=(_, insertions, deletions)) if _is_topic(side.path):
                return _Change(side.path, side.path.removesuffix(".md"), "deleted", insertions, deletions, side.size, side.path in held)
            case pygit2.Patch(delta=pygit2.DiffDelta(status=status, new_file=side), line_stats=(_, insertions, deletions)) if _is_topic(side.path):
                added = status in {pygit2.enums.DeltaStatus.ADDED, pygit2.enums.DeltaStatus.UNTRACKED}
                return _Change(side.path, side.path.removesuffix(".md"), "added" if added else "modified", insertions, deletions, side.size, side.path in held)
            case _:
                return None

    return (row for patch in diff if patch is not None and (row := change(patch)) is not None)


def _head(repo: pygit2.Repository, /) -> tuple[_Head, ...]:
    return () if repo.head_is_unborn else (_Head(str(repo.head.target)),)


# --- [COMPOSITION] ----------------------------------------------------------------------


def main(argv: Sequence[str] | None = None, /) -> int:
    """Validate memory files, regenerate MEMORY.md, and commit or revert the folder, printing one JSON row per finding, change, and commit."""
    parser = argparse.ArgumentParser(description=main.__doc__)
    parser.add_argument("memory", type=Path, help="Memory directory.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="Audit all files without writing or committing.")
    mode.add_argument("--undo", action="store_true", help="Atomically revert the latest un-reverted dream commit.")
    parser.add_argument("--source", default=os.environ.get("DREAMWEAVE_SOURCE", "manual"), help="Commit Source trailer.")
    parser.add_argument("--reverts", default=os.environ.get("DREAMWEAVE_REVERTS", ""), help="Optional 40-hex Reverts trailer OID.")
    parser.add_argument("--since", help="Commit the Change rows diff from, HEAD when absent.")
    match parser.parse_args(argv):
        case argparse.Namespace(reverts=reverts) if re.fullmatch(r"(?:[0-9a-fA-F]{40})?", reverts) is None:
            return parser.error("--reverts must be a 40-character hexadecimal OID")
        case argparse.Namespace(undo=True, memory=memory) if not (memory / ".git").exists():
            return _emit(_Refusal(f"undo: no git repository in {memory}"))
        case argparse.Namespace(undo=True, memory=memory):
            with _locked(memory):
                repo = pygit2.Repository(memory)
                _ensure_excludes(repo)
                match repo.head_is_unborn, sorted(repo.status()):
                    case True, _:
                        return _emit(_Refusal("undo: repository has no commits"))
                    case _, [_, *_] as dirty:
                        return _emit(_Refusal(f"undo: working tree has uncommitted changes: {', '.join(dirty)}"))
                    case _:
                        pass
                head = repo.head.peel(pygit2.Commit)
                newest = repo.walk(head.id, pygit2.enums.SortMode.TOPOLOGICAL | pygit2.enums.SortMode.TIME)
                walked = accumulate(newest, lambda held, commit: (held[0] | {commit.message_trailers.get("Reverts", "").lower()}, commit), initial=(frozenset[str](), head))
                target = next((commit for reverted, commit in walked if commit.message_trailers.get("Source") == "dream" and str(commit.id) not in reverted), None)
                match target:
                    case None:
                        return _emit(_Refusal("undo: no un-reverted dream commit found"))
                    case _:
                        pass
                before = _tree(repo, target.parents[0] if target.parents else None)
                undone = frozenset(delta.new_file.path for delta in before.diff_to_tree(target.tree).deltas if delta.new_file.path != _INDEX_NAME)
                match sorted(undone & {delta.new_file.path for delta in target.tree.diff_to_tree(head.tree).deltas}), undone:
                    case [_, *_] as drifted, _:
                        return _emit(_Refusal(f"undo: drifted since {target.short_id}: {', '.join(drifted)}"))
                    case _, paths if paths:
                        repo.checkout_tree(before, strategy=pygit2.enums.CheckoutStrategy.SAFE | pygit2.enums.CheckoutStrategy.DISABLE_PATHSPEC_MATCH, paths=[*paths])
                    case _:
                        pass
                previous, text, findings = _build_index(memory)
                _write_atomic(memory / _INDEX_NAME, previous, text)
                repo.index.add_all()
                repo.index.write()
                tree_id = repo.index.write_tree()
                _commit(repo, tree_id, f"Undo dream {target.short_id}", source="undo", reverts=str(target.id))
                _emit(*_graded(findings, lambda _: False), *_changes(head.tree.diff_to_tree(repo[tree_id].peel(pygit2.Tree)), ()), _Reverted(target.short_id), *_head(repo))
                return 0
        case argparse.Namespace(memory=memory) if not memory.is_dir():
            return _emit(_Refusal(f"{memory}: not a directory"))
        case argparse.Namespace(check=True, memory=memory):
            return _emit(*_graded(_build_index(memory)[2], lambda finding: finding.blocking))
        case argparse.Namespace(memory=memory, source=source, reverts=reverts, since=since):
            with _locked(memory):
                fresh = not (memory / ".git").exists()
                repo = pygit2.init_repository(memory, initial_head="main") if fresh else pygit2.Repository(memory)
                match fresh:
                    case True:
                        repo.config["commit.gpgsign"] = False
                    case _:
                        pass
                _ensure_excludes(repo)
                previous, text, findings = _build_index(memory)
                _write_atomic(memory / _INDEX_NAME, previous, text)
                statuses = repo.status()
                issues = _graded(findings, lambda finding: finding.blocking and not fresh and finding.path in statuses)
                held = frozenset(issue.path for issue in issues if issue.severity == "error")
                base = _tree(repo, repo.revparse_single(since) if since is not None else None if repo.head_is_unborn else repo.head)
                changes = tuple(_changes(base.diff_to_workdir(pygit2.enums.DiffOption.INCLUDE_UNTRACKED | pygit2.enums.DiffOption.SHOW_UNTRACKED_CONTENT), held))
                committed = sorted(statuses.keys() - held)
                match committed:
                    case []:
                        pass
                    case _:
                        topics = [path.removesuffix(".md") for path in committed if path != _INDEX_NAME]
                        headline = f"Update {topics[0] if len(topics) == 1 else f'{len(topics)} files' if topics else _INDEX_NAME}"
                        repo.index.add_all([*committed])
                        repo.index.write()
                        tree_id = repo.index.write_tree()
                        match repo.head_is_unborn or repo.head.peel(pygit2.Tree).id != tree_id:
                            case True:
                                _commit(repo, tree_id, headline, source=source, reverts=reverts.lower())
                            case _:
                                pass
                return _emit(*issues, *changes, *_head(repo))


if __name__ == "__main__":
    sys.exit(main())
