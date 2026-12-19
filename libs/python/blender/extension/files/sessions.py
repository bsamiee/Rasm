"""Blender session file state, saves, and reversible path rebasing."""

from collections import Counter
from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from dataclasses import dataclass
from functools import cache, partial
import os
from pathlib import Path
from typing import Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.records.faults import Fault, Outcome
from rasm.records.stores import folder_made

from ..commands.native import called, Operation, Setting
from ..data.ids.references import Handle
from ..data.rna.descriptors import Value
from ..data.rna.paths import rna_definition, RnaPath, Struct
from ..data.rna.snapshots import assigned
from ..errors import HostReason

# --- [MODELS] ---------------------------------------------------------------------------


class BlendFile(msgspec.Struct, frozen=True, kw_only=True):
    """Session file state safe across loads."""

    path: Option[Path]
    dirty: bool
    version: tuple[int, int, int]
    autopack: bool
    blocked: Option[str]
    project: Path | None = None

    @classmethod
    def read(cls, data: bpy.types.BlendData | None = None, /) -> Self:
        """Returns current file state."""
        data = bpy.data if data is None else data
        version = data.version
        return cls(
            path=option.of_optional(data.filepath or None).map(Path),
            dirty=data.is_dirty,
            version=(version[0], version[1], version[2]),
            autopack=data.use_autopack,
            blocked=option.of_optional(bpy.app.autoexec_fail_message or None),
            project=Path(project.root_path) if (project := data.project) is not None else None,
        )


class Rebased(msgspec.Struct, frozen=True, kw_only=True):
    """Paths under source directory moved under another directory."""

    source: Path
    target: Path


class ExternalPath(msgspec.Struct, frozen=True, kw_only=True):
    """A resolved external occurrence and its metadata, borrowed from one BlendData."""

    owner: bpy.types.ID
    path: Path
    metadata: bpy.types.BlendDataPathMeta


@dataclass(slots=True, kw_only=True, eq=False)
class Pending[T]:
    """A file operation advanced by the main-thread scheduler."""

    target: Path
    poll: Callable[[], Outcome[Option[T]]]
    finished: Callable[[Outcome[T]], Outcome[object] | None] | None
    cancel: Callable[[], None] = lambda: None

    def advanced(self) -> Outcome[Option[Self]]:
        """Polls once and returns a continuation while work remains."""
        if self.finished is None:
            return Ok(NOTHING)
        try:
            step = self.poll()
        except (OSError, ReferenceError, RuntimeError) as cause:
            step = Error(Fault.of(HostReason.REFUSED, self.target, cause))
        match step:
            case Ok(Some(value)):
                return self._finish(Ok(value)).map(lambda _: NOTHING)
            case Ok():
                return Ok(Some(self))
            case Error() as error:
                return self._finish(error).map(lambda _: NOTHING)

    def close(self) -> None:
        """Cancels outstanding work and reports cancellation."""
        if self.finished is None:
            return
        cancelled = Fault.of(HostReason.CANCELLED, self.target)
        try:
            self.cancel()
        finally:
            answer = self._finish(Error(cancelled))
        match answer:
            case Error(faults) if faults == cancelled:
                return
            case result:
                restored(result)

    def _finish(self, result: Outcome[T], /) -> Outcome[object]:
        callback, self.finished = self.finished, None
        reported = callback(result) if callback is not None else None
        return result if reported is None else reported


# --- [OPERATIONS] -----------------------------------------------------------------------


def saved(path: Path, operator: Operation, /, **params: Setting) -> Outcome[Path]:
    """Saves the session through a save operator and its keywords, returning the file written."""
    return folder_made(path.parent).bind(lambda _: called(operator, {**params, "filepath": str(path)})).map(lambda _: path if params.get("copy") is True else Path(bpy.data.filepath))


def restored(result: Outcome[object], /) -> None:
    match result:
        case Error(faults):
            raise RuntimeError("\n".join(fault.message for fault in faults))
        case Ok():
            return


