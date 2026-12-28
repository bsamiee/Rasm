"""Assets published to a library, and the catalogs they are filed under."""

from collections.abc import Generator, Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import chain, count
from pathlib import Path
from typing import Annotated, Final, Self, TYPE_CHECKING
from uuid import NAMESPACE_URL, UUID, uuid5

import bpy
from expression import Error, Ok, option, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.blend_files.jobs import FileJob
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.files import atomic_write, RecordFile
from rasm.records.transactions import commit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [TYPES] ----------------------------------------------------------------------------

type CatalogPath = Annotated[str, msgspec.Meta(pattern=r"\A(?!(?:.*/)?\.(?:/|\Z))[^:/\\\s]+(?:[ /][^:/\\\s]+)*\Z")]


class Catalog(msgspec.Struct, frozen=True, kw_only=True):
    """Place in an asset library's catalog tree, `simple_name` standing for it in files that lost the tree."""

    uuid: UUID
    path: str
    simple_name: str


class CatalogFile(msgspec.Struct, frozen=True, kw_only=True):
    """Catalogs of an asset library, in Blender's `blender_assets.cats.txt` at its root."""

    path: Path
    catalogs: tuple[Catalog, ...] = ()

    @classmethod
    def read(cls, library: Path, /) -> Outcome[Self]:
        """Reads the catalogs of the library at a folder, none for a library without a definition file."""
        path = library / "blender_assets.cats.txt"
        return _record(path).found().bind(lambda text: _parsed(text.default_value(""), path)).map(lambda catalogs: cls(path=path, catalogs=catalogs))

    def find(self, catalog: UUID | str, /) -> Outcome[Catalog]:
        """Returns the catalog with a UUID, or the first at a path."""
        found = next((held for held in self.catalogs if (held.uuid if isinstance(catalog, UUID) else held.path) == catalog), None)
        return option.of_optional(found).to_result_with(lambda: Fault.of(Reason.ABSENT, self.path, member=catalog))

    def add(self, paths: Iterable[CatalogPath], /, *, namespace: str) -> Outcome[Self]:
        """Adds a catalog to the file at each path it lacks, keeping its comments and what others wrote meanwhile. A namespace gives a path the same UUID on every machine."""
        wanted = frozenset(paths)
        if wanted <= {held.path for held in self.catalogs}:
            return Ok(self)

        def extended(text: str) -> Outcome[str]:
            return _parsed(text, self.path).map(lambda held: _appended(text, held, sorted(wanted - {catalog.path for catalog in held}), namespace))

        written = _record(self.path).update(extended, initial="")
        return written.bind(lambda update: _parsed(update.after, self.path)).map(lambda catalogs: msgspec.structs.replace(self, catalogs=catalogs))


