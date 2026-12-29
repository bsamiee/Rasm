"""Linked .blend files: what they hold, data-blocks linked or appended from them, and overrides of what they link."""

from collections.abc import Callable, Generator, Iterable, Mapping, Sequence
from contextlib import AbstractContextManager, contextmanager, ExitStack
from functools import partial
from itertools import starmap
from pathlib import Path
from types import MappingProxyType
from typing import overload, Protocol, Self, TypedDict, TypeIs, Unpack

import bpy
from expression import Error, identity, Ok
import msgspec

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.references import collection_name, ID_COLLECTIONS, IdReference
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import owning_id
from rasm.records.faults import accumulated, Fault, Outcome, present, Reason
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------

type LibrarySelection[T: bpy.types.ID] = Mapping[type[T], Iterable[str] | slice[int | None, int | None, int | None] | None]


class _Source(Protocol):
    """What Blender states about a file while loading from it."""

    version: tuple[int, int, int]
    libraries: Sequence[tuple[str, bool]]


class _Linking(TypedDict, total=False):
    """Options of `bpy.data.libraries.load` for data-blocks that stay linked."""

    assets_only: bool
    relative: bool
    pack: bool
    create_liboverrides: bool
    reuse_liboverrides: bool
    create_liboverrides_runtime: bool


class _Appending(TypedDict, total=False):
    """Options of `bpy.data.libraries.load` for data-blocks that become local."""

    assets_only: bool
    set_fake: bool
    recursive: bool
    allow_local_references: bool
    reuse_local_id: bool
    clear_asset_data: bool


class LibraryContents(msgspec.Struct, frozen=True, kw_only=True):
    """Data-block names a file offers by `bpy.data` collection, the Blender version that saved it, and each library it links with whether that one is an archive."""

    version: tuple[int, int, int]
    libraries: tuple[tuple[Path, bool], ...]
    collections: Mapping[str, tuple[str, ...]]

    def names(self, kind: type[bpy.types.ID], /) -> tuple[str, ...]:
        """Returns the names of one data-block type."""
        return self.collections.get(collection_name(kind), ())


