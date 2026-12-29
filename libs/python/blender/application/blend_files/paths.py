"""Files a blend reads from disk: which are missing, finding them again, moving them and undoing the move."""

from collections import Counter
from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import chain, takewhile
import os
from pathlib import Path
from typing import Literal, TypedDict, Unpack

import bpy
from bpy_extras.io_utils import path_reference
import msgspec

from rasm.blend_files.libraries import LibraryFile
from rasm.blend_files.session import loaded
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.structs import rna_definition
from rasm.records.faults import Fault, Outcome, present, Reason, typed
from rasm.records.files import copy_files
from rasm.records.iterables import grouped
from rasm.records.transactions import commit

# --- [TYPES] ----------------------------------------------------------------------------


class _Selection(TypedDict, total=False):
    """Data-blocks whose paths `bpy.types.BlendData.file_path_foreach` visits, `subset` winning over `visit_types`."""

    subset: set[bpy.types.ID] | None
    visit_types: set[str] | None


class ExternalFile(msgspec.Struct, frozen=True, kw_only=True):
    """File a data-block reads and Blender's facts about its path, valid while the data-block is."""

    owner: bpy.types.ID
    path: Path
    metadata: bpy.types.BlendDataPathMeta


class PathEdits(msgspec.Struct, frozen=True, kw_only=True):
    """Text each edited path held, by its data-block, the text it holds now and its place among that data-block's paths.

    `refused` says why a library could not be read at its new place and keeps its old one.
    """

    originals: Mapping[tuple[IdReference[bpy.types.ID], str, int], str]
    refused: tuple[Fault, ...] = ()

    def undo(self, *, data: bpy.types.BlendData | None = None, reload: bool = False) -> "PathEdits":
        """Writes the original text back wherever the edited text still stands, returning the edits that redo it."""
        placed = _places(bpy.data if data is None else data)
        return rewrite_paths(lambda owner, path, _: self.originals.get(placed(owner, path)), data=data, reload=reload, linked=True)


# --- [OPERATIONS] -----------------------------------------------------------------------


def absolute_path(owner: bpy.types.ID, path: str, /, *, data: bpy.types.BlendData | None = None) -> Path:
    """Resolves a data-block's path against the file holding it, a linked data-block's against its library."""
    return Path(os.path.abspath(bpy.path.abspath(path, start=_folder(owner, bpy.data if data is None else data))))


def _folder(owner: bpy.types.ID, data: bpy.types.BlendData, /) -> str:
    """Returns the folder a data-block's relative paths start from."""
    start, library = str(Path(data.filepath).parent), owner.library
    return start if library is None else str(Path(bpy.path.abspath(library.filepath, start=start)).parent)


def visible_files(folder: Path, pattern: str = "*", /) -> Iterator[Path]:
    """Yields what lies below a folder, without the hidden files a write in progress holds."""
    return (path for path in folder.rglob(pattern) if not any(part.startswith(".") for part in path.relative_to(folder).parts) and path.is_file())


# --- [READING]


def external_files(*, data: bpy.types.BlendData | None = None, caches: bool = False, **selection: Unpack[_Selection]) -> tuple[ExternalFile, ...]:
    """Lists the files a blend needs, adding the tiles and sequences Blender passes over because they are not on disk.

    Returns:
        Each file, UDIM tile and sequence frame, and the path itself of a sequence without any. Packed files are left out, generated caches unless `caches` asks for them, and the folder Blender
        names for the particles of every object until somebody bakes them into it.
    """
    database = bpy.data if data is None else data

    def visited(flags: set[str]) -> tuple[ExternalFile, ...]:
        files: list[ExternalFile] = []

        def visit(owner: bpy.types.ID, path: str, meta: bpy.types.BlendDataPathMeta) -> None:
            file = ExternalFile(owner=owner, path=absolute_path(owner, path, data=database), metadata=meta)
            archived = isinstance(owner, bpy.types.Library) and (owner.is_archive or (not owner.users_id and owner.archive_libraries))
            source = database.filepath if owner.library is None else owner.library.filepath
            unbaked = isinstance(owner, bpy.types.Object) and file.path.name == f"blendcache_{Path(source).stem}" and not file.path.exists()
            if not (archived or unbaked):
                files.append(file)

        database.file_path_foreach(visit, **selection, flags={"SKIP_PACKED", "SKIP_WEAK_REFERENCES", *flags})
        return tuple(files)

    held = visited({"EXPAND_TOKENS", "EXPAND_SEQUENCES", *(("EXPAND_CACHES",) if caches else ())})
    owners = {file.owner for file in held}
    paths = ((file, path) for file in visited(set()) for path in _tile_files(file.owner, file.path) if path != file.path or file.owner not in owners)
    return (*held, *(msgspec.structs.replace(file, path=path) for file, path in paths if not path.is_file()))


