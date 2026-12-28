"""Assets published to a library, and the catalogs they are filed under."""

from collections.abc import Generator, Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import chain, count
from pathlib import Path
import re
from typing import Annotated, Final, Self, TYPE_CHECKING
from uuid import NAMESPACE_URL, UUID, uuid5

import bpy
from expression import Error, identity, Ok, option, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.blend_files.jobs import FileJob
from rasm.blend_files.libraries import LibraryContents, LibraryFile
from rasm.blend_files.paths import absolute_path
from rasm.blend_files.session import BlendFile
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.references import collection_name, IdReference
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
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
        method = self.preferred_import_method
        stated = {"description": self.description, "author": self.author, "copyright": self.copyright, "license": self.license, "preferred_import_method": method}

        def marked(catalog: Catalog) -> Outcome[T]:
            values: dict[str, Value] = {name: value for name, value in stated.items() if value is not None}
            values |= {"catalog_id": str(catalog.uuid), "use_preferred_import_method": method is not None}

            def filed(data: bpy.types.AssetMetaData) -> Outcome[T]:
                self._labeled(data, namespace, changes)
                return write(data, values, scope=changes).map(lambda _: block)

            with ExitStack() as changes:
                if block.asset_data is None:
                    changes.callback(setattr, block, "use_fake_user", block.use_fake_user)
                    block.asset_mark()
                    changes.callback(block.asset_clear)
                result = option.of_optional(block.asset_data).to_result_with(lambda: Fault.of(Reason.ABSENT, block, member="asset_data")).bind(filed)
                if result.is_ok() and preview and block.preview is None:
                    block.asset_generate_preview()
                return commit(result, changes, scope)

        return catalogs.find(self.catalog).bind(lambda catalog: bpy_call(block, marked, catalog).bind(identity))

    def _labeled(self, data: bpy.types.AssetMetaData, namespace: str, changes: ExitStack, /) -> None:
        """Writes the tags and key, which are no RNA members, and puts back the ones they replace when `changes` unwinds."""

        def tagged(names: Iterable[str]) -> None:
            seq.iter(data.tags.remove)(tuple(data.tags))
            for name in names:
                data.tags.new(name)

        changes.callback(setattr, data, "active_tag", data.active_tag)
        changes.callback(tagged, tuple(tag.name for tag in data.tags))
        tagged(sorted(self.tags))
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

# --- [CATALOGS]


def _record(path: Path, /) -> RecordFile[str]:
    return RecordFile(path=path, decoder=lambda raw: raw.decode(errors="surrogateescape"), encoder=lambda text: text.encode(errors="surrogateescape"))


def _simple_name(path: str, /) -> str:
    """Names a catalog as Blender does, by the end of its path where the whole is too long."""
    encoded, limit = path.replace("/", "-").encode(), _SIMPLE_NAME.length_max
    return encoded.decode() if len(encoded) < limit else f"...{encoded[4 - limit :].decode(errors='ignore')}"


def _parsed(text: str, path: Path, /) -> Outcome[tuple[Catalog, ...]]:
    """Reads a definition file as Blender does, which passes over a line that states no catalog."""
    match tuple(line for raw in text.splitlines() if (line := raw.strip()) and not line.startswith("#")):
        case (header, *_) if header != _HEADER:
            return Error(Fault.of(Reason.UNREADABLE, path, f"it opens with {header!r}, not {_HEADER}"))
        case lines:
            return Ok(tuple(catalog for line in lines[1:] for catalog in _catalog(line).to_option().to_list() if catalog.path))


@catch(exception=ValueError)
def _catalog(line: str, /) -> Catalog:
    uuid, place, *rest = line.split(":", 2)
    path = "/".join(filter(None, map(str.strip, re.split(r"[/\\]", place))))
    return Catalog(uuid=UUID(uuid.strip()), path=path, simple_name=rest[0].strip() if rest else _simple_name(path))


def _appended(text: str, held: tuple[Catalog, ...], paths: list[str], namespace: str, /) -> str:
    taken = {catalog.uuid for catalog in held}

    def row(path: str) -> str:
        seed = uuid5(NAMESPACE_URL, f"{namespace}/{path}")
        uuid = next(candidate for candidate in chain((seed,), (uuid5(seed, str(index)) for index in count())) if candidate not in taken)
        return f"{uuid}:{path}:{_simple_name(path)}"

    newline = "\r\n" if "\r\n" in text else "\n"
    opening = () if any(line.strip() == _HEADER for line in text.splitlines()) else ("# Blender Asset Catalog Definition File", "", _HEADER, "")
    return newline.join((*((text.removesuffix(newline),) if text else ()), *opening, *map(row, paths), ""))


