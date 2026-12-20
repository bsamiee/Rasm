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

from rasm.datablocks.ids.references import Handle
from rasm.records.faults import Outcome
from rasm.records.stores import files_copied


class Rebased(msgspec.Struct, frozen=True, kw_only=True):
    """Paths under source directory moved under another directory."""

    source: Path
    target: Path


class ExternalPath(msgspec.Struct, frozen=True, kw_only=True):
    """A resolved external occurrence and its metadata, borrowed from one BlendData."""

    owner: bpy.types.ID
    path: Path
    metadata: bpy.types.BlendDataPathMeta


# --- [OPERATIONS] ----------------------------------------------------------------------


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


def referenced(
    filepath: str, destination: Path, /, *, mode: Literal["AUTO", "ABSOLUTE", "RELATIVE", "MATCH", "STRIP", "COPY"] = "AUTO", copy_subdir: str = "", library: bpy.types.Library | None = None
) -> Outcome[str]:
    """Resolves a Blender export reference and copies its source when requested."""
    copies: set[tuple[str, str]] = set()
    path = path_reference(filepath, bpy.path.abspath("//"), str(destination), mode=mode, copy_subdir=copy_subdir, copy_set=copies, library=library)
    return files_copied((Path(source), Path(target)) for source, target in copies).map(lambda _: path)


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["ExternalPath", "Rebased", "absolute_path", "external_paths", "referenced", "relinked"]
