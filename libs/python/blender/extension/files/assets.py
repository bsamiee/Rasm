"""Asset metadata, pure-stdlib catalog file codec, Blender 5.4 user and project asset libraries, imports, and publication."""

from collections.abc import Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, Self, TYPE_CHECKING
from uuid import NAMESPACE_URL, UUID, uuid5

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Result, Some, try_downcast
from expression.collections import Block, seq
from expression.extra.result import catch
import msgspec

from rasm.records import accumulated, committed, Fault, joined, Outcome, Reason

from ..data.ids.ownership import tracked
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions, Tier
from ..data.rna.descriptors import Descriptor, Value
from ..data.rna.paths import RnaPath, root_in, rooted
from ..data.rna.snapshots import assigned
from ..errors import HostReason
from .libraries import blocks_loaded, library_listing, LoadOptions, sourced
from .sessions import folder_made

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type CatalogPath = Annotated[str, msgspec.Meta(pattern=r"\A(?!(?:.*/)?\.(?:/|\Z))[^:/\\\s]+(?:[ /][^:/\\\s]+)*\Z")]

# --- [CONSTANTS] ------------------------------------------------------------------------

CATALOG_VERSION: Final = "VERSION 1"
ESSENTIALS: Final = frozenset({"ESSENTIALS", "ONLINE_ESSENTIALS"})
LOADS: Final[Mapping[str, LoadOptions]] = MappingProxyType({
    "LINK": {"link": True},
    "PACK": {"link": True, "pack": True},
    "APPEND": {"link": False, "relative": False, "recursive": True, "clear_asset_data": True},
    "APPEND_REUSE": {"link": False, "relative": False, "recursive": True, "clear_asset_data": True, "reuse_local_id": True},
})

# --- [MODELS] ---------------------------------------------------------------------------


class CatalogEntry(msgspec.Struct, frozen=True, kw_only=True):
    """Single row of a Blender `blender_assets.cats.txt` catalog definition file."""

    uuid: str
    path: str
    simple_name: str


class AssetLibraryInfo(msgspec.Struct, frozen=True, kw_only=True):
    """Snapshot of a Blender 5.4 `UserAssetLibrary` row from preferences or the active `bpy.data.project`."""

    name: str
    path: Path
    enabled: bool
    available: bool
    extension_id: str
    import_method: "rna_enums.AssetImportMethodItems"
    use_relative_path: bool
    is_project_defined: bool
    uuid: str

    @classmethod
    def of(cls, library: bpy.types.PreferencesAssetLibrary | bpy.types.ProjectAssetLibrary, /) -> Self:
        """Copies all Blender 5.4 `UserAssetLibrary` metadata fields from a live library row."""
        return cls(
            name=library.name,
            path=Path(library.path),
            enabled=bool(library.enabled),
            available=bool(library.is_available()),
            extension_id=library.extension_id,
            import_method=library.import_method,
            use_relative_path=bool(library.use_relative_path),
            is_project_defined=bool(library.is_project_defined),
            uuid=library.uuid,
        )


class AssetMark(msgspec.Struct, frozen=True, kw_only=True):
    """Asset metadata under extension key, omitted text fields leaving existing host metadata in place."""

    key: Key
    catalog: CatalogPath
    description: str | None = None
    author: str | None = None
    copyright: str | None = None
    license: str | None = None
    tags: frozenset[str] = frozenset()
    method: Option["rna_enums.AssetImportMethodItems"] = NOTHING

    def __post_init__(self) -> None:
        """Validates catalog path syntax on direct construction."""
        msgspec.convert(self.catalog, CatalogPath)

    @staticmethod
    def key_of(identity: Identity, asset: bpy.types.AssetRepresentation) -> Option[Key]:
        """Returns the mark key stored on an asset by this extension, `Nothing` if unmarked."""
        return option.of_optional(asset.metadata).bind(lambda data: option.of_optional(try_downcast(str, data.get(identity.manifest.id))))

    def marked[T: bpy.types.ID](self, identity: Identity, block: T, uid: str) -> Outcome[T]:
        """Marks block as an asset, requests a preview if absent, and reconciles metadata."""

        def applied(data: bpy.types.AssetMetaData) -> Outcome[T]:
            existing_tags = tuple((tag.name, tag) for tag in data.tags)
            seq.iter(data.tags.remove)(tag for name, tag in existing_tags if name not in self.tags)

            def added(name: str) -> None:
                data.tags.new(name)

            seq.iter(added)(sorted(self.tags.difference(name for name, _ in existing_tags)))
            data[identity.manifest.id] = self.key
            text_fields: dict[RnaPath, Value] = {
                (field,): text for field, text in (("description", self.description), ("author", self.author), ("copyright", self.copyright), ("license", self.license)) if text is not None
            }
            return assigned(
                data,
                {**text_fields, ("catalog_id",): uid, ("use_preferred_import_method",): self.method.is_some(), ("preferred_import_method",): self.method.default_value(data.preferred_import_method)},
            ).map(lambda _: block)

        block.asset_mark()
        if block.preview is None:
            block.asset_generate_preview()
        return option.of_optional(block.asset_data).map(applied).default_with(lambda: Error(Fault.of(Reason.ABSENT, block, member="asset_data")))