# --- [FILES]


def publish_assets(
    library: Path, name: str, assets: Mapping[bpy.types.ID, AssetMetadata], /, *, namespace: str, replace: bool = False, keep_marked: bool = False, compress: bool = False
) -> Outcome[FileJob[Path]]:
    """Writes data-blocks to `<name>.blend` below a library folder once their previews are rendered, adding the catalogs the library lacks.

    An open library stays readable, as the finished file takes the place of the old one and other publishers wait while the catalogs change.
    What the data-blocks link from the file they replace becomes part of the new one.

    Args:
        library: Folder of the asset library.
        name: File to write, without its suffix, in a subfolder when it holds `/`.
        assets: Metadata by data-block. What each depends on is written with it.
        namespace: Name of the publishing tool, under which it finds its catalogs and asset keys again.
        replace: Whether assets the file holds besides these go. Each is a fault otherwise, and the file stays.
        keep_marked: Whether the data-blocks stay assets of the open file.
        compress: Whether the file is compressed.

    Returns:
        The job writing the file, or an `OUTSIDE` fault for a name that leaves the library, `TAKEN` for the open file, which `save_blend` writes.
    """
    root = library.absolute()
    target = root / f"{name}.blend"
    if not target.parent.resolve().is_relative_to(root.resolve()):
        return Error(Fault.of(Reason.OUTSIDE, library, target, member=root))
    if target == BlendFile.current().path:
        return Error(Fault.of(BlenderReason.TAKEN, name, "It is the open file", member=target))
    entries = tuple((IdReference.of(block), metadata) for block, metadata in assets.items())
    names = {(collection_name(type(block)), block.name) for block in assets}

    def resolved() -> Outcome[tuple[tuple[bpy.types.ID, AssetMetadata], ...]]:
        return accumulated(held.resolve().map(lambda block: (block, metadata)) for held, metadata in entries)

    def covered(contents: LibraryContents) -> Outcome[object]:
        lost = (f"{store} {asset}" for store, held in contents.collections.items() for asset in held if (store, asset) not in names)
        return accumulated(Error(Fault.of(Reason.UNMET, target, "The file there holds it", member=asset)) for asset in lost)

    def steps() -> Generator[float, None, Outcome[Path]]:
        render = seq.iter(lambda block: block.asset_generate_preview())
        requested = resolved().bind(lambda blocks: bpy_call(target, render, tuple(block for block, _ in blocks if (held := block.preview) is None or not held.is_image_custom)))
        while bpy.app.is_job_running("RENDER_PREVIEW"):
            yield 0.0
        ready = combined(requested, Ok(None) if replace or not target.is_file() else LibraryFile(target).contents(assets_only=True).bind(covered))
        catalogs = ready.bind(lambda *_: CatalogFile.read(root)).bind(
            lambda held: held.add((metadata.catalog for metadata in assets.values() if isinstance(metadata.catalog, str)), namespace=namespace)
        )
        with ExitStack() as marks:
            marked = catalogs.bind(lambda held: resolved().bind(lambda blocks: accumulated(metadata.mark(block, held, namespace=namespace, scope=marks, preview=False) for block, metadata in blocks)))
            written = marked.bind(lambda blocks: atomic_write(target, lambda stage: _written(stage, target, set(blocks), compress=compress)))
            return commit(written, marks) if keep_marked else written

    return Ok(FileJob(target=target, steps=steps()))


def _written(stage: Path, target: Path, blocks: set[bpy.types.ID], /, *, compress: bool) -> Outcome[Path]:
    """Writes beside the hidden folder of a stage, as Blender counts relative paths from the folder it writes to. A library of the target stands at that path meanwhile, as Blender makes local what links the file it writes."""
    beside = stage.parent.with_suffix(stage.suffix)

    @catch(exception=OSError)
    def saved() -> Path:
        bpy.data.libraries.write(str(beside), blocks, path_remap="RELATIVE_ALL", fake_user=True, compress=compress)
        return beside.replace(stage)

    with ExitStack() as places:
        replaced = tuple(held for held in bpy.data.libraries if not held.is_archive and absolute_path(held, held.filepath).resolve() == target.resolve())
        placed = completed(write(held, {"filepath": str(beside)}, scope=places) for held in replaced)
        return placed.bind(lambda _: saved().map_error(partial(Fault.of, Reason.UNWRITABLE, target)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AssetMetadata", "Catalog", "CatalogFile", "publish_assets"]
