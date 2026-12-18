"""Library loads exposing full Blender 5.4 `BlendDataLibraries.load` flags, import records, linked packing, and template escaping."""

from collections.abc import Callable, Generator, Mapping, Sequence
from contextlib import AbstractContextManager, contextmanager, ExitStack
from functools import partial
from pathlib import Path
from typing import Literal, overload, Self, TYPE_CHECKING, TypedDict, Unpack

import bpy
from expression import Error, NOTHING, Ok, Option, option
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records import accumulated, Fault, Outcome, Reason

from ..data.ids.ids import collection_name, Handle, pack_linked_hierarchy, STORES
from ..data.rna.descriptors import converted_value, Descriptor, written
from ..data.rna.paths import parsed_path
from ..errors import HostReason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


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
def _opened(data: bpy.types.BlendData, path: Path, load: LoadOptions) -> AbstractContextManager[tuple[object, object]]:
    """Opens a Blender 5.4 library load context manager."""
    opened: AbstractContextManager[tuple[object, object]] = data.libraries.load(str(path), **load)  # type: ignore[func-returns-value]  # ty: ignore[invalid-assignment]
    return opened


def sourced[T](
    data: bpy.types.BlendData, path: Path, take: Callable[[object], tuple[T, Mapping[str, Sequence[str]]]], **load: Unpack[LoadOptions]
) -> Outcome[tuple[T, dict[str, tuple[bpy.types.ID | str | None, ...]]]]:
    """Returns source selection with loaded destination slots, unreadable fault when library load refuses the file."""

    def requested(ends: tuple[object, object]) -> tuple[object, T, Mapping[str, Sequence[str]]]:
        value, chosen = take(ends[0])
        seq.iter(lambda row: setattr(ends[1], row[0], list(row[1])))(chosen.items())
        return ends[1], value, chosen

    unreadable = partial(Fault.of, Reason.UNREADABLE, path)
    with ExitStack() as loading:

        @catch(exception=OSError)
        def entered(opened: AbstractContextManager[tuple[object, object]]) -> tuple[object, object]:
            return loading.enter_context(opened)

        requests = _opened(data, path, load).map_error(unreadable).bind(lambda opened: entered(opened).map_error(unreadable)).map(requested)
    return requests.map(lambda held: (held[1], {name: tuple(getattr(held[0], name)) for name in held[2]}))


@contextmanager
def inspected(path: Path) -> Generator[Outcome[bpy.types.BlendData]]:
    """Yields temporary BlendData of another file until scope exit, leaving libraries and workspaces unlinked."""
    stores = frozenset(identifier for kind, identifier in STORES.items() if not issubclass(kind, bpy.types.Library | bpy.types.WorkSpace))
    with bpy.data.temp_data(filepath="") as data:
        yield sourced(data, path, lambda source: (None, {name: getattr(source, name) for name in dir(source) if name in stores}), link=True).map(lambda _: data)


def library_listing(source: object, kind: type[bpy.types.ID], path: Path) -> Outcome[tuple[str, tuple[str, ...]]]:
    """Lists available block names of `kind` inside an opened library source."""
    store = collection_name(kind)
    absent = partial(Fault.of, Reason.ABSENT, path, member=store)
    return (
        Error(absent())
        if issubclass(kind, bpy.types.Library)
        else catch(getattr, exception=AttributeError)(source, store).map_error(absent).bind(lambda names: converted_value(names, tuple[str, ...], path)).map(lambda names: (store, names))
    )


def blocks_loaded[T: bpy.types.ID](path: Path, kind: type[T], names: tuple[str, ...], **load: Unpack[LoadOptions]) -> Outcome[tuple[T, ...]]:
    """Links, packs, appends, or creates library overrides for named blocks using full Blender 5.4 `BlendDataLibraries.load` flags."""

    def chosen(source: object) -> tuple[Outcome[tuple[str, tuple[str, ...]]], Mapping[str, Sequence[str]]]:
        found = library_listing(source, kind, path).bind(
            lambda listing: accumulated(Ok(name).filter_with(listing[1].__contains__, lambda held: Fault.of(Reason.ABSENT, path, member=held)) for name in names).map(
                lambda selected: (listing[0], selected)
            )
        )
        return found, dict(found.to_option().to_list())

    return sourced(bpy.data, path, chosen, **load).bind(
        lambda answer: answer[0].bind(
            lambda picked: accumulated(Ok(block) if isinstance(block, kind) else Error(Fault.of(Reason.ABSENT, path, member=name)) for name, block in zip(picked[1], answer[1][picked[0]]))
        )
    )