class AssetMetadata(msgspec.Struct, frozen=True, kw_only=True):
    """Catalog, credits, tags and import method of an asset. A text left at `None` keeps what the data-block already states.

    `catalog` is a path in the catalog tree, or the UUID of one of several catalogs at a path. `key` names the asset for the tool that made it, under the tool's namespace.
    """

    catalog: CatalogPath | UUID
    key: Identifier | None = None
    description: str | None = None
    author: str | None = None
    copyright: str | None = None
    license: str | None = None
    tags: frozenset[str] = frozenset()
    preferred_import_method: "rna_enums.AssetImportMethodItems | None" = None

    def __post_init__(self) -> None:
        """Refuses a catalog path Blender cannot store."""
        if isinstance(self.catalog, str):
            msgspec.convert(self.catalog, CatalogPath)

    @staticmethod
    def key_of(asset: bpy.types.AssetRepresentation, namespace: str, /) -> str | None:
        """Returns the key a tool gave an asset, `None` for an asset of any other."""
        return None if asset.metadata is None else try_downcast(str, asset.metadata.get(namespace))

    def mark[T: bpy.types.ID](self, block: T, catalogs: CatalogFile, /, *, namespace: str, scope: ExitStack | None = None, preview: bool = True) -> Outcome[T]:
        """Marks a data-block as an asset filed in one of `catalogs`, or changes the metadata it holds, until `scope` closes when given. `preview` renders one where none is held."""
        return catalogs.find(self.catalog).bind(lambda catalog: self._marked(block, str(catalog.uuid), namespace, scope, preview=preview))

    def _marked[T: bpy.types.ID](self, block: T, catalog_id: str, namespace: str, scope: ExitStack | None, /, *, preview: bool) -> Outcome[T]:
        texts = (("description", self.description), ("author", self.author), ("copyright", self.copyright), ("license", self.license))
        method = self.preferred_import_method
        values: dict[str, Value] = {
            **{name: value for name, value in texts if value is not None},
            "catalog_id": catalog_id,
            "use_preferred_import_method": method is not None,
            **({"preferred_import_method": method} if method is not None else {}),
        }

        with ExitStack() as changes:

            def filed(data: bpy.types.AssetMetaData) -> Outcome[T]:
                self._labeled(data, namespace, changes)
                return write(data, values, scope=changes).map(lambda _: block)

            try:
                if block.asset_data is None:
                    changes.callback(setattr, block, "use_fake_user", block.use_fake_user)
                    block.asset_mark()
                    changes.callback(block.asset_clear)
                result = option.of_optional(block.asset_data).to_result_with(lambda: Fault.of(Reason.ABSENT, block, member="asset_data")).bind(filed)
                if result.is_ok() and preview and block.preview is None:
                    block.asset_generate_preview()
                return commit(result, changes, scope)
            except (ReferenceError, RuntimeError, TypeError) as error:
                return Error(Fault.of(BlenderReason.REFUSED, block, error))

    def _labeled(self, data: bpy.types.AssetMetaData, namespace: str, changes: ExitStack, /) -> None:
        """Writes the tags and key, which are no RNA members, and puts back the ones they replace when `changes` unwinds."""
        held, active = tuple(tag.name for tag in data.tags), data.active_tag

        def tagged(name: str) -> None:
            data.tags.new(name)

        def restored() -> None:
            seq.iter(data.tags.remove)(tuple(data.tags))
            seq.iter(tagged)(held)
            data.active_tag = active

        changes.callback(restored)
        seq.iter(data.tags.remove)(tag for tag in tuple(data.tags) if tag.name not in self.tags)
        seq.iter(tagged)(sorted(self.tags.difference(held)))
        if self.key is not None:
            if namespace in data:
                changes.callback(data.__setitem__, namespace, data[namespace])
            else:
                changes.callback(data.pop, namespace, None)
            data[namespace] = self.key


# --- [VALUES] ---------------------------------------------------------------------------

_HEADER: Final = "VERSION 1"
_SIMPLE_NAME: Final = Descriptor.of(bpy.types.AssetMetaData, "catalog_simple_name", bpy.types.StringProperty).prop

# --- [OPERATIONS] -----------------------------------------------------------------------


def _record(path: Path, /) -> RecordFile[str]:
    return RecordFile(path=path, decoder=lambda raw: raw.decode(errors="surrogateescape"), encoder=lambda text: text.encode(errors="surrogateescape"))


def _simple_name(path: str, /) -> str:
    """Names a catalog as Blender does, by the end of its path where the whole is too long."""
    encoded, limit = path.replace("/", "-").encode(), _SIMPLE_NAME.length_max
    return encoded.decode() if len(encoded) < limit else f"...{encoded[4 - limit :].decode(errors='ignore')}"


def _parsed(text: str, path: Path, /) -> Outcome[tuple[Catalog, ...]]:
    refused = partial(Fault.of, Reason.UNREADABLE, path)

    def row(line: str) -> Outcome[Catalog]:
        match line.split(":", 2):
            case (uuid, place, *rest) if place := place.strip().strip("/"):
                return catch(UUID, exception=ValueError)(uuid.strip()).map_error(refused).map(lambda held: Catalog(uuid=held, path=place, simple_name=rest[0].strip() if rest else _simple_name(place)))
            case _:
                return Error(refused(f"malformed catalog line {line!r}"))

    match tuple(stripped for raw in text.splitlines() if (stripped := raw.strip()) and not stripped.startswith("#")):
        case ():
            return Ok(())
        case (header, *rows) if header == _HEADER:
            return accumulated(map(row, rows))
        case (header, *_):
            return Error(refused(f"it opens with {header!r}, not {_HEADER}"))