def edited(scope: ExitStack, owner: Struct, members: Mapping[str, Value], /, *coupled: str) -> Outcome[None]:
    prior = values_of(owner, (*members, *coupled))
    scope.callback(lambda: restored(assigned(owner, prior)))
    return assigned(owner, {(name,): value for name, value in members.items()})


def values_of(owner: Struct, names: Iterable[str], /) -> dict[RnaPath, Value]:
    properties = rna_definition(owner).properties
    return {(name,): getattr(owner, name) for name in names if name in properties}


# --- [PATHS]


def absolute_path(owner: bpy.types.ID, path: str, /, *, data: bpy.types.BlendData | None = None) -> Path:
    """Resolves a path in its owning blend, including indirect libraries stored relative to Main."""
    start = Path((bpy.data if data is None else data).filepath).parent
    library = owner.library
    base = start if library is None else Path(bpy.path.abspath(library.filepath, start=str(start))).parent
    return Path(os.path.abspath(bpy.path.abspath(path, start=str(base))))


def external_paths(*, subset: set[bpy.types.ID] | None = None, data: bpy.types.BlendData | None = None, caches: bool = False) -> tuple[ExternalPath, ...]:
    """Reads concrete external references, omitting embedded libraries and optional generated caches."""
    database = bpy.data if data is None else data
    paths: list[ExternalPath] = []

    def visited(owner: bpy.types.ID, path: str, meta: bpy.types.BlendDataPathMeta) -> None:
        if not (isinstance(owner, bpy.types.Library) and (owner.is_archive or (not owner.users_id and owner.archive_libraries))):
            paths.append(ExternalPath(owner=owner, path=absolute_path(owner, path, data=database), metadata=meta))

    database.file_path_foreach(visited, subset=subset, flags={"SKIP_PACKED", "SKIP_WEAK_REFERENCES", "EXPAND_TOKENS", "EXPAND_SEQUENCES", *({"EXPAND_CACHES"} if caches else ())})
    return tuple(paths)


def relinked(
    relink: Rebased | Mapping[tuple[Handle[bpy.types.ID], str, int], str], /, *, subset: set[bpy.types.ID] | None = None, data: bpy.types.BlendData | None = None
) -> dict[tuple[Handle[bpy.types.ID], str, int], str]:
    """Rewrites native path occurrences or restores an inverse in the same traversal scope."""
    originals: dict[tuple[Handle[bpy.types.ID], str, int], str] = {}
    slots: Counter[bpy.types.ID] = Counter()
    database = bpy.data if data is None else data
    start = str(Path(database.filepath).parent)

    @cache
    def identified(owner: bpy.types.ID, /) -> Handle[bpy.types.ID]:
        return Handle.of(owner, data=database)

    def moved(source: Path, target: Path, owner: bpy.types.ID, path: str, _slot: int) -> str | None:
        absolute = absolute_path(owner, path, data=database)
        if not absolute.is_relative_to(source):
            return None
        location = target / absolute.relative_to(source)
        return bpy.path.relpath(str(location), start=start) if path.startswith("//") and location.anchor == absolute.anchor else str(location)

    destination: Callable[[bpy.types.ID, str, int], str | None]
    if isinstance(relink, Rebased):
        source, target = (Path(os.path.abspath(path)) for path in (relink.source, relink.target))
        destination = partial(moved, source, target)
    else:

        def restore(owner: bpy.types.ID, path: str, slot: int) -> str | None:
            return relink.get((identified(owner), path, slot))

        destination = restore

    def visited(owner: bpy.types.ID, path: str, meta: bpy.types.BlendDataPathMeta) -> str | None:
        slot = slots[owner]
        slots[owner] += 1
        match None if meta.is_readonly else destination(owner, path, slot):
            case str(new) if new != path:
                originals[identified(owner), new, slot] = path
                return new
            case _:
                return None

    database.file_path_foreach(visited, subset=subset, flags={"SKIP_PACKED", "SKIP_WEAK_REFERENCES", "SKIP_LINKED"})
    return originals


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BlendFile", "ExternalPath", "Pending", "Rebased", "absolute_path", "external_paths", "relinked", "saved"]
