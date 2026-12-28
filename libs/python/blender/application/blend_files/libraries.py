"""Linked .blend files: what they hold, reloading them, and overrides of what they link."""

from collections.abc import Callable, Generator, Iterable, Mapping, Sequence
from contextlib import AbstractContextManager, contextmanager
from functools import partial
from itertools import starmap
from pathlib import Path
from types import MappingProxyType
from typing import Protocol, Self, TypeIs

import bpy
from expression import Error, Ok, option
import msgspec

from rasm.blend_files.paths import absolute_path
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.references import collection_name, ID_COLLECTIONS, IdReference
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import owning_id
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class _Source(Protocol):
    """What Blender states about a file while loading from it."""

    @property
    def version(self) -> tuple[int, int, int]: ...

    @property
    def libraries(self) -> Sequence[tuple[str, bool]]: ...


class LibraryContents(msgspec.Struct, frozen=True, kw_only=True):
    """Data-block names a file offers by `bpy.data` collection, the Blender version that saved it, and each library it links with whether that one is an archive."""

    version: tuple[int, int, int]
    libraries: tuple[tuple[Path, bool], ...]
    collections: Mapping[str, tuple[str, ...]]

    def names(self, kind: type[bpy.types.ID], /) -> tuple[str, ...]:
        """Returns the names of one data-block type."""
        return self.collections.get(collection_name(kind), ())


class LibraryFile(msgspec.Struct, frozen=True):
    """Blend file on disk that data-blocks are linked or appended from."""

    path: Path

    def contents(self, *, assets_only: bool = False) -> Outcome[LibraryContents]:
        """Lists what the file offers without loading any of it."""
        path = self._resolved(bpy.data)
        try:
            with bpy.data.temp_data(filepath="") as data, _library(data.libraries.load, str(path), assets_only=assets_only) as (source, _):
                offered = set(dir(source)).intersection(ID_COLLECTIONS.values()) - {collection_name(bpy.types.Library)}
                return Ok(
                    LibraryContents(
                        version=source.version,
                        libraries=tuple((Path(bpy.path.abspath(name, start=str(path.parent))).absolute(), archive) for name, archive in source.libraries),
                        collections=MappingProxyType({name: tuple(getattr(source, name)) for name in sorted(offered)}),
                    )
                )
        except (OSError, RuntimeError, ValueError) as error:
            return Error(Fault.of(Reason.UNREADABLE, path, error))

    def link[T: bpy.types.ID](
        self,
        selection: Mapping[type[T], Iterable[str]],
        /,
        *,
        data: bpy.types.BlendData | None = None,
        assets_only: bool = False,
        relative: bool = False,
        pack: bool = False,
        create_liboverrides: bool = False,
        reuse_liboverrides: bool = False,
        create_liboverrides_runtime: bool = False,
    ) -> Outcome[tuple[T, ...]]:
        """Links the named data-blocks in one load, returning them in the order named, a fault for each the file lacks. Options are those of `bpy.data.libraries.load`."""
        return self._loaded(
            selection,
            data,
            link=True,
            assets_only=assets_only,
            relative=relative,
            pack=pack,
            create_liboverrides=create_liboverrides,
            reuse_liboverrides=reuse_liboverrides,
            create_liboverrides_runtime=create_liboverrides_runtime,
        )

    def append[T: bpy.types.ID](
        self,
        selection: Mapping[type[T], Iterable[str]],
        /,
        *,
        data: bpy.types.BlendData | None = None,
        assets_only: bool = False,
        set_fake: bool = False,
        recursive: bool = False,
        allow_local_references: bool = False,
        reuse_local_id: bool = False,
        clear_asset_data: bool = False,
    ) -> Outcome[tuple[T, ...]]:
        """Appends the named data-blocks in one load, returning them in the order named, a fault for each the file lacks. Options are those of `bpy.data.libraries.load`."""
        return self._loaded(
            selection,
            data,
            link=False,
            assets_only=assets_only,
            set_fake=set_fake,
            recursive=recursive,
            allow_local_references=allow_local_references,
            reuse_local_id=reuse_local_id,
            clear_asset_data=clear_asset_data,
        )

    @contextmanager
    def opened(self) -> Generator[Outcome[bpy.types.BlendData]]:
        """Yields everything the file holds in a database of its own, freed when the scope closes."""
        file = LibraryFile(self._resolved(bpy.data))

        def everything(contents: LibraryContents) -> dict[type[bpy.types.ID], tuple[str, ...]]:
            return {kind: contents.names(kind) for kind in ID_COLLECTIONS if issubclass(kind, bpy.types.ID) and not issubclass(kind, bpy.types.WorkSpace)}

        with bpy.data.temp_data(filepath="") as data:
            yield file.contents().bind(lambda contents: file.link(everything(contents), data=data)).map(lambda _: data)

    def _resolved(self, data: bpy.types.BlendData, /) -> Path:
        return Path(bpy.path.abspath(str(self.path), start=str(Path(data.filepath).parent))).absolute()

    def _loaded[T: bpy.types.ID](self, selection: Mapping[type[T], Iterable[str]], database: bpy.types.BlendData | None, /, **options: bool) -> Outcome[tuple[T, ...]]:
        data = bpy.data if database is None else database
        path = self._resolved(data)
        absent = partial(Fault.of, Reason.ABSENT, path)
        wanted = tuple((kind, collection_name(kind), name) for kind, names in selection.items() for name in names)
        requests = {store: tuple(dict.fromkeys(name for _, held, name in wanted if held == store)) for store in dict.fromkeys(store for _, store, _ in wanted)}
        refused = frozenset(map(collection_name, (bpy.types.Library, *((bpy.types.WorkSpace,) if options["link"] else ()))))
        try:
            with _library(data.libraries.load, str(path), **options) as (source, target):
                offered = {store: frozenset(getattr(source, store)) for store in requests.keys() & set(dir(source)) - refused}
                missing = tuple(name for store, names in requests.items() for name in ((name for name in names if name not in offered[store]) if store in offered else (store,)))
                if missing:
                    return accumulated(Error(absent(member=name)) for name in missing)
                for store, names in requests.items():
                    setattr(target, store, list(names))
            blocks: dict[tuple[str, str], bpy.types.ID | None] = {(store, name): block for store, names in requests.items() for name, block in zip(names, getattr(target, store), strict=True)}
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


