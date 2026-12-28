"""Other blend files: reading their contents, linking and appending from them, and reloading what is linked."""

from collections.abc import Callable, Generator, Iterable, Mapping, Sequence
from contextlib import AbstractContextManager, contextmanager
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import Literal, Protocol, Self, TYPE_CHECKING, TypeIs

import bpy
from expression import Error, Ok, option
import msgspec

from rasm.blend_files.paths import absolute_path
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import collection_name, ID_COLLECTIONS, IdReference
from rasm.records.faults import accumulated, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

# --- [FILES]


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


# --- [IMPORTS]


class BlendImportItem(msgspec.Struct, frozen=True, kw_only=True):
    """`bpy.types.BlendImportContextItem` kept past its handler, each data-block by reference."""

    name: str
    id_type: "rna_enums.IdTypeItems"
    append_action: Literal["UNSET", "KEEP_LINKED", "REUSE_LOCAL", "MAKE_LOCAL", "COPY_LOCAL"]
    import_info: frozenset[str]
    source_libraries: tuple[Path, ...]
    id: IdReference[bpy.types.ID] | None
    source_library: IdReference[bpy.types.Library] | None
    library_override_id: IdReference[bpy.types.ID] | None
    reusable_local_id: IdReference[bpy.types.ID] | None

    @classmethod
    def of(cls, item: bpy.types.BlendImportContextItem, /) -> Self:
        """Copies one item while its handler runs."""

        def reference[T: bpy.types.ID](block: T | None, /) -> IdReference[T] | None:
            return None if block is None else IdReference.of(block)

        return cls(
            name=item.name,
            id_type=item.id_type,
            append_action=item.append_action,
            import_info=frozenset(item.import_info),
            source_libraries=tuple(Path(library.filepath) for library in item.source_libraries),
            id=reference(item.id),
            source_library=reference(item.source_library),
            library_override_id=reference(item.library_override_id),
            reusable_local_id=reference(item.reusable_local_id),
        )


class BlendImport(msgspec.Struct, frozen=True, kw_only=True):
    """`bpy.types.BlendImportContext` kept past the `blend_import_pre` or `blend_import_post` handler that received it."""

    process_stage: Literal["INIT", "DONE"]
    options: frozenset[str]
    items: tuple[BlendImportItem, ...]

    @classmethod
    def of(cls, context: bpy.types.BlendImportContext, /) -> Self:
        """Copies the import while its handler runs."""
        return cls(process_stage=context.process_stage, options=frozenset(context.options), items=tuple(map(BlendImportItem.of, context.import_items)))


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BlendImport", "BlendImportItem", "LibraryContents", "LibraryFile", "reload_library"]
