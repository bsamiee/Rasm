"""Files a blend reads from disk: finding them, moving them and undoing the move."""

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


class ExternalFile(msgspec.Struct, frozen=True, kw_only=True):
    """File a data-block reads and Blender's facts about its path, valid while the data-block is."""

    owner: bpy.types.ID
    path: Path
    metadata: bpy.types.BlendDataPathMeta


class PathEdits(msgspec.Struct, frozen=True, kw_only=True):
    """Text each edited path held, by its data-block, the text it holds now and its place among that data-block's paths."""

    originals: Mapping[tuple[IdReference[bpy.types.ID], str, int], str]

    def undo(self, *, data: bpy.types.BlendData | None = None, reload: bool = False) -> "PathEdits":
        """Writes the original text back wherever the edited text still stands, returning the edits that redo it."""
        placed = _places(bpy.data if data is None else data)
        return rewrite_paths(lambda owner, path, _: self.originals.get(placed(owner, path)), data=data, reload=reload)


# --- [OPERATIONS] -----------------------------------------------------------------------


def absolute_path(owner: bpy.types.ID, path: str, /, *, data: bpy.types.BlendData | None = None) -> Path:
    """Resolves a data-block's path against the file holding it, a linked data-block's against its library."""
    start = Path((bpy.data if data is None else data).filepath).parent
    library = owner.library
    base = start if library is None else Path(bpy.path.abspath(library.filepath, start=str(start))).parent
    return Path(os.path.abspath(bpy.path.abspath(path, start=str(base))))


def external_files(*, subset: set[bpy.types.ID] | None = None, visit_types: set[str] | None = None, data: bpy.types.BlendData | None = None, caches: bool = False) -> tuple[ExternalFile, ...]:
    """Lists the files a blend needs, present or missing, with each tile and sequence frame. Packed files are left out, and generated caches unless `caches` asks for them."""
    database = bpy.data if data is None else data
    files: list[ExternalFile] = []

    def visited(owner: bpy.types.ID, path: str, meta: bpy.types.BlendDataPathMeta) -> None:
        if not (isinstance(owner, bpy.types.Library) and (owner.is_archive or (not owner.users_id and owner.archive_libraries))):
            files.append(ExternalFile(owner=owner, path=absolute_path(owner, path, data=database), metadata=meta))

    flags = {"SKIP_PACKED", "SKIP_WEAK_REFERENCES", "EXPAND_TOKENS", "EXPAND_SEQUENCES"}
    database.file_path_foreach(visited, subset=subset, visit_types=visit_types, flags=flags | ({"EXPAND_CACHES"} if caches else set()))
    return tuple(files)


def relocate_paths(
    source: Path, target: Path, /, *, subset: set[bpy.types.ID] | None = None, visit_types: set[str] | None = None, data: bpy.types.BlendData | None = None, reload: bool = False
) -> PathEdits:
    """Points local paths below the source folder at the target folder. Blend-relative paths stay relative where both share a drive."""
    database = bpy.data if data is None else data
    before, after, start = Path(os.path.abspath(source)), Path(os.path.abspath(target)), str(Path(database.filepath).parent)

    def relocated(owner: bpy.types.ID, path: str, _meta: bpy.types.BlendDataPathMeta) -> str | None:
        absolute = absolute_path(owner, path, data=database)
        if not absolute.is_relative_to(before):
            return None
        location = after / absolute.relative_to(before)
        return bpy.path.relpath(str(location), start=start) if path.startswith("//") and location.anchor == absolute.anchor else str(location)

    return rewrite_paths(relocated, subset=subset, visit_types=visit_types, data=database, reload=reload)


def rewrite_paths(
    rewrite: Callable[[bpy.types.ID, str, bpy.types.BlendDataPathMeta], str | None],
    /,
    *,
    subset: set[bpy.types.ID] | None = None,
    visit_types: set[str] | None = None,
    data: bpy.types.BlendData | None = None,
    reload: bool = False,
) -> PathEdits:
    """Writes the text `rewrite` returns for each local path, `None` keeping it. `reload` reads the edited files again."""
    database = bpy.data if data is None else data
    originals: dict[tuple[IdReference[bpy.types.ID], str, int], str] = {}
    placed = _places(database)

    def visited(owner: bpy.types.ID, path: str, meta: bpy.types.BlendDataPathMeta) -> str | None:
        if meta.is_readonly:
            return None
        text, (held, _, place) = rewrite(owner, path, meta), placed(owner, path)
        if text is None or text == path:
            return None
        originals[held, text, place] = path
        return text

    flags = {"SKIP_PACKED", "SKIP_WEAK_REFERENCES", "SKIP_LINKED"}
    database.file_path_foreach(visited, subset=subset, visit_types=visit_types, flags=flags | ({"RELOAD_EDITED"} if reload else set()))
    return PathEdits(originals=originals)


def _places(data: bpy.types.BlendData, /) -> Callable[[bpy.types.ID, str], tuple[IdReference[bpy.types.ID], str, int]]:
    """Names each path of one visit by its data-block, its text and its place among that data-block's paths, as several can hold the same text."""
    counts: Counter[IdReference[bpy.types.ID]] = Counter()
    identified = cache(partial(IdReference.of, data=data))

    def placed(owner: bpy.types.ID, path: str) -> tuple[IdReference[bpy.types.ID], str, int]:
        held = identified(owner)
        counts[held] += 1
        return held, path, counts[held]

    return placed


def export_path(
    filepath: str, folder: Path, /, *, mode: Literal["AUTO", "ABSOLUTE", "RELATIVE", "MATCH", "STRIP", "COPY"] = "AUTO", copy_subdir: str = "", library: bpy.types.Library | None = None
) -> Outcome[str]:
    """Returns the text a file exported into `folder` stores for one of Blender's paths, under Blender's exporter path modes. `COPY` copies the file there first."""
    copies: set[tuple[str, str]] = set()
    path = path_reference(filepath, bpy.path.abspath("//"), str(folder), mode=mode, copy_subdir=copy_subdir, copy_set=copies, library=library)
    return copy_files((Path(source), Path(target)) for source, target in copies).map(lambda _: path)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ExternalFile", "PathEdits", "absolute_path", "export_path", "external_files", "relocate_paths", "rewrite_paths"]
