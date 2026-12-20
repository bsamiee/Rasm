"""Blend-library inventory, linking, appending and reload."""

from collections.abc import Callable, Generator, Iterable, Mapping, Sequence
from contextlib import AbstractContextManager, contextmanager
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import Protocol, TypedDict, Unpack

import bpy
from expression import Error, NOTHING, Ok, Option, option
from expression.extra.result import catch
import msgspec

from rasm.blend_files.storage.paths import absolute_path
from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.references import collection_name, STORES
from rasm.records.faults import accumulated, Fault, Outcome, Reason


class LibrarySource(Protocol):
    """Metadata Blender exposes on the input of a blend-library load."""

    @property
    def version(self) -> tuple[int, int, int]:
        """Blend file version from the file header."""
        ...

    @property
    def libraries(self) -> Sequence[tuple[str, bool]]:
        """Dependency file names paired with their archive flags."""
        ...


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


# --- [MODELS] ---------------------------------------------------------------------------


class LibraryContents(msgspec.Struct, frozen=True, kw_only=True):
    """One file's Blender version, absolute link targets with archive flags and linkable names by collection."""

    version: tuple[int, int, int]
    dependencies: tuple[tuple[Path, bool], ...]
    collections: Mapping[str, tuple[str, ...]]

    def names(self, kind: type[bpy.types.ID], /) -> tuple[str, ...]:
        """Returns names available within the ID type's native collection."""
        return self.collections.get(collection_name(kind), ())


# --- [OPERATIONS] ----------------------------------------------------------------------


def sourced[T](
    data: bpy.types.BlendData, path: Path, take: Callable[[LibrarySource], Outcome[tuple[T, Mapping[str, Sequence[str]]]]], **load: Unpack[LoadOptions]
) -> Outcome[tuple[T, dict[str, tuple[bpy.types.ID | None, ...]]]]:
    """Selects names before assigning native load targets. Blender transfers IDs as the context exits."""

    def select(context: object) -> Outcome[tuple[T, dict[str, tuple[bpy.types.ID | None, ...]]]]:
        if not isinstance(context, AbstractContextManager):
            return Error(Fault.of(HostReason.REFUSED, path, member="blend library"))
        with context as handles:
            if not isinstance(handles, tuple):
                return Error(Fault.of(HostReason.REFUSED, path, member="library source and destination"))
            source, target = handles
            match take(source):
                case Error() as error:
                    return error
                case Ok((value, requests)):
                    for name, names in requests.items():
                        setattr(target, name, list(names))
        return Ok((value, {name: tuple(getattr(target, name)) for name in requests}))

    try:
        return catch(data.libraries.load, exception=OSError)(str(path), **load).map_error(partial(Fault.of, Reason.UNREADABLE, path)).bind(select)
    except (OSError, RuntimeError, ValueError) as error:
        return Error(Fault.of(Reason.UNREADABLE, path, error))


@contextmanager
def inspected(path: Path) -> Generator[Outcome[bpy.types.BlendData]]:
    """Yields temporary BlendData of another file until scope exit, leaving libraries and workspaces unlinked."""
    stores = frozenset(identifier for kind, identifier in STORES.items() if not issubclass(kind, bpy.types.Library | bpy.types.WorkSpace))
    source_file = Path(bpy.path.abspath(str(path))).absolute()
    with bpy.data.temp_data(filepath="") as data:
        yield sourced(data, source_file, lambda source: Ok((None, {name: getattr(source, name) for name in dir(source) if name in stores})), link=True).map(lambda _: data)


def inventory(path: Path, /, *, kinds: Iterable[type[bpy.types.ID]] | None = None, assets_only: bool = False) -> Outcome[LibraryContents]:
    """Reads a library's metadata and names without linking or appending any data-blocks."""
    stores = STORES.values() if kinds is None else map(collection_name, kinds)
    collections = frozenset(stores) - {collection_name(bpy.types.Library)}
    path = Path(bpy.path.abspath(str(path))).absolute()

    def read(source: LibrarySource) -> Outcome[tuple[LibraryContents, Mapping[str, Sequence[str]]]]:
        return Ok((
            LibraryContents(
                version=source.version,
                dependencies=tuple((Path(bpy.path.abspath(name, start=str(path.parent))).absolute(), archive) for name, archive in source.libraries),
                collections=MappingProxyType({name: tuple(getattr(source, name)) for name in dir(source) if name in collections}),
            ),
            {},
        ))

    with bpy.data.temp_data(filepath="") as data:
        return sourced(data, path, read, assets_only=assets_only).map(lambda report: report[0])


def blocks_loaded[T: bpy.types.ID](path: Path, kind: type[T], names: tuple[str, ...], *, data: bpy.types.BlendData | None = None, **load: Unpack[LoadOptions]) -> Outcome[tuple[T, ...]]:
    """Load the named data blocks with the requested linking and packing options."""
    store = collection_name(kind)
    absent = partial(Fault.of, Reason.ABSENT, path)

    def available(source: LibrarySource) -> Outcome[tuple[None, Mapping[str, Sequence[str]]]]:
        listed = getattr(source, store, None)
        if listed is None or issubclass(kind, bpy.types.Library):
            return Error(absent(member=store))
        available_names = frozenset(listed)
        return accumulated(Ok(name) if name in available_names else Error(absent(member=name)) for name in names).map(lambda present: (None, {store: present}))

    return sourced(bpy.data if data is None else data, path, available, **load).bind(
        lambda answer: accumulated(Ok(block) if isinstance(block, kind) else Error(absent(member=name)) for name, block in zip(names, answer[1][store], strict=True))
    )


# --- [LIBRARIES]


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
        return Error(Fault.of(HostReason.REFUSED, request, error))
    return option.of_optional(next((held for held in bpy.data.libraries if held.is_archive == archive and absolute_path(held, held.filepath) == destination), None)).to_result_with(
        lambda: Fault.of(Reason.ABSENT, request, member=bpy.types.Library.__name__)
    )


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["LibraryContents", "LibrarySource", "LoadOptions", "blocks_loaded", "inspected", "inventory", "reloaded", "sourced"]
