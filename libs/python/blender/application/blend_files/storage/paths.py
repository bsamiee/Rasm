"""External references, export paths and reversible rebasing."""

from collections import Counter
from collections.abc import Callable, Mapping
from functools import cache, partial
import os
from pathlib import Path
from typing import Literal

import bpy
from bpy_extras.io_utils import path_reference
import msgspec

from rasm.datablocks.ids.references import IdReference
from rasm.records.faults import Outcome
from rasm.records.files import copy_files

# --- [TYPES] ----------------------------------------------------------------------------


class Rebased(msgspec.Struct, frozen=True, kw_only=True):
    """Paths under source directory moved under another directory."""

    source: Path
    target: Path


class ExternalPath(msgspec.Struct, frozen=True, kw_only=True):
    """A resolved external occurrence and its metadata, borrowed from one BlendData."""

    owner: bpy.types.ID
    path: Path
    metadata: bpy.types.BlendDataPathMeta


# --- [OPERATIONS] -----------------------------------------------------------------------


def absolute_path(owner: bpy.types.ID, path: str, /, *, data: bpy.types.BlendData | None = None) -> Path:
    """Resolves a path in its owning blend, including indirect libraries stored relative to Main."""
    start = Path((bpy.data if data is None else data).filepath).parent
    library = owner.library
    base = start if library is None else Path(bpy.path.abspath(library.filepath, start=str(start))).parent
    return Path(os.path.abspath(bpy.path.abspath(path, start=str(base))))


def external_paths(*, subset: set[bpy.types.ID] | None = None, visit_types: set[str] | None = None, data: bpy.types.BlendData | None = None, caches: bool = False) -> tuple[ExternalPath, ...]:
    """Reads concrete external references, omitting embedded libraries and optional generated caches."""
    database = bpy.data if data is None else data
    paths: list[ExternalPath] = []

    def visited(owner: bpy.types.ID, path: str, meta: bpy.types.BlendDataPathMeta) -> None:
        if not (isinstance(owner, bpy.types.Library) and (owner.is_archive or (not owner.users_id and owner.archive_libraries))):
            paths.append(ExternalPath(owner=owner, path=absolute_path(owner, path, data=database), metadata=meta))

    flags = {"SKIP_PACKED", "SKIP_WEAK_REFERENCES", "EXPAND_TOKENS", "EXPAND_SEQUENCES"}
    database.file_path_foreach(visited, subset=subset, visit_types=visit_types, flags=flags | ({"EXPAND_CACHES"} if caches else set()))
    return tuple(paths)


def relinked(
    relink: Rebased | Mapping[tuple[IdReference[bpy.types.ID], str, int], str] | Callable[[bpy.types.ID, str, bpy.types.BlendDataPathMeta], str | None],
    /,
    *,
    subset: set[bpy.types.ID] | None = None,
    visit_types: set[str] | None = None,
    data: bpy.types.BlendData | None = None,
    reload: bool = False,
) -> dict[tuple[IdReference[bpy.types.ID], str, int], str]:
    """Rewrites native path occurrences or restores an inverse in the same traversal scope."""
    originals: dict[tuple[IdReference[bpy.types.ID], str, int], str] = {}
    slots: Counter[bpy.types.ID] = Counter()
    database = bpy.data if data is None else data
    start = str(Path(database.filepath).parent)

    @cache
    def identified(owner: bpy.types.ID, /) -> IdReference[bpy.types.ID]:
        return IdReference.of(owner, data=database)

    def moved(source: Path, target: Path, owner: bpy.types.ID, path: str, _slot: int, _meta: bpy.types.BlendDataPathMeta) -> str | None:
        absolute = absolute_path(owner, path, data=database)
        if not absolute.is_relative_to(source):
            return None
        location = target / absolute.relative_to(source)
        return bpy.path.relpath(str(location), start=start) if path.startswith("//") and location.anchor == absolute.anchor else str(location)

    destination: Callable[[bpy.types.ID, str, int, bpy.types.BlendDataPathMeta], object]
    match relink:
        case Rebased(source=source, target=target):
            destination = partial(moved, Path(os.path.abspath(source)), Path(os.path.abspath(target)))
        case Mapping() as lookup:
            destination = lambda owner, path, slot, _meta: lookup.get((identified(owner), path, slot))
        case rewrite:
            destination = lambda owner, path, _slot, meta: rewrite(owner, path, meta)

    def visited(owner: bpy.types.ID, path: str, meta: bpy.types.BlendDataPathMeta) -> str | None:
        slot = slots[owner]
        slots[owner] += 1
        match None if meta.is_readonly else destination(owner, path, slot, meta):
            case str(new) if new != path:
                originals[identified(owner), new, slot] = path
                return new
            case _:
                return None

    flags = {"SKIP_PACKED", "SKIP_WEAK_REFERENCES", "SKIP_LINKED"}
    database.file_path_foreach(visited, subset=subset, visit_types=visit_types, flags=flags | ({"RELOAD_EDITED"} if reload else set()))
    return originals


def referenced(
    filepath: str, destination: Path, /, *, mode: Literal["AUTO", "ABSOLUTE", "RELATIVE", "MATCH", "STRIP", "COPY"] = "AUTO", copy_subdir: str = "", library: bpy.types.Library | None = None
) -> Outcome[str]:
    """Resolves a Blender export reference and copies its source when requested."""
    copies: set[tuple[str, str]] = set()
    path = path_reference(filepath, bpy.path.abspath("//"), str(destination), mode=mode, copy_subdir=copy_subdir, copy_set=copies, library=library)
    return copy_files((Path(source), Path(target)) for source, target in copies).map(lambda _: path)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ExternalPath", "Rebased", "absolute_path", "external_paths", "referenced", "relinked"]