class UserLibrary(msgspec.Struct, frozen=True, kw_only=True):
    """Preferences asset library row over an extension asset folder, stamping `extension_id` and `enabled`."""

    title: str
    folder: Key
    method: Option["rna_enums.AssetImportMethodItems"] = NOTHING
    enabled: bool = True

    def located(self, identity: Identity) -> Path:
        """Returns library folder under extension user folder."""
        return identity.folder / "assets" / self.folder

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Returns resource acquisition holding the library row."""
        return ((Tier.RESOURCES, self.acquired(identity)),)

    @contextmanager
    def acquired(self, identity: Identity) -> Generator[Outcome[None]]:
        """Holds the extension's asset library row in preferences until release."""
        extension_id = ".".join(identity.package.split(".")[-2:])
        with ExitStack() as lifetime:

            def held(folder: Path, rows: bpy.types.AssetLibraryCollection) -> Outcome[bpy.types.PreferencesAssetLibrary]:
                found: Outcome[bpy.types.PreferencesAssetLibrary] = (
                    Block
                    .of_seq(rows)
                    .choose(lambda row: option.of_optional(try_downcast(bpy.types.PreferencesAssetLibrary, row)))
                    .filter(lambda row: Path(row.path) == folder)
                    .try_head()
                    .map(Ok)
                    .default_with(lambda: catch(rows.new, exception=RuntimeError)(name=self.title, directory=str(folder)).map_error(partial(Fault.of, HostReason.REFUSED, rows)))
                    .bind(lambda row: option.of_optional(try_downcast(bpy.types.PreferencesAssetLibrary, row)).to_result_with(lambda: Fault.of(Reason.ABSENT, rows, member=self.title)))
                )
                return tracked(lifetime, rows.remove, found)

            yield (
                joined(
                    lambda folder, preferences: held(folder, preferences.filepaths.asset_libraries).map(lambda row: (folder, row)),
                    folder_made(self.located(identity)),
                    rooted(bpy.types.Preferences, bpy.context),
                ).bind(
                    lambda pair: assigned(
                        pair[1],
                        {
                            ("name",): self.title,
                            ("path",): str(pair[0]),
                            ("enabled",): self.enabled,
                            ("extension_id",): extension_id,
                            ("import_method",): self.method.default_value(pair[1].import_method),
                        },
                    )
                )
            )


class Publishing(msgspec.Struct, frozen=True, kw_only=True):
    """Scheduled asset library write waiting on `RENDER_PREVIEW` with GUI backoff and background deadlock protection."""

    target: Path
    blocks: frozenset[bpy.types.ID]
    fresh: tuple[bpy.types.ID, ...]

    def advanced(self) -> Outcome[Option[Self]]:
        """Defers in GUI mode while `RENDER_PREVIEW` runs, fails fast with `HostReason.LOCKED` in background mode, else writes the blend library."""
        if bpy.app.is_job_running("RENDER_PREVIEW"):
            if bpy.app.background:
                return Error(Fault.of(HostReason.LOCKED, self.target, "RENDER_PREVIEW job blocked in background mode"))
            return Ok(Some(self))
        with ExitStack() as clearing:

            def clear_after_write(block: bpy.types.ID) -> None:
                clearing.callback(block.asset_clear)

            seq.iter(clear_after_write)(self.fresh)
            return (
                folder_made(self.target.parent)
                .bind(
                    lambda _: catch(bpy.data.libraries.write, exception=OSError)(str(self.target), set(self.blocks), path_remap="RELATIVE_ALL", fake_user=True).map_error(
                        partial(Fault.of, Reason.UNWRITABLE, self.target)
                    )
                )
                .map(lambda _: NOTHING)
            )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CATALOGS]