def _tile_files(owner: bpy.types.ID, path: Path, /) -> tuple[Path, ...]:
    """Names the file of each tile where the path of an image holds a placeholder for it, else the file itself."""
    if not isinstance(owner, bpy.types.Image) or owner.source != "TILED":
        return (path,)
    tiles = ((tile.number, *divmod(tile.number - 1001, 10)) for tile in owner.tiles)
    return tuple(path.with_name(path.name.replace("<UDIM>", str(number)).replace("<UVTILE>", f"u{column + 1}_v{row + 1}")) for number, row, column in tiles)


def missing_data(*, data: bpy.types.BlendData | None = None, optional: Callable[[Path], bool] = lambda _: False) -> tuple[Fault, ...]:
    """Names what the open file refers to and does not have. `optional` says which missing files may stay missing, as in `pack`.

    Returns:
        A fault for each file that is not on disk, each library Blender could not read, with its reason, each data-block its library no longer holds, and each library a newer Blender saved, whose data can be incomplete.
    """
    database = bpy.data if data is None else data
    wanted = dict.fromkeys((file.owner, file.path) for file in external_files(data=database))
    files = (Fault.of(Reason.ABSENT, (owner.parent or owner) if isinstance(owner, bpy.types.Library) else owner, member=path) for owner, path in wanted if not (path.exists() or optional(path)))
    linked = ((block, block.library) for block in database.all_ids if block.is_missing)
    blocks = (Fault.of(Reason.ABSENT, library, member=f"{rna_definition(block).name} {block.name}") for block, library in linked if library is not None and not library.is_missing)

    def unread(library: bpy.types.Library) -> tuple[Fault, ...]:
        path, version = absolute_path(library, library.filepath, data=database), tuple(library.version)
        if library.is_missing:
            return LibraryFile(path).contents().swap().default_value(Fault.of(Reason.UNMET, library, member="reload")) if path.is_file() else ()
        return Fault.of(Reason.UNMET, path, "A newer Blender saved it", member=f"Blender {'.'.join(map(str, version))}") if version > bpy.app.version_file else ()

    return tuple(chain.from_iterable(chain(files, map(unread, database.libraries), blocks)))


# --- [EDITING]


def find_missing_files(folder: Path, /, *, data: bpy.types.BlendData | None = None, **selection: Unpack[_Selection]) -> PathEdits:
    """Points each path whose file is gone at the file of its name below a folder, and reads the images and libraries found, with what those libraries lack in turn.

    Of several files of a name, the one whose folders agree furthest with the lost path is taken, and none where two agree alike.

    Returns:
        The edits. Those of linked data-blocks last until their library loads again, so a lasting repair is made in the library.
    """
    database = bpy.data if data is None else data
    held = grouped((path.name, path.parent) for path in visible_files(folder.absolute()))

    def found(owner: bpy.types.ID, path: str, _: object) -> Path | None:
        lost = absolute_path(owner, path, data=database)
        files = _tile_files(owner, lost)

        def agreement(place: Path) -> int:
            return sum(1 for _ in takewhile(lambda pair: pair[0] == pair[1], zip(place.parts[::-1], lost.parent.parts[::-1], strict=False)))

        if any(map(Path.exists, files)):
            return None
        places = frozenset(place for file in files for place in held.get(file.name, ()))
        ranked = grouped((agreement(place), place) for place in places)
        match max(ranked.items(), default=None):
            case _, (place,):
                return place / lost.name
            case _:
                return None

    originals: dict[tuple[IdReference[bpy.types.ID], str, int], str] = {}
    while True:
        edits = rewrite_paths(found, data=database, reload=True, linked=True, **selection)
        libraries = any(issubclass(key[0].kind, bpy.types.Library) for key in edits.originals.keys() - originals.keys())
        originals.update(edits.originals)
        if not libraries:
            return PathEdits(originals=originals, refused=edits.refused)


def relocate_paths(source: Path, target: Path, /, *, data: bpy.types.BlendData | None = None, reload: bool = False, linked: bool = False, **selection: Unpack[_Selection]) -> PathEdits:
    """Points paths below the source folder at the target folder, as `rewrite_paths` does."""
    before, after = Path(os.path.abspath(source)), Path(os.path.abspath(target))

    def moved(owner: bpy.types.ID, path: str, _: object) -> Path | None:
        held = absolute_path(owner, path, data=data)
        return after / held.relative_to(before) if held.is_relative_to(before) else None

    return rewrite_paths(moved, data=data, reload=reload, linked=linked, **selection)


def _respelled(owner: bpy.types.ID, path: str, location: Path, data: bpy.types.BlendData, /) -> str:
    """Names a file as a path of its owner does, blend-relative where that one is and both share a drive."""
    shared = path.startswith("//") and location.anchor == absolute_path(owner, path, data=data).anchor
    return bpy.path.relpath(str(location), start=_folder(owner, data)) if shared else str(location)