def _appended(text: str, held: tuple[Catalog, ...], paths: list[str], namespace: str, /) -> str:
    taken = {catalog.uuid for catalog in held}

    def row(path: str) -> str:
        seed = uuid5(NAMESPACE_URL, f"{namespace}/{path}")
        uuid = next(candidate for candidate in chain((seed,), (uuid5(seed, str(index)) for index in count())) if candidate not in taken)
        return f"{uuid}:{path}:{_simple_name(path)}"

    newline = "\r\n" if "\r\n" in text else "\n"
    opening = () if any(line.strip() == _HEADER for line in text.splitlines()) else ("# Blender Asset Catalog Definition File", "", _HEADER, "")
    return newline.join((*((text.removesuffix(newline),) if text else ()), *opening, *map(row, paths), ""))


def publish_assets(library: Path, name: str, assets: Mapping[bpy.types.ID, AssetMetadata], /, *, namespace: str, keep_marked: bool = False, compress: bool = False) -> Outcome[FileJob[Path]]:
    """Writes data-blocks to `<name>.blend` below a library folder once their previews are rendered, adding the catalogs the library lacks.

    An open library stays readable, as the finished file takes the place of the old one and other publishers wait while the catalogs change.

    Args:
        library: Folder of the asset library.
        name: File to write, without its suffix, in a subfolder when it holds `/`.
        assets: Metadata by data-block. What each depends on is written with it.
        namespace: Name of the publishing tool, under which it finds its catalogs and asset keys again.
        keep_marked: Whether the data-blocks stay assets of the open file.
        compress: Whether the file is compressed.

    Returns:
        The job writing the file, or an `OUTSIDE` fault for a name that leaves the library.
    """
    root = library.absolute()
    target = root / f"{name}.blend"
    if not target.parent.resolve().is_relative_to(root.resolve()):
        return Error(Fault.of(Reason.OUTSIDE, library, target, member=root))
    entries = tuple((IdReference.of(block), metadata) for block, metadata in assets.items())

    def resolved() -> Outcome[tuple[tuple[bpy.types.ID, AssetMetadata], ...]]:
        return accumulated(held.resolve().map(lambda block: (block, metadata)) for held, metadata in entries)

    def steps() -> Generator[None, None, Outcome[Path]]:
        render = seq.iter(lambda block: block.asset_generate_preview())
        requested = resolved().bind(lambda blocks: bpy_call(target, render, tuple(block for block, _ in blocks if block.preview is None)))
        while bpy.app.is_job_running("RENDER_PREVIEW"):
            yield
        catalogs = requested.bind(lambda _: CatalogFile.read(root)).bind(
            lambda held: held.add((metadata.catalog for metadata in assets.values() if isinstance(metadata.catalog, str)), namespace=namespace)
        )
        with ExitStack() as marks:
            marked = catalogs.bind(lambda held: resolved().bind(lambda blocks: accumulated(metadata.mark(block, held, namespace=namespace, scope=marks, preview=False) for block, metadata in blocks)))
            written = marked.bind(lambda blocks: atomic_write(target, lambda stage: _written(stage, set(blocks), compress=compress)))
            return commit(written, marks) if keep_marked else written

    return Ok(FileJob(target=target, steps=steps()))


def _written(stage: Path, blocks: set[bpy.types.ID], /, *, compress: bool) -> Outcome[Path]:
    """Writes beside the hidden folder of a stage first, as Blender counts relative paths from the folder it writes to."""
    beside = stage.parent.with_suffix(stage.suffix)
    try:
        bpy.data.libraries.write(str(beside), blocks, path_remap="RELATIVE_ALL", fake_user=True, compress=compress)
        return Ok(beside.replace(stage))
    except (OSError, RuntimeError) as error:
        return Error(Fault.of(Reason.UNWRITABLE, stage.name, error))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AssetMetadata", "Catalog", "CatalogFile", "publish_assets"]