class LibraryFile(msgspec.Struct, frozen=True):
    """Blend file on disk that data-blocks are linked or appended from.

    `link` and `append` load the named data-blocks at once under the options of `bpy.data.libraries.load` and return them in the order named, with a fault for each the file lacks.
    A type mapped to `None` takes every name of that type. A slice selects names in the order the file offers them.
    """

    path: Path

    def contents(self, *, assets_only: bool = False) -> Outcome[LibraryContents]:
        """Lists what the file offers without loading any of it."""
        path = self._resolved(bpy.data)
        try:
            with bpy.data.temp_data(filepath="") as data, _library(data.libraries.load, str(path), assets_only=assets_only) as (source, _):
                offered = set(dir(source)).intersection(ID_COLLECTIONS.values()) - {collection_name(bpy.types.Library)}
                links = tuple((Path(bpy.path.abspath(name, start=str(path.parent))).absolute(), archive) for name, archive in source.libraries)
                names = {store: tuple(getattr(source, store)) for store in sorted(offered)}
                return Ok(LibraryContents(version=source.version, libraries=links, collections=MappingProxyType(names)))
        except (OSError, RuntimeError, ValueError) as error:
            return Error(Fault.of(Reason.UNREADABLE, path, error))

    def link[T: bpy.types.ID](self, selection: LibrarySelection[T], /, *, data: bpy.types.BlendData | None = None, **options: Unpack[_Linking]) -> Outcome[tuple[T, ...]]:
        """Links data-blocks, which follow the file from then on."""
        return self._loaded(selection, data, lambda libraries, path: _library(libraries.load, path, link=True, **options))

    def append[T: bpy.types.ID](self, selection: LibrarySelection[T], /, *, data: bpy.types.BlendData | None = None, **options: Unpack[_Appending]) -> Outcome[tuple[T, ...]]:
        """Copies data-blocks into the open file."""
        return self._loaded(selection, data, lambda libraries, path: _library(libraries.load, path, link=False, **options))

    @contextmanager
    def opened(self) -> Generator[Outcome[bpy.types.BlendData]]:
        """Yields everything the file holds in a database of its own, freed when the scope closes."""
        file = LibraryFile(self._resolved(bpy.data))
        selection = {kind: None for kind in ID_COLLECTIONS if issubclass(kind, bpy.types.ID) and not issubclass(kind, bpy.types.WorkSpace | bpy.types.Library)}
        with bpy.data.temp_data(filepath="") as data:
            yield file.link(selection, data=data).map(lambda _: data)

    def _resolved(self, data: bpy.types.BlendData, /) -> Path:
        return Path(bpy.path.abspath(str(self.path), start=str(Path(data.filepath).parent))).absolute()

    def _loaded[T: bpy.types.ID](
        self, selection: LibrarySelection[T], database: bpy.types.BlendData | None, load: Callable[[bpy.types.BlendDataLibraries, str], AbstractContextManager[tuple[_Source, object]]], /
    ) -> Outcome[tuple[T, ...]]:
        data = bpy.data if database is None else database
        path = self._resolved(data)
        absent = partial(Fault.of, Reason.ABSENT, path)
        try:
            with load(data.libraries, str(path)) as (source, target):
                selected = tuple((kind, collection_name(kind), slice(None) if names is None else names) for kind, names in selection.items())
                offered: dict[str, dict[str, None]] = {store: dict.fromkeys(getattr(source, store, ())) for _, store, _ in selected}
                wanted = tuple((kind, store, name) for kind, store, names in selected for name in (tuple(offered[store])[names] if isinstance(names, slice) else names))
                requests = grouped(dict.fromkeys((store, name) for _, store, name in wanted))
                missing = tuple(name for store, names in requests.items() for name in names if name not in offered[store])
                if missing:
                    return accumulated(Error(absent(member=name)) for name in missing)
                for store, names in requests.items():
                    setattr(target, store, list(names))
            blocks: dict[tuple[str, str], object] = {(store, name): block for store, names in requests.items() for name, block in zip(names, getattr(target, store), strict=True)}
        except (OSError, RuntimeError, ValueError) as error:
            return Error(Fault.of(Reason.UNREADABLE, path, error))
        return accumulated(Ok(block) if isinstance(block := blocks[store, name], kind) else Error(absent(member=name)) for kind, store, name in wanted)


