"""Library loads exposing full Blender 5.4 `BlendDataLibraries.load` flags, import records, linked packing, and template escaping."""

from collections.abc import Callable, Generator, Mapping, Sequence
from contextlib import AbstractContextManager, contextmanager
from functools import partial
import os
from pathlib import Path
from types import MappingProxyType
from typing import Literal, Protocol, Self, TYPE_CHECKING, TypedDict, Unpack

import bpy
from expression import Error, NOTHING, Ok, Option, option
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..data.ids.references import collection_name, Handle, STORES
from ..data.rna.descriptors import converted_value, Descriptor
from ..data.rna.paths import parsed_path
from ..errors import HostReason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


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
    """All Blender 5.4 `BlendDataLibraries.load` boolean keywords."""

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


class ImportItem(msgspec.Struct, frozen=True, kw_only=True):
    """Copied `BlendImportContextItem` metadata holding session handles safe past handler exit."""

    name: str
    kind: "rna_enums.IdTypeItems"
    action: Literal["UNSET", "KEEP_LINKED", "REUSE_LOCAL", "MAKE_LOCAL", "COPY_LOCAL"]
    info: frozenset[str]
    block: Option[Handle[bpy.types.ID]]
    source: Option[Handle[bpy.types.Library]]
    sources: tuple[Path, ...]
    override: Option[Handle[bpy.types.ID]]
    reusable: Option[Handle[bpy.types.ID]]


class Imported(msgspec.Struct, frozen=True, kw_only=True):
    """Import metadata that outlives a `blend_import_*` handler callback."""

    stage: Literal["INIT", "DONE"]
    options: frozenset[str]
    items: tuple[ImportItem, ...]

    @classmethod
    def of(cls, context: bpy.types.BlendImportContext) -> Self:
        """Copies import context metadata during its handler."""
        return cls(
            stage=context.process_stage,
            options=frozenset(context.options),
            items=tuple(
                ImportItem(
                    name=item.name,
                    kind=item.id_type,
                    action=item.append_action,
                    info=frozenset(item.import_info),
                    block=option.of_optional(item.id).map(Handle.of),
                    source=option.of_optional(item.source_library).map(Handle.of),
                    sources=tuple(Path(library.filepath) for library in item.source_libraries),
                    override=option.of_optional(item.library_override_id).map(Handle.of),
                    reusable=option.of_optional(item.reusable_local_id).map(Handle.of),
                )
                for item in context.import_items
            ),
        )


class OverrideResync(msgspec.Struct, frozen=True, kw_only=True):
    """Libraries needing resave after resync, paired with resync leftover object handles."""

    libraries: tuple[Handle[bpy.types.Library], ...]
    leftovers: tuple[Handle[bpy.types.Object], ...]

    @classmethod
    def read(cls) -> Self:
        """Returns resync-flagged libraries and `OVERRIDE_RESYNC_LEFTOVERS` objects."""
        leftovers = catch(lambda: bpy.data.collections["OVERRIDE_RESYNC_LEFTOVERS"], exception=KeyError)().to_option()
        return cls(
            libraries=tuple(Handle.of(library) for library in bpy.data.libraries if library.needs_liboverride_resync),
            leftovers=tuple(Handle.of(block) for held in leftovers.to_list() for block in held.all_objects),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOADS]


@catch(exception=ValueError)
def opened_library(data: bpy.types.BlendData, path: Path, load: LoadOptions) -> AbstractContextManager[tuple[LibrarySource, object]]:
    """Opens a Blender 5.4 library load context manager."""
    opened: AbstractContextManager[tuple[LibrarySource, object]] = data.libraries.load(str(path), **load)  # type: ignore[func-returns-value]  # ty: ignore[invalid-assignment]
    return opened


def sourced[T](
    data: bpy.types.BlendData, path: Path, take: Callable[[LibrarySource], Outcome[tuple[T, Mapping[str, Sequence[str]]]]], **load: Unpack[LoadOptions]
) -> Outcome[tuple[T, dict[str, tuple[bpy.types.ID | None, ...]]]]:
    """Selects data-block names from a native library. Blender transfers the selection as the context exits."""
    unreadable = partial(Fault.of, Reason.UNREADABLE, path)

    def loaded(opened: AbstractContextManager[tuple[LibrarySource, object]]) -> Outcome[tuple[T, dict[str, tuple[bpy.types.ID | None, ...]]]]:
        try:
            with opened as (source, target):
                selected = take(source)
                requests = tuple((name, list(names)) for _, selection in selected.to_option().to_list() for name, names in selection.items())
                for name, names in requests:
                    setattr(target, name, names)
        except (OSError, RuntimeError) as error:
            return Error(unreadable(error))

        def results(selection: tuple[T, Mapping[str, Sequence[str]]]) -> tuple[T, dict[str, tuple[bpy.types.ID | None, ...]]]:
            value, requested = selection
            return value, {name: tuple(getattr(target, name)) for name in requested}

        return selected.map(results)

    return opened_library(data, path, load).map_error(unreadable).bind(loaded)


@contextmanager
def inspected(path: Path) -> Generator[Outcome[bpy.types.BlendData]]:
    """Yields temporary BlendData of another file until scope exit, leaving libraries and workspaces unlinked."""
    stores = frozenset(identifier for kind, identifier in STORES.items() if not issubclass(kind, bpy.types.Library | bpy.types.WorkSpace))
    with bpy.data.temp_data(filepath="") as data:
        yield sourced(data, path, lambda source: Ok((None, {name: getattr(source, name) for name in dir(source) if name in stores})), link=True).map(lambda _: data)


