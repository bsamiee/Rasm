"""Blender asset metadata, user and project libraries, imports, and publication."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import partial
from pathlib import Path
from tempfile import NamedTemporaryFile
from time import monotonic
from typing import TYPE_CHECKING
from uuid import NAMESPACE_URL, uuid5

import bpy
from expression import Error, NOTHING, Ok, Option, option, Result, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason
from rasm.records.stores import committed, folder_made

from ..commands.native import called
from ..data.ids.ownership import retained, tracked
from ..data.ids.references import Handle
from ..data.lifecycle.acquisitions import Tier
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions
from ..data.lifecycle.scheduler import Scheduler
from ..data.rna.descriptors import Descriptor, Value
from ..data.rna.paths import root_in, rooted
from ..data.rna.snapshots import assigned
from ..errors import HostReason
from .catalogs import CATALOG_FILENAME, CatalogEntry, CatalogPath, format_catalogs, parse_catalogs
from .libraries import blocks_loaded, inventory, LoadOptions
from .sessions import edited, Pending

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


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

    def marked[T: bpy.types.ID](self, identity: Identity, block: T, uid: str, /, *, rollback: ExitStack | None = None, preview: bool = True) -> Outcome[T]:
        """Marks block as an asset, requests a preview if absent, and reconciles metadata."""
        with ExitStack() as changes:
            key = identity.manifest.id
            fresh = block.asset_data is None

            def applied(data: bpy.types.AssetMetaData) -> Outcome[T]:
                def add_tag(name: str) -> None:
                    data.tags.new(name)

                values: dict[str, Value] = {
                    **{name: value for name, value in (("description", self.description), ("author", self.author), ("copyright", self.copyright), ("license", self.license)) if value is not None},
                    "catalog_id": uid,
                    "use_preferred_import_method": self.method.is_some(),
                    **self.method.map(lambda method: {"preferred_import_method": method}).default_value({}),
                }
                if not fresh:
                    tags = tuple(tag.name for tag in data.tags)
                    active = data.active_tag

                    def restore_tags() -> None:
                        seq.iter(data.tags.remove)(tuple(data.tags))
                        seq.iter(add_tag)(tags)
                        data.active_tag = active

                    changes.callback(restore_tags)
                    if key in data:
                        changes.callback(data.__setitem__, key, data[key])
                    else:
                        changes.callback(data.pop, key, None)
                data[key] = self.key
                tags_held = tuple(data.tags)
                seq.iter(data.tags.remove)(tag for tag in tags_held if tag.name not in self.tags)
                seq.iter(add_tag)(sorted(self.tags.difference(tag.name for tag in tags_held)))
                return edited(changes, data, values).map(lambda _: block)

            try:
                if fresh:
                    changes.callback(setattr, block, "use_fake_user", block.use_fake_user)
                    block.asset_mark()
                    changes.callback(block.asset_clear)
                result = option.of_optional(block.asset_data).to_result_with(lambda: Fault.of(Reason.ABSENT, block, member="asset_data")).bind(applied)
                if result.is_ok() and preview and block.preview is None:
                    block.asset_generate_preview()
                return retained(result, changes, option.of_optional(rollback))
            except (ReferenceError, RuntimeError, TypeError) as error:
                return Error(Fault.of(HostReason.REFUSED, block, error))


class UserLibrary(msgspec.Struct, frozen=True, kw_only=True):
    """Scoped local preferences asset library over an extension's asset folder."""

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
        with ExitStack() as lifetime:

            def held(folder: Path, preferences: bpy.types.Preferences) -> Outcome[None]:
                rows = preferences.filepaths.asset_libraries

                def configured(row: bpy.types.UserAssetLibrary) -> Outcome[None]:
                    return tracked(lifetime, rows.remove, Ok(row)).bind(lambda item: assigned(item, {("enabled",): self.enabled, ("import_method",): self.method.default_value(item.import_method)}))

                return (
                    Ok(None)
                    if any(isinstance(row, bpy.types.PreferencesAssetLibrary) and not row.use_remote_url and Path(row.path) == folder for row in rows)
                    else catch(rows.new, exception=RuntimeError)(name=self.title, directory=str(folder))
                    .map_error(partial(Fault.of, HostReason.REFUSED, rows))
                    .bind(lambda row: option.of_optional(row).to_result_with(lambda: Fault.of(Reason.ABSENT, rows, member=self.title)))
                    .bind(configured)
                )

            yield joined(held, folder_made(self.located(identity)), rooted(bpy.types.Preferences, bpy.context))


# --- [OPERATIONS] -----------------------------------------------------------------------


def asset_libraries(context: bpy.types.Context | None = None, /, *, data: bpy.types.BlendData | None = None) -> tuple[bpy.types.PreferencesAssetLibrary | bpy.types.ProjectAssetLibrary, ...]:
    """Returns native user and project rows, borrowed until the owning preferences or project changes."""
    project = (bpy.data if data is None else data).project
    return (
        *(
            row
            for preferences in root_in(bpy.types.Preferences, bpy.context if context is None else context).to_list()
            for row in preferences.filepaths.asset_libraries
            if isinstance(row, bpy.types.PreferencesAssetLibrary)
        ),
        *(project.asset_libraries if project is not None else ()),
    )