class OverrideResync(msgspec.Struct, frozen=True, kw_only=True):
    """What Blender's resync left for a person: libraries to open and save again, and objects their hierarchy no longer places."""

    libraries: tuple[IdReference[bpy.types.Library], ...]
    leftovers: tuple[IdReference[bpy.types.Object], ...]

    @classmethod
    def current(cls) -> Self:
        """Reads the session's flagged libraries and Blender's `OVERRIDE_RESYNC_LEFTOVERS` collection."""
        leftovers: bpy.types.Collection | None = bpy.data.collections.get("OVERRIDE_RESYNC_LEFTOVERS")
        return cls(
            libraries=tuple(IdReference.of(library) for library in bpy.data.libraries if library.needs_liboverride_resync),
            leftovers=tuple(map(IdReference.of, leftovers.all_objects)) if leftovers is not None else (),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _library[**P](load: Callable[P, object], /, *args: P.args, **kwargs: P.kwargs) -> AbstractContextManager[tuple[_Source, object]]:
    context = load(*args, **kwargs)
    if _is_library_context(context):
        return context
    raise RuntimeError("Blender library load did not return a context manager")


def _is_library_context(value: object, /) -> TypeIs[AbstractContextManager[tuple[_Source, object]]]:
    return isinstance(value, AbstractContextManager)


# --- [OVERRIDES]


@overload
def create_override[T: bpy.types.ID](block: T, /, *, remap_local_usages: bool = False) -> Outcome[T]: ...
@overload
def create_override[T: bpy.types.ID](block: T, view_layer: bpy.types.ViewLayer, /, *, reference: bpy.types.ID | None = None, do_fully_editable: bool = False) -> Outcome[T]: ...
def create_override[T: bpy.types.ID](
    block: T, view_layer: bpy.types.ViewLayer | None = None, /, *, remap_local_usages: bool = False, reference: bpy.types.ID | None = None, do_fully_editable: bool = False
) -> Outcome[T]:
    """Overrides a linked data-block, optionally remapping its local users. A view layer places the whole hierarchy there, beside `reference` when given."""

    def create() -> Outcome[bpy.types.ID | None]:
        """Gives an indirect link a local user until the override holds it, as Blender overrides direct links alone."""
        with ExitStack() as scope:
            if block.is_library_indirect and not block.is_missing:
                user = bpy.data.collections.new(block.name)
                scope.callback(bpy.data.collections.remove, user)
                user["reference"] = block
            if view_layer is None:
                return Ok(block.override_create(remap_local_usages=remap_local_usages))
            scene = present(view_layer, "scene", owning_id(view_layer, bpy.types.Scene))
            return scene.map(lambda held: block.override_hierarchy_create(held, view_layer, reference=reference, do_fully_editable=do_fully_editable))

    return bpy_call(block, create).bind(identity).bind(lambda result: Ok(result) if isinstance(result, type(block)) else Error(Fault.of(Reason.ABSENT, block, member="library override")))


def overridden_properties(block: bpy.types.ID, /) -> Outcome[tuple[Descriptor[bpy.types.Property], ...]]:
    """Lists the properties a data-block's override changes."""
    return _override(block).bind(lambda held: accumulated(Descriptor.resolve(block, item.rna_path, bpy.types.Property) for item in tuple(held.properties)))


def resync_overrides(
    scene: bpy.types.Scene,
    blocks: Iterable[bpy.types.ID] | None = None,
    /,
    *,
    view_layer: bpy.types.ViewLayer | None = None,
    residual_storage: bpy.types.Collection | None = None,
    do_hierarchy_enforce: bool = False,
    do_whole_hierarchy: bool = False,
) -> Outcome[OverrideResync]:
    """Rebuilds the hierarchies below the given overrides from their libraries, keeping the changes made to them.

    Without blocks, every hierarchy of the file is rebuilt whose library Blender could read. The others keep their overrides until it can.
    Options are those of `bpy.types.IDOverrideLibrary.resync`. Rebuilding replaces the data-blocks, so hold them by `IdReference`.

    Returns:
        What a person still has to settle, or a fault for each hierarchy that was not rebuilt, the others done.
    """

    def readable() -> Iterable[bpy.types.ID]:
        local = (held for block in bpy.data.all_ids if block.library is None and (held := block.override_library) is not None and held.is_in_hierarchy)
        whole = dict.fromkeys(root for held in local if (root := held.hierarchy_root) is not None and root.library is None)
        return (root for root in whole if (own := root.override_library) is not None and own.reference is not None and not own.reference.is_missing)

    def resynced(name: str, root: IdReference[bpy.types.ID]) -> Outcome[bool]:
        def rebuilt(held: bpy.types.IDOverrideLibrary) -> Outcome[bool]:
            return bpy_call(name, held.resync, scene, view_layer=view_layer, residual_storage=residual_storage, do_hierarchy_enforce=do_hierarchy_enforce, do_whole_hierarchy=do_whole_hierarchy)

        return root.resolve().bind(_override).bind(rebuilt).filter_with(bool, lambda _: Fault.of(Reason.ABSENT, name, member="linked reference"))

    roots = tuple((root.name_full, IdReference.of(root)) for root in (readable() if blocks is None else blocks))
    return accumulated(starmap(resynced, roots)).map(lambda _: OverrideResync.current())


def _override(block: bpy.types.ID, /) -> Outcome[bpy.types.IDOverrideLibrary]:
    return present(block, "library override", block.override_library)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LibraryContents", "LibraryFile", "OverrideResync", "create_override", "overridden_properties", "resync_overrides"]