# --- [LIBRARIES]


def reloaded(library: bpy.types.Library, path: Option[Path] = NOTHING) -> Outcome[bpy.types.Library]:
    """Reloads library, relocating it to path when given."""
    return (
        accumulated(written(library, ("filepath",), str(target)) for target in path.to_list())
        .bind(lambda _: catch(library.reload, exception=RuntimeError)().map_error(partial(Fault.of, HostReason.REFUSED, f"{library!r}.reload")))
        .map(lambda _: library)
    )


def linked_packed(root: bpy.types.ID, /) -> Outcome[bpy.types.ID]:
    """Packs a linked ID and its linked dependency hierarchy into the open file via `bpy.data.pack_linked_ids_hierarchy`."""
    return pack_linked_hierarchy(root)


@overload
def template_escaped(path: str, /) -> str: ...
@overload
def template_escaped(path: bytes, /) -> bytes: ...
def template_escaped(path: str | bytes, /) -> str | bytes:
    """Escapes template syntax in a filesystem path via Blender 5.4 `bpy.path.template_escape`."""
    return bpy.path.template_escape(path)


# --- [OVERRIDES]


def override_made(block: bpy.types.ID, make: Callable[[bpy.types.ID], bpy.types.ID | None], /) -> Outcome[bpy.types.ID]:
    """Creates an override through `ID.override_create` or `ID.override_hierarchy_create`."""
    return (
        catch(make, exception=RuntimeError)(block)
        .map_error(partial(Fault.of, HostReason.REFUSED, block))
        .bind(lambda held: option.of_optional(held).to_result_with(lambda: Fault.of(Reason.ABSENT, block, member="override_library")))
    )


def _overridden[R](block: bpy.types.ID, call: Callable[[bpy.types.IDOverrideLibrary], R], /) -> Outcome[R]:
    """Runs an `IDOverrideLibrary` operation on the ID's override."""
    return (
        option
        .of_optional(block.override_library)
        .to_result_with(lambda: Fault.of(Reason.ABSENT, block, member="override_library"))
        .bind(lambda held: catch(call, exception=RuntimeError)(held).map_error(partial(Fault.of, HostReason.REFUSED, held)))
    )


def override_resynced(
    block: bpy.types.ID, scene: bpy.types.Scene, *, view_layer: Option[bpy.types.ViewLayer] = NOTHING, residual_storage: Option[bpy.types.Collection] = NOTHING, **flags: bool
) -> Outcome[None]:
    """Rebuilds an ID's override hierarchy through `IDOverrideLibrary.resync`."""
    return (
        _overridden(block, lambda held: held.resync(scene=scene, view_layer=view_layer.to_optional(), residual_storage=residual_storage.to_optional(), **flags))
        .filter_with(bool, lambda _: Fault.of(Reason.ABSENT, block, member="override_library reference"))
        .map(lambda _: None)
    )


def edits(block: bpy.types.ID) -> Outcome[tuple[Descriptor[bpy.types.Property], ...]]:
    """Returns descriptor per property the ID's library override edits."""
    return _overridden(block, lambda held: tuple(held.properties)).bind(
        lambda items: accumulated(parsed_path(item.rna_path).bind(lambda path: Descriptor.resolve(block, path, bpy.types.Property)) for item in items)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "ImportItem",
    "Imported",
    "LoadOptions",
    "OverrideResync",
    "blocks_loaded",
    "edits",
    "inspected",
    "library_listing",
    "linked_packed",
    "override_made",
    "override_resynced",
    "reloaded",
    "sourced",
    "template_escaped",
]