# --- [PUBLICATION]


def read_text(path: Path, /) -> Result[Option[str], OSError | UnicodeError]:
    """Reads UTF-8 file text, returning `Ok(NOTHING)` when the file does not yet exist."""
    try:
        return Ok(Some(path.read_text(encoding="utf-8", newline="")))
    except FileNotFoundError:
        return Ok(NOTHING)
    except (OSError, UnicodeError) as error:
        return Error(error)


def published(
    identity: Identity, folder: Path, stem: str, entries: tuple[tuple[bpy.types.ID, AssetMark], ...], *, kept: bool = False, finished: Callable[[Outcome[Path]], None] = lambda _: None
) -> Outcome[Path]:
    """Schedules publication and returns its destination. The callback receives the write result."""
    target = folder / f"{stem}.blend"
    handles = tuple((Handle.of(block), mark) for block, mark in entries)
    previewed = False

    def ready(assets: tuple[tuple[bpy.types.ID, AssetMark], ...]) -> Outcome[Option[Path]]:
        nonlocal previewed
        if not previewed:
            seq.iter(lambda block: block.asset_generate_preview())(block for block, _ in assets if block.preview is None)
            previewed = True
        return Ok(NOTHING) if bpy.app.is_job_running("RENDER_PREVIEW") else written(identity, target, assets, kept=kept).map(Some)

    def poll() -> Outcome[Option[Path]]:
        return accumulated(handle.resolve().map(lambda block: (block, mark)) for handle, mark in handles).bind(ready)

    return identity.scheduler.queued(Pending(target=target, poll=poll, finished=finished)).map(lambda _: target)


def written(identity: Identity, target: Path, entries: tuple[tuple[bpy.types.ID, AssetMark], ...], /, *, kept: bool) -> Outcome[Path]:
    catalog = target.with_name(CATALOG_FILENAME)

    def published_to(prior: Option[str], existing: tuple[CatalogEntry, ...]) -> Outcome[Path]:
        held = {row.path: row.uuid for row in reversed(existing)}
        added = {path: str(uuid5(NAMESPACE_URL, f"{identity.manifest.id}/{path}")) for path in sorted({mark.catalog for _, mark in entries} - held.keys())}
        limit = Descriptor.of(bpy.types.AssetMetaData, ("catalog_simple_name",), bpy.types.StringProperty).prop.length_max
        rows = tuple(
            CatalogEntry(uuid=uid, path=path, simple_name=name if not limit or len(encoded := name.encode()) < limit else f"...{encoded[4 - limit :].decode(errors='ignore')}")
            for path, uid in added.items()
            for name in (path.replace("/", "-"),)
        )
        uids = held | added
        with ExitStack() as marks:

            def write(blocks: tuple[bpy.types.ID, ...]) -> Outcome[Path]:
                with NamedTemporaryFile(dir=target.parent, prefix=f".{target.stem}-", suffix=target.suffix, delete=False) as temporary:
                    stage = Path(temporary.name)
                try:
                    bpy.data.libraries.write(str(stage), set(blocks), path_remap="RELATIVE_ALL", fake_user=True)
                    catalog_write = committed(catalog, format_catalogs((*existing, *rows)).encode()) if rows else Ok(catalog)
                    return catalog_write.bind(lambda _: placed(stage, target, catalog, prior) if rows else moved(stage, target))
                finally:
                    stage.unlink(missing_ok=True)

            result = accumulated(mark.marked(identity, block, uids[mark.catalog], rollback=marks, preview=False) for block, mark in entries).bind(write)
            return retained(result, marks) if kept else result

    try:
        return (
            folder_made(target.parent)
            .bind(lambda _: read_text(catalog).map_error(partial(Fault.of, Reason.UNREADABLE, catalog)))
            .bind(lambda prior: prior.map(partial(parse_catalogs, subject=catalog)).default_value(Ok(())).bind(partial(published_to, prior)))
        )
    except (OSError, RuntimeError) as error:
        return Error(Fault.of(Reason.UNWRITABLE, target, error))


def moved(stage: Path, target: Path, /) -> Outcome[Path]:
    return catch(stage.replace, exception=OSError)(target).map_error(partial(Fault.of, Reason.UNWRITABLE, target))


def placed(stage: Path, target: Path, catalog: Path, prior: Option[str], /) -> Outcome[Path]:
    match moved(stage, target):
        case Ok() as success:
            return success
        case Error() as error:
            undo = prior.map(lambda text: committed(catalog, text.encode())).default_with(
                lambda: catch(catalog.unlink, exception=OSError)(missing_ok=True).map_error(partial(Fault.of, Reason.UNWRITABLE, catalog)).map(lambda _: catalog)
            )
            return accumulated((error, undo)).map(lambda _: target)


# --- [IMPORTS]