def parse_catalogs(text: str, /, *, subject: object = "blender_assets.cats.txt") -> Outcome[tuple[CatalogEntry, ...]]:
    """Parses Blender `VERSION 1` `blender_assets.cats.txt` text using pure stdlib rules, accumulating line faults."""
    lines = tuple(stripped for raw in text.splitlines() if (stripped := raw.strip()) and not stripped.startswith("#"))

    def parse_line(line: str) -> Outcome[CatalogEntry]:
        match line.split(":", 2):
            case [raw_uuid, raw_path, *rest]:
                normalized_path = raw_path.strip().strip("/")
                simple = rest[0].strip() if rest else normalized_path.replace("/", "-")
                if not normalized_path:
                    return Error(Fault.of(Reason.UNREADABLE, subject, f"empty catalog path in {line!r}"))
                return (
                    catch(UUID, exception=ValueError)(raw_uuid.strip())
                    .map_error(partial(Fault.of, Reason.UNREADABLE, subject))
                    .map(lambda uid: CatalogEntry(uuid=str(uid), path=normalized_path, simple_name=simple))
                )
            case _:
                return Error(Fault.of(Reason.UNREADABLE, subject, f"malformed catalog line {line!r}"))

    match lines:
        case ():
            return Ok(())
        case (header, *rest) if header == CATALOG_VERSION:
            return accumulated(map(parse_line, rest))
        case (header, *_) if header.startswith("VERSION "):
            return Error(Fault.of(Reason.UNREADABLE, subject, f"unsupported catalog header {header!r}"))
        case _:
            return Error(Fault.of(Reason.UNREADABLE, subject, "missing VERSION 1 header"))


def format_catalogs(entries: Iterable[CatalogEntry], /) -> str:
    """Formats catalog entries as a Blender `VERSION 1` `blender_assets.cats.txt` document."""
    rows = "\n".join(f"{entry.uuid}:{entry.path}:{entry.simple_name}" for entry in entries)
    return f"# Blender Asset Catalog Definition File\n\n{CATALOG_VERSION}\n\n{rows}\n" if rows else f"# Blender Asset Catalog Definition File\n\n{CATALOG_VERSION}\n"


# --- [LIBRARIES]


def asset_libraries() -> tuple[AssetLibraryInfo, ...]:
    """Returns Blender 5.4 asset libraries from both user preferences and the active `bpy.data.project`."""
    preference_rows = tuple(
        AssetLibraryInfo.of(row)
        for preferences in root_in(bpy.types.Preferences, bpy.context).to_list()
        for row in preferences.filepaths.asset_libraries
        if isinstance(row, bpy.types.PreferencesAssetLibrary)
    )
    project_rows = tuple(AssetLibraryInfo.of(row) for project in option.of_optional(bpy.data.project).to_list() for row in project.asset_libraries if isinstance(row, bpy.types.ProjectAssetLibrary))
    return (*preference_rows, *project_rows)


# --- [PUBLICATION]


def read_text(path: Path, /) -> Result[Option[str], OSError | UnicodeError]:
    """Reads UTF-8 file text, returning `Ok(NOTHING)` when the file does not yet exist."""
    try:
        return Ok(Some(path.read_text(encoding="utf-8")))
    except FileNotFoundError:
        return Ok(NOTHING)
    except (OSError, UnicodeError) as error:
        return Error(error)


def write_text(path: Path, content: str, /) -> Result[Path, OSError]:
    """Writes UTF-8 file text cleanly."""
    try:
        path.write_text(content, encoding="utf-8")
    except OSError as error:
        return Error(error)
    return Ok(path)


def published(identity: Identity, folder: Path, stem: str, entries: tuple[tuple[bpy.types.ID, AssetMark], ...], *, kept: bool = False) -> Outcome[Path]:
    """Marks blocks, merges new catalog definitions into `blender_assets.cats.txt`, and schedules library write."""
    target, catalogs = folder / f"{stem}.blend", folder / "blender_assets.cats.txt"
    fresh = () if kept else tuple(block for block, _ in entries if block.asset_data is None)
    limit = Descriptor.of(bpy.types.AssetMetaData, ("catalog_simple_name",), bpy.types.StringProperty).prop.length_max

    def catalogued(existing_rows: tuple[CatalogEntry, ...]) -> Outcome[Mapping[str, str]]:
        held = {row.path: row.uuid for row in reversed(existing_rows)}
        added = {path: str(uuid5(NAMESPACE_URL, f"{identity.manifest.id}/{path}")) for path in sorted({mark.catalog for _, mark in entries} - held.keys())}
        if not added:
            return Ok(held)
        simple = {
            path: name if not limit or len(encoded := name.encode("utf-8")) < limit - 1 else f"...{encoded[4 - limit :].decode(errors='ignore')}"
            for path in added
            for name in (path.replace("/", "-"),)
        }
        merged = (*existing_rows, *(CatalogEntry(uuid=uid, path=path, simple_name=simple[path]) for path, uid in added.items()))
        rendered_text = format_catalogs(merged)

        def staged(stage: Path) -> Outcome[object]:
            return write_text(stage, rendered_text).map_error(partial(Fault.of, Reason.UNWRITABLE, catalogs)).bind(lambda _: parse_catalogs(rendered_text, subject=catalogs))

        return committed(catalogs, staged).map(lambda _: held | added)

    def marked(uids: Mapping[str, str]) -> Outcome[Path]:
        return (
            accumulated(mark.marked(identity, block, uids[mark.catalog]) for block, mark in entries)
            .bind(lambda blocks: identity.scheduler.queued(Publishing(target=target, blocks=frozenset(blocks), fresh=fresh)))
            .map(lambda _: target)
        )

    existing_catalogs = (
        folder_made(folder)
        .bind(lambda _: read_text(catalogs).map_error(partial(Fault.of, Reason.UNREADABLE, catalogs)))
        .bind(lambda text: text.map(partial(parse_catalogs, subject=catalogs)).default_value(Ok(())))
    )
    return existing_catalogs.bind(catalogued).bind(marked)