def inventory(path: Path, /, *, assets_only: bool = False) -> Outcome[LibraryContents]:
    """Reads a library's metadata and names without linking or appending any data-blocks."""
    stores = frozenset(STORES.values()) - {collection_name(bpy.types.Library)}
    path = Path(os.fsdecode(bpy.path.abspath(str(path)))).absolute()

    def read(source: LibrarySource) -> Outcome[tuple[LibraryContents, Mapping[str, Sequence[str]]]]:
        return Ok((
            LibraryContents(
                version=source.version,
                dependencies=tuple((Path(os.fsdecode(bpy.path.abspath(name, start=str(path.parent)))), archive) for name, archive in source.libraries),
                collections=MappingProxyType({name: tuple(getattr(source, name)) for name in dir(source) if name in stores}),
            ),
            {},
        ))

    return sourced(bpy.data, path, read, assets_only=assets_only).map(lambda report: report[0])


def blocks_loaded[T: bpy.types.ID](path: Path, kind: type[T], names: tuple[str, ...], *, data: bpy.types.BlendData | None = None, **load: Unpack[LoadOptions]) -> Outcome[tuple[T, ...]]:
    """Links, packs, appends, or creates library overrides for named blocks using full Blender 5.4 `BlendDataLibraries.load` flags."""
    store = collection_name(kind)
    absent = partial(Fault.of, Reason.ABSENT, path)

    def available(source: object) -> Outcome[tuple[None, Mapping[str, Sequence[str]]]]:
        def selected(listed: tuple[str, ...]) -> Outcome[tuple[None, Mapping[str, Sequence[str]]]]:
            names_in_library = frozenset(listed)
            return accumulated(Ok(name).filter_with(names_in_library.__contains__, lambda missing: absent(member=missing)) for name in names).map(lambda present: (None, {store: present}))

        return (
            Error(absent(member=store))
            if issubclass(kind, bpy.types.Library)
            else catch(getattr, exception=AttributeError)(source, store)
            .map_error(lambda error: absent(error, member=store))
            .bind(lambda held: converted_value(held, tuple[str, ...], path))
            .bind(selected)
        )

    return sourced(bpy.data if data is None else data, path, available, **load).bind(
        lambda answer: accumulated(Ok(block) if isinstance(block, kind) else Error(Fault.of(Reason.ABSENT, path, member=name)) for name, block in zip(names, answer[1][store], strict=True))
    )


# --- [LIBRARIES]


def reloaded(library: bpy.types.Library, path: Option[Path] = NOTHING) -> Outcome[bpy.types.Library]:
    """Reloads library, relocating it to path when given."""
    original = library.filepath
    request = path.map(str).default_value(original)
    destination = os.path.normpath(bpy.path.abspath(request))
    try:
        if request != original:
            library.filepath = request
        library.reload()
    except (OSError, RuntimeError, ValueError) as error:
        if request != original:
            library.filepath = original
        return Error(Fault.of(HostReason.REFUSED, request, error))
    return option.of_optional(next((held for held in bpy.data.libraries if os.path.normpath(bpy.path.abspath(held.filepath)) == destination), None)).to_result_with(
        lambda: Fault.of(Reason.ABSENT, request, member=bpy.types.Library.__name__)
    )


# --- [OVERRIDES]


def override_made[T: bpy.types.ID](block: T, make: Callable[[T], T | None], /) -> Outcome[T]:
    """Creates an override through `ID.override_create` or `ID.override_hierarchy_create`."""
    return (
        catch(make, exception=RuntimeError)(block)
        .map_error(partial(Fault.of, HostReason.REFUSED, block))
        .bind(lambda held: option.of_optional(held).to_result_with(lambda: Fault.of(Reason.ABSENT, block, member="override_library")))
    )


def overridden[R](block: bpy.types.ID, call: Callable[[bpy.types.IDOverrideLibrary], R], /) -> Outcome[R]:
    """Runs an `IDOverrideLibrary` operation on the ID's override."""
    return (
        option
        .of_optional(block.override_library)
        .to_result_with(lambda: Fault.of(Reason.ABSENT, block, member="override_library"))
        .bind(lambda held: catch(call, exception=RuntimeError)(held).map_error(partial(Fault.of, HostReason.REFUSED, held)))
    )


def override_resynced(
    block: bpy.types.ID,
    scene: bpy.types.Scene,
    *,
    view_layer: bpy.types.ViewLayer | None = None,
    residual_storage: bpy.types.Collection | None = None,
    enforce_hierarchy: bool = False,
    whole_hierarchy: bool = False,
) -> Outcome[None]:
    """Rebuilds an ID's override hierarchy through `IDOverrideLibrary.resync`."""
    return (
        overridden(block, lambda held: held.resync(scene, view_layer=view_layer, residual_storage=residual_storage, do_hierarchy_enforce=enforce_hierarchy, do_whole_hierarchy=whole_hierarchy))
        .filter_with(bool, lambda _: Fault.of(Reason.ABSENT, block, member="override_library reference"))
        .map(lambda _: None)
    )


def edits(block: bpy.types.ID) -> Outcome[tuple[Descriptor[bpy.types.Property], ...]]:
    """Returns descriptor per property the ID's library override edits."""
    return overridden(block, lambda held: tuple(held.properties)).bind(
        lambda items: accumulated(parsed_path(item.rna_path).bind(lambda path: Descriptor.resolve(block, path, bpy.types.Property)) for item in items)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "ImportItem",
    "Imported",
    "LibraryContents",
    "LibrarySource",
    "LoadOptions",
    "OverrideResync",
    "blocks_loaded",
    "edits",
    "inspected",
    "inventory",
    "override_made",
    "override_resynced",
    "reloaded",
    "sourced",
]