def loading(method: "rna_enums.AssetImportMethodItems", *, relative: bool) -> LoadOptions:
    """Returns the `BlendDataLibraries.load` flags for an asset import method."""
    linked = method in {"LINK", "PACK"}
    return {"link": linked, "pack": method == "PACK", "relative": linked and relative, "recursive": not linked, "clear_asset_data": not linked, "reuse_local_id": method == "APPEND_REUSE"}


def essential() -> Outcome["rna_enums.AssetImportMethodItems"]:
    """Returns Essentials import method for packing preference."""
    return rooted(bpy.types.Preferences, bpy.context).map(lambda preferences: "APPEND_REUSE" if preferences.experimental.no_data_block_packing else "PACK")


def import_options(asset: bpy.types.AssetRepresentation, /) -> Outcome[LoadOptions]:
    preferred = option.of_optional(asset.metadata).filter(lambda data: data.use_preferred_import_method).map(lambda data: data.preferred_import_method)

    def keywords(library: bpy.types.AssetLibrary) -> Outcome[LoadOptions]:
        match library.type:
            case "ESSENTIALS" | "ONLINE_ESSENTIALS":
                return preferred.map(Ok).default_with(essential).map(lambda method: loading(method, relative=True))
            case _:
                return (
                    option
                    .of_optional(library.user_library)
                    .map(lambda row: loading(preferred.default_value(row.import_method), relative=row.use_relative_path))
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, asset.full_path, member="user_library"))
                )

    return option.of_optional(asset.owner_asset_library).to_result_with(lambda: Fault.of(Reason.ABSENT, asset.full_path, member="owner_asset_library")).bind(keywords)


def asset_loaded[T: bpy.types.ID](path: Path, kind: type[T], name: str, settings: LoadOptions, /) -> Outcome[T]:
    return blocks_loaded(path, kind, (name,), **settings).map(lambda blocks: blocks[0])


def imported[T: bpy.types.ID](asset: bpy.types.AssetRepresentation, kind: type[T]) -> Outcome[T]:
    """Returns a local asset or imports an available external asset by its native import preferences."""
    match asset.local_id, asset.full_library_path:
        case (block, _) if isinstance(block, kind):
            return Ok(block)
        case (None, path) if path:
            location = Path(path)
            if not asset.is_online or location.is_file():
                return import_options(asset).bind(lambda load: asset_loaded(location, kind, asset.name, load))
            return Error(Fault.of(Reason.UNMET, asset.full_path, member="downloaded asset"))
        case _:
            return Error(Fault.of(Reason.ABSENT, asset.full_path, member=asset.name))


def acquired[T: bpy.types.ID](
    context: bpy.types.Context, scheduler: Scheduler, asset: bpy.types.AssetRepresentation, kind: type[T], finished: Callable[[Outcome[T]], None], /, *, timeout: float = 120.0
) -> Outcome[None]:
    """Imports a ready asset or waits for Blender to download its dependency files and blend."""
    path = Path(asset.full_library_path)
    name = asset.name

    def requested(load: LoadOptions) -> Outcome[Pending[T]]:
        deadline = monotonic() + timeout

        def poll() -> Outcome[Option[T]]:
            match path.is_file(), monotonic() >= deadline:
                case True, _:
                    return asset_loaded(path, kind, name, load).map(Some)
                case False, True:
                    return Error(Fault.of(Reason.UNMET, path, member="completed asset download"))
                case _:
                    return Ok(NOTHING)

        return called(bpy.ops.asset.assets_download, {}, override=Some(context.temp_override(selected_assets=[asset]))).map(lambda _: Pending(target=path, poll=poll, finished=finished))

    if asset.local_id is None and asset.is_online and asset.full_library_path and not path.is_file() and not bpy.app.background:
        match import_options(asset).bind(requested):
            case Ok(work):
                return scheduler.queued(work)
            case Error() as error:
                finished(error)
                return error

    result = imported(asset, kind)
    finished(result)
    return result.map(lambda _: None)


@catch(exception=OSError)
def blends(root: Path) -> tuple[Path, ...]:
    """Lists every `.blend` file under `root` in path order."""
    return tuple(sorted(root.rglob("*.blend")))


def bundled[T: bpy.types.ID](kind: type[T], name: str) -> Outcome[T]:
    """Imports named asset from Blender's bundled asset libraries located via `bpy.utils.resource_path('LOCAL')`."""
    root = Path(bpy.utils.resource_path("LOCAL")) / "datafiles" / "assets"

    def listed(path: Path) -> Outcome[Option[Path]]:
        return inventory(path, assets_only=True).map(lambda record: Some(path).filter(lambda _: name in record.names(kind)))

    found = (
        blends(root)
        .map_error(partial(Fault.of, Reason.UNREADABLE, root))
        .bind(lambda paths: accumulated(map(listed, paths)))
        .bind(lambda listings: option.of_optional(next((path for lookup in listings for path in lookup.to_list()), None)).to_result_with(lambda: Fault.of(Reason.ABSENT, root, member=name)))
    )
    return joined(lambda path, method: asset_loaded(path, kind, name, loading(method, relative=True)), found, essential())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AssetMark", "UserLibrary", "acquired", "asset_libraries", "bundled", "imported", "published"]
