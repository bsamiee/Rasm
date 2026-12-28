"""Blend-library inventory, linking, appending and reload."""

from collections import defaultdict
from collections.abc import Callable, Generator, Iterable, Mapping, Sequence
from contextlib import AbstractContextManager, contextmanager
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import Protocol, TypedDict, TypeIs, Unpack

import bpy
from expression import Error, NOTHING, Ok, Option, option
import msgspec
from rasm.blend_files.storage.paths import absolute_path

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import collection_name, ID_COLLECTIONS
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class _LibrarySource(Protocol):
    """Metadata Blender exposes on the input of a blend-library load."""

    @property
    def version(self) -> tuple[int, int, int]: ...

    @property
    def libraries(self) -> Sequence[tuple[str, bool]]: ...


class LoadOptions(TypedDict, total=False):
    """Options for linking, appending and overriding library data."""

    link: bool
    pack: bool
    relative: bool
    set_fake: bool
    recursive: bool
    allow_local_references: bool
    reuse_local_id: bool
    assets_only: bool
    clear_asset_data: bool
    create_liboverrides: bool
    reuse_liboverrides: bool
    create_liboverrides_runtime: bool


class LibraryContents(msgspec.Struct, frozen=True, kw_only=True):
    """One file's Blender version, absolute link targets with archive flags and linkable names by collection."""

    version: tuple[int, int, int]
    dependencies: tuple[tuple[Path, bool], ...]
    collections: Mapping[str, tuple[str, ...]]

    def names(self, kind: type[bpy.types.ID], /) -> tuple[str, ...]:
        """Returns names available within the ID type's native collection."""
        return self.collections.get(collection_name(kind), ())


# --- [OPERATIONS] -----------------------------------------------------------------------


def _library[**P](open_library: Callable[P, object], /, *args: P.args, **kwargs: P.kwargs) -> AbstractContextManager[tuple[_LibrarySource, object]]:
    context = open_library(*args, **kwargs)
    if _is_library_context(context):
        return context
    raise RuntimeError("Blender library load did not return a context manager")


def _is_library_context(value: object, /) -> TypeIs[AbstractContextManager[tuple[_LibrarySource, object]]]:
    return isinstance(value, AbstractContextManager)


def _contents(source: _LibrarySource, path: Path, stores: Iterable[str], /) -> LibraryContents:
    available = set(dir(source)).intersection(stores) - {collection_name(bpy.types.Library)}
    return LibraryContents(
        version=source.version,
        dependencies=tuple((Path(bpy.path.abspath(name, start=str(path.parent))).absolute(), archive) for name, archive in source.libraries),
        collections=MappingProxyType({name: tuple(getattr(source, name)) for name in sorted(available)}),
    )


@contextmanager
def inspected(path: Path) -> Generator[Outcome[bpy.types.BlendData]]:
    """Yields temporarily linked data from another file in its own database."""
    path = Path(bpy.path.abspath(str(path))).absolute()

    def selected(source: LibraryContents) -> dict[type[bpy.types.ID], tuple[str, ...]]:
        return {
            kind: source.collections[store] for kind, store in ID_COLLECTIONS.items() if issubclass(kind, bpy.types.ID) and not issubclass(kind, bpy.types.WorkSpace) and store in source.collections
        }

    with bpy.data.temp_data(filepath="") as data:
        yield loaded(path, selected, data=data, link=True).map(lambda _: data)


def inventory(path: Path, /, *, kinds: Iterable[type[bpy.types.ID]] | None = None, assets_only: bool = False) -> Outcome[LibraryContents]:
    """Reads metadata and names without importing data-blocks."""
    path = Path(bpy.path.abspath(str(path))).absolute()
    try:
        stores = ID_COLLECTIONS.values() if kinds is None else {collection_name(kind) for kind in kinds}
        with bpy.data.temp_data(filepath="") as data, _library(data.libraries.load, str(path), assets_only=assets_only) as (source, _):
            return Ok(_contents(source, path, stores))
    except StopIteration as error:
        return Error(Fault.of(Reason.INVALID, path, error, member="library collection"))
    except (OSError, RuntimeError, ValueError) as error:
        return Error(Fault.of(Reason.UNREADABLE, path, error))


def loaded[T: bpy.types.ID](
    path: Path, selection: Callable[[LibraryContents], Mapping[type[T], Iterable[str]]], /, *, data: bpy.types.BlendData | None = None, **load: Unpack[LoadOptions]
) -> Outcome[dict[type[T], tuple[T, ...]]]:
    """Links or appends the names and ID types selected from a file's contents in one Blender library operation."""
    data = bpy.data if data is None else data
    path = Path(bpy.path.abspath(str(path), start=str(Path(data.filepath).parent))).absolute()
    absent = partial(Fault.of, Reason.ABSENT, path)
    try:
        with _library(data.libraries.load, str(path), **load) as (source, target):
            rows = [(kind, collection_name(kind), tuple(names)) for kind, names in selection(_contents(source, path, ID_COLLECTIONS.values())).items()]
            requests: defaultdict[str, dict[str, None]] = defaultdict(dict)
            for _, store, names in rows:
                requests[store].update(dict.fromkeys(names))
            excluded = (bpy.types.Library, bpy.types.WorkSpace) if load.get("link") is True else (bpy.types.Library,)
            stores = requests.keys() & (set(dir(source)) - set(map(collection_name, excluded)))
            available = {store: frozenset(getattr(source, store)) for store in stores}
            missing = accumulated(
                Error(absent(member=member)) for store, names in requests.items() for member in ((name for name in names if name not in available[store]) if store in available else (store,))
            )
            if isinstance(missing, Error):
                return missing
            for store, names in requests.items():
                setattr(target, store, list(names))
        blocks: dict[str, dict[str, bpy.types.ID | None]] = {store: dict(zip(names, getattr(target, store), strict=True)) for store, names in requests.items()}
    except StopIteration as error:
        return Error(Fault.of(Reason.INVALID, path, error, member="library collection"))
    except (OSError, RuntimeError, ValueError) as error:
        return Error(Fault.of(Reason.UNREADABLE, path, error))

    return accumulated(
        accumulated(Ok(block) if isinstance(block := blocks[store][name], kind) else Error(absent(member=name)) for name in names).map(lambda found: (kind, found)) for kind, store, names in rows
    ).map(dict[type[T], tuple[T, ...]])


def blocks_loaded[T: bpy.types.ID](path: Path, kind: type[T], names: tuple[str, ...], *, data: bpy.types.BlendData | None = None, **load: Unpack[LoadOptions]) -> Outcome[tuple[T, ...]]:
    """Returns loaded IDs in the requested order and with their concrete type."""
    return loaded(path, lambda _: {kind: names}, data=data, **load).map(lambda blocks: blocks[kind])


def reloaded(library: bpy.types.Library, path: Option[Path] = NOTHING) -> Outcome[bpy.types.Library]:
    """Reloads library, relocating it to path when given."""
    original = library.filepath
    request = path.map(str).default_value(original)
    destination = absolute_path(library, request)
    archive = library.is_archive
    try:
        if request != original:
            library.filepath = request
        library.reload()
    except (OSError, RuntimeError, ValueError) as error:
        if request != original:
            library.filepath = original
        return Error(Fault.of(BlenderReason.REFUSED, request, error))
    return option.of_optional(next((held for held in bpy.data.libraries if held.is_archive == archive and absolute_path(held, held.filepath) == destination), None)).to_result_with(
        lambda: Fault.of(Reason.ABSENT, request, member=bpy.types.Library.__name__)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LibraryContents", "LoadOptions", "inspected", "inventory", "loaded", "reloaded"]