def rewrite_paths(
    rewrite: Callable[[bpy.types.ID, str, bpy.types.BlendDataPathMeta], Path | str | None],
    /,
    *,
    data: bpy.types.BlendData | None = None,
    reload: bool = False,
    linked: bool = False,
    **selection: Unpack[_Selection],
) -> PathEdits:
    """Writes what `rewrite` returns for each path, `None` keeping it. A library that another one links keeps its path, as that one's file states it.

    Args:
        rewrite: Text for a path of a data-block, from the text it holds and Blender's facts about it, or the file it is to name, relative to the blend where the path was.
        data: Database to edit, the open file's by default.
        reload: Whether the edited images and libraries are read again.
        linked: Whether paths of linked data-blocks change as well, which lasts until their library loads again.
        **selection: Data-blocks to visit, by `subset` or `visit_types`.

    Returns:
        The edits, which `undo` takes back.
    """
    database = bpy.data if data is None else data
    edits: dict[tuple[IdReference[bpy.types.ID], str, int], str] = {}
    moved: dict[tuple[IdReference[bpy.types.ID], str, int], str] = {}
    placed = _places(database)

    def visited(owner: bpy.types.ID, path: str, meta: bpy.types.BlendDataPathMeta) -> str | None:
        if meta.is_readonly or (isinstance(owner, bpy.types.Library) and owner.parent is not None):
            return None
        chosen, (held, _, place) = rewrite(owner, path, meta), placed(owner, path)
        text = _respelled(owner, path, chosen, database) if isinstance(chosen, Path) else chosen
        if text is None or text == path:
            return None
        later = reload and isinstance(owner, bpy.types.Library)
        (moved if later else edits)[held, text, place] = path
        return None if later else text

    def read(held: IdReference[bpy.types.ID], text: str) -> Outcome[bpy.types.Library]:
        return held.resolve(data=database).bind(lambda owner: typed(bpy.types.Library, owner, owner)).bind(lambda library: reload_library(library, text, data=database))

    flags = {"SKIP_PACKED", "SKIP_WEAK_REFERENCES", *(() if linked else ("SKIP_LINKED",)), *(("RELOAD_EDITED",) if reload else ())}
    database.file_path_foreach(visited, **selection, flags=flags)
    answers = {key: read(*key[:2]) for key in moved}
    refused = tuple(fault for answer in answers.values() for fault in answer.swap().default_value(()))
    return PathEdits(originals=edits | {key: path for key, path in moved.items() if answers[key].is_ok()}, refused=refused)


def _places(data: bpy.types.BlendData, /) -> Callable[[bpy.types.ID, str], tuple[IdReference[bpy.types.ID], str, int]]:
    """Names each path of one visit by its data-block, its text and its place among that data-block's paths, as several can hold the same text."""
    counts: Counter[IdReference[bpy.types.ID]] = Counter()
    identified = cache(partial(IdReference.of, data=data))

    def placed(owner: bpy.types.ID, path: str) -> tuple[IdReference[bpy.types.ID], str, int]:
        held = identified(owner)
        counts[held] += 1
        return held, path, counts[held]

    return placed


def reload_library(library: bpy.types.Library, path: Path | str | None = None, /, *, data: bpy.types.BlendData | None = None) -> Outcome[bpy.types.Library]:
    """Reads a library's linked data again, from its own file or from the one at `path`, and applies the overrides of it anew.

    A path keeps the library's relative or absolute spelling. A string specifies the exact Blender path.

    Returns:
        Ok(the library that stands for the file afterwards), or a `REFUSED` fault for a file Blender cannot read, the library left as it was. `missing_data` names what the file no longer holds.
    """
    database = bpy.data if data is None else data
    text = library.filepath if path is None else str(path)
    destination, archive = absolute_path(library, text, data=database), library.is_archive
    if isinstance(path, Path):
        text = _respelled(library, library.filepath, destination, database)

    def standing() -> Iterator[bpy.types.Library]:
        return (held for held in database.libraries if held.is_archive == archive and absolute_path(held, held.filepath, data=database) == destination)

    def linked() -> Iterator[bpy.types.ID]:
        libraries = frozenset(standing())
        return (block for block in database.all_ids if block.library in libraries)

    with ExitStack() as undo:
        undo.callback(setattr, library, "filepath", library.filepath)
        library.filepath = text
        found = loaded(lambda: bpy_call(text, library.reload), linked).map(lambda _: next(standing(), None))
        return commit(found.bind(lambda held: present(text, bpy.types.Library, held)), undo)


# --- [EXPORTING]


def export_path(
    filepath: str, folder: Path, /, *, mode: Literal["AUTO", "ABSOLUTE", "RELATIVE", "MATCH", "STRIP", "COPY"] = "AUTO", copy_subdir: str = "", library: bpy.types.Library | None = None
) -> Outcome[str]:
    """Returns the text a file exported into `folder` stores for one of Blender's paths, under Blender's exporter path modes. `COPY` copies the file there first."""
    copies: set[tuple[str, str]] = set()
    path = path_reference(filepath, bpy.path.abspath("//"), str(folder), mode=mode, copy_subdir=copy_subdir, copy_set=copies, library=library)
    return copy_files((Path(source), Path(target)) for source, target in copies).map(lambda _: path)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ExternalFile", "PathEdits", "absolute_path", "export_path", "external_files", "find_missing_files", "missing_data", "reload_library", "relocate_paths", "rewrite_paths"]