# --- [IMPORTS]


def loading(method: "rna_enums.AssetImportMethodItems", *, relative: bool) -> LoadOptions:
    """Returns the `BlendDataLibraries.load` flags for an asset import method."""
    options: LoadOptions = {"relative": relative, **LOADS[method]}
    return options


def essential() -> Outcome["rna_enums.AssetImportMethodItems"]:
    """Returns Essentials import method for packing preference."""
    return rooted(bpy.types.Preferences, bpy.context).map(lambda preferences: "APPEND_REUSE" if preferences.experimental.no_data_block_packing else "PACK")


def imported[T: bpy.types.ID](asset: bpy.types.AssetRepresentation, kind: type[T]) -> Outcome[T]:
    """Returns local asset data, else imports it by the preferred or owning library's import method."""
    preferred = option.of_optional(asset.metadata).filter(lambda data: data.use_preferred_import_method).map(lambda data: data.preferred_import_method)

    def keywords(library: bpy.types.AssetLibrary) -> Outcome[LoadOptions]:
        match library.type:
            case lib_kind if lib_kind in ESSENTIALS:
                return preferred.map(Ok).default_with(essential).map(lambda method: loading(method, relative=True))
            case _:
                return (
                    option
                    .of_optional(library.user_library)
                    .map(lambda row: loading(preferred.default_value(row.import_method), relative=row.use_relative_path))
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, asset.full_path, member="user_library"))
                )

    match option.of_optional(asset.local_id):
        case Some(block):
            return Ok(block) if isinstance(block, kind) else Error(Fault.of(Reason.ABSENT, asset.full_path, member=asset.name))
        case Nothing():
            return (
                option
                .of_optional(asset.owner_asset_library)
                .to_result_with(lambda: Fault.of(Reason.ABSENT, asset.full_path, member="owner_asset_library"))
                .bind(keywords)
                .bind(lambda load: blocks_loaded(Path(asset.full_library_path), kind, (asset.name,), **load))
                .map(lambda blocks: blocks[0])
            )


@catch(exception=OSError)
def blends(root: Path) -> tuple[Path, ...]:
    """Lists every `.blend` file under `root` in path order."""
    return tuple(sorted(root.rglob("*.blend")))


def bundled[T: bpy.types.ID](kind: type[T], name: str) -> Outcome[T]:
    """Imports named asset from Blender's bundled asset libraries located via `bpy.utils.resource_path('LOCAL')`."""
    root = Path(bpy.utils.resource_path("LOCAL")) / "datafiles" / "assets"
    found = (
        blends(root)
        .map_error(partial(Fault.of, Reason.UNREADABLE, root))
        .bind(
            lambda paths: accumulated(
                sourced(bpy.data, path, lambda source: (library_listing(source, kind, path), {}), assets_only=True).bind(lambda answer: answer[0]).map(lambda listing: listing[1]) for path in paths
            ).bind(
                lambda listings: (
                    Block.of_seq(zip(paths, listings)).filter(lambda pair: name in pair[1]).map(lambda pair: pair[0]).try_head().to_result_with(lambda: Fault.of(Reason.ABSENT, root, member=name))
                )
            )
        )
    )
    return joined(lambda found, method: blocks_loaded(found, kind, (name,), **loading(method, relative=True)), found, essential()).map(lambda blocks: blocks[0])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AssetLibraryInfo", "AssetMark", "CatalogEntry", "UserLibrary", "asset_libraries", "bundled", "format_catalogs", "imported", "parse_catalogs", "published"]