def reload_library(library: bpy.types.Library, path: Path | None = None, /) -> Outcome[bpy.types.Library]:
    """Reads a library's linked data again, from its own file or from the one at `path`, returning the library that stands for it afterwards."""
    original = library.filepath
    request = original if path is None else str(path)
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
    found = next((held for held in bpy.data.libraries if held.is_archive == archive and absolute_path(held, held.filepath) == destination), None)
    return option.of_optional(found).to_result_with(lambda: Fault.of(Reason.ABSENT, request, member=bpy.types.Library.__name__))


def create_override[T: bpy.types.ID](block: T, /, *, remap_local_usages: bool = False) -> Outcome[T]:
    """Overrides one linked data-block. `remap_local_usages` points local users of the linked one at the override."""
    return _created(block, lambda: block.override_create(remap_local_usages=remap_local_usages))


def create_override_hierarchy[T: bpy.types.ID](block: T, view_layer: bpy.types.ViewLayer, /, *, reference: bpy.types.ID | None = None, do_fully_editable: bool = False) -> Outcome[T]:
    """Overrides a linked object or collection with what it depends on and places it in a view layer, beside `reference` when given."""
    scene = owning_id(view_layer, bpy.types.Scene).to_result_with(lambda: Fault.of(Reason.ABSENT, view_layer, member="scene"))
    return scene.bind(lambda held: _created(block, lambda: block.override_hierarchy_create(held, view_layer, reference=reference, do_fully_editable=do_fully_editable)))


def _created[T: bpy.types.ID](block: T, create: Callable[[], bpy.types.ID | None], /) -> Outcome[T]:
    return bpy_call(block, create).bind(lambda made: Ok(made) if isinstance(made, type(block)) else Error(Fault.of(Reason.ABSENT, block, member="library override")))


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
    """Rebuilds the hierarchies below the given overrides from their libraries, keeping the changes made to them, by default every one in the file.

    Options are those of `bpy.types.IDOverrideLibrary.resync`. Rebuilding replaces the data-blocks, so hold them by `IdReference`.

    Returns:
        What a person still has to settle, or a fault for each hierarchy that was not rebuilt, the others done.
    """
    local = (block.override_library for block in bpy.data.all_ids if block.library is None)
    roots = {root: None for held in local if held is not None and (root := held.hierarchy_root) is not None and root.library is None} if blocks is None else blocks

    def resynced(name: str, reference: IdReference[bpy.types.ID]) -> Outcome[bool]:
        def rebuilt(held: bpy.types.IDOverrideLibrary) -> bool:
            return held.resync(scene, view_layer=view_layer, residual_storage=residual_storage, do_hierarchy_enforce=do_hierarchy_enforce, do_whole_hierarchy=do_whole_hierarchy)

        found = reference.resolve().bind(_override).bind(lambda held: bpy_call(name, rebuilt, held))
        return found.filter_with(bool, lambda _: Fault.of(Reason.ABSENT, name, member="linked reference"))

    held_roots = tuple((root.name_full, IdReference.of(root)) for root in roots)
    return accumulated(starmap(resynced, held_roots)).map(lambda _: OverrideResync.current())


def _override(block: bpy.types.ID, /) -> Outcome[bpy.types.IDOverrideLibrary]:
    return option.of_optional(block.override_library).to_result_with(lambda: Fault.of(Reason.ABSENT, block, member="library override"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LibraryContents", "LibraryFile", "OverrideResync", "create_override", "create_override_hierarchy", "overridden_properties", "reload_library", "resync_overrides"]
