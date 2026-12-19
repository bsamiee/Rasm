"""Blender asset metadata, user and project libraries, imports, and publication."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
from functools import partial
from pathlib import Path
from tempfile import NamedTemporaryFile
from time import monotonic
from typing import Self, TYPE_CHECKING
from uuid import NAMESPACE_URL, uuid5

import bpy
from expression import Error, NOTHING, Ok, Option, option, Result, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason
from rasm.records.stores import committed, folder_made

from ..commands.native import called
from ..data.ids.ownership import tracked
from ..data.ids.references import Handle
from ..data.lifecycle.acquisitions import Tier
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions
from ..data.lifecycle.scheduler import Scheduler
from ..data.rna.descriptors import Descriptor, Value
from ..data.rna.paths import RnaPath, root_in, rooted
from ..data.rna.snapshots import assigned
from ..errors import HostReason
from .catalogs import CATALOG_FILENAME, CatalogEntry, CatalogPath, format_catalogs, parse_catalogs
from .libraries import blocks_loaded, inventory, LoadOptions

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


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
    remote_url: str | None = None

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
            remote_url=library.remote_url if library.use_remote_url else None,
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

    def marked[T: bpy.types.ID](self, identity: Identity, block: T, uid: str, /, *, rollback: ExitStack | None = None, preview: bool = True) -> Outcome[T]:
        """Marks block as an asset, requests a preview if absent, and reconciles metadata."""

        def applied(data: bpy.types.AssetMetaData) -> Outcome[T]:
            key = identity.manifest.id
            text_fields: dict[RnaPath, Value] = {
                (field,): text for field, text in msgspec.structs.asdict(self).items() if field in {"description", "author", "copyright", "license"} and isinstance(text, str)
            }
            values: dict[RnaPath, Value] = {
                **text_fields,
                ("catalog_id",): uid,
                ("use_preferred_import_method",): self.method.is_some(),
                ("preferred_import_method",): self.method.default_value(data.preferred_import_method),
            }
            if rollback is not None and not fresh:
                prior = data.get(key)
                rollback.callback(assigned, data, {path: getattr(data, path[0]) for path in values if isinstance(path[0], str)})
                rollback.callback(self._tagged, data, frozenset(tag.name for tag in data.tags))
                if key in data:
                    rollback.callback(data.__setitem__, key, prior)
                else:
                    rollback.callback(data.pop, key, None)
            data[key] = self.key
            self._tagged(data, self.tags)
            return assigned(data, values).map(lambda _: block)

        fresh = block.asset_data is None
        if fresh:
            if rollback is not None:
                rollback.callback(setattr, block, "use_fake_user", block.use_fake_user)
                rollback.callback(block.asset_clear)
            block.asset_mark()
        if preview and block.preview is None:
            block.asset_generate_preview()
        return option.of_optional(block.asset_data).to_result_with(lambda: Fault.of(Reason.ABSENT, block, member="asset_data")).bind(applied)

    @staticmethod
    def _tagged(data: bpy.types.AssetMetaData, names: frozenset[str], /) -> None:
        tags = tuple(data.tags)
        seq.iter(data.tags.remove)(tag for tag in tags if tag.name not in names)
        for name in sorted(names.difference(tag.name for tag in tags)):
            data.tags.new(name)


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


@dataclass(slots=True, kw_only=True, eq=False)
class Publishing:
    """Preview preparation and one publication attempt in the owning Blender session."""

    identity: Identity
    target: Path
    entries: tuple[tuple[Handle[bpy.types.ID], AssetMark], ...]
    kept: bool
    finished: Callable[[Outcome[Path]], None]
    previewed: bool = False
    settled: bool = False

    def advanced(self) -> Outcome[Option[Self]]:
        """Writes only after preview jobs finish and reports the settled publication."""
        if self.settled:
            return Ok(NOTHING)
        result: Outcome[Path]
        match accumulated(handle.resolve().map(lambda block: (block, mark)) for handle, mark in self.entries):
            case Error() as error:
                result = error
            case Ok(entries):
                if not self.previewed:
                    seq.iter(lambda block: block.asset_generate_preview())(block for block, _ in entries if block.preview is None)
                    self.previewed = True
                if bpy.app.is_job_running("RENDER_PREVIEW"):
                    return Ok(Some(self))
                result = self._written(entries)
        self._finish(result)
        return result.map(lambda _: NOTHING)

    def close(self) -> None:
        """Cancels a queued publication before any metadata or catalog changes."""
        if not self.settled:
            self._finish(Error(Fault.of(HostReason.CANCELLED, self.target)))

    def _finish(self, result: Outcome[Path], /) -> None:
        self.settled = True
        self.finished(result)

    def _written(self, entries: tuple[tuple[bpy.types.ID, AssetMark], ...], /) -> Outcome[Path]:
        catalogs = self.target.with_name(CATALOG_FILENAME)

        def staged(prior: Option[str], existing: tuple[CatalogEntry, ...]) -> Outcome[Path]:
            held = {row.path: row.uuid for row in reversed(existing)}
            added = {path: str(uuid5(NAMESPACE_URL, f"{self.identity.manifest.id}/{path}")) for path in sorted({mark.catalog for _, mark in entries} - held.keys())}
            limit = Descriptor.of(bpy.types.AssetMetaData, ("catalog_simple_name",), bpy.types.StringProperty).prop.length_max
            rows = tuple(
                CatalogEntry(uuid=uid, path=path, simple_name=name if not limit or len(encoded := name.encode()) < limit else f"...{encoded[4 - limit :].decode(errors='ignore')}")
                for path, uid in added.items()
                for name in (path.replace("/", "-"),)
            )
            uids = held | added
            with ExitStack() as rollback:
                marked = accumulated(mark.marked(self.identity, block, uids[mark.catalog], rollback=rollback, preview=False) for block, mark in entries)

                def publish(blocks: tuple[bpy.types.ID, ...]) -> Outcome[Path]:
                    with NamedTemporaryFile(dir=self.target.parent, prefix=f".{self.target.stem}-", suffix=self.target.suffix, delete=False) as temporary:
                        stage = Path(temporary.name)
                    rollback.callback(stage.unlink, missing_ok=True)
                    bpy.data.libraries.write(str(stage), set(blocks), path_remap="RELATIVE_ALL", fake_user=True)

                    def place(_: object) -> Outcome[Path]:
                        try:
                            return Ok(stage.replace(self.target))
                        except OSError as error:
                            refusal = Error(Fault.of(Reason.UNWRITABLE, self.target, error))
                            if not rows:
                                return refusal
                            restored = prior.map(lambda text: committed(catalogs, text.encode())).default_with(
                                lambda: catch(catalogs.unlink, exception=OSError)().map_error(partial(Fault.of, Reason.UNWRITABLE, catalogs)).map(lambda _: catalogs)
                            )
                            return accumulated((refusal, restored)).map(lambda _: self.target)

                    return (committed(catalogs, format_catalogs((*existing, *rows)).encode()) if rows else Ok(catalogs)).bind(place)

                result = marked.bind(publish)
                if self.kept and result.is_ok():
                    rollback.pop_all()
                return result

        try:
            return (
                folder_made(self.target.parent)
                .bind(lambda _: read_text(catalogs).map_error(partial(Fault.of, Reason.UNREADABLE, catalogs)))
                .bind(lambda text: text.map(partial(parse_catalogs, subject=catalogs)).default_value(Ok(())).bind(partial(staged, text)))
            )
        except (OSError, RuntimeError) as error:
            return Error(Fault.of(Reason.UNWRITABLE, self.target, error))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LIBRARIES]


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
        return Ok(Some(path.read_text(encoding="utf-8")))
    except FileNotFoundError:
        return Ok(NOTHING)
    except (OSError, UnicodeError) as error:
        return Error(error)


def published(
    identity: Identity, folder: Path, stem: str, entries: tuple[tuple[bpy.types.ID, AssetMark], ...], *, kept: bool = False, finished: Callable[[Outcome[Path]], None] = lambda _: None
) -> Outcome[Path]:
    """Schedules publication and returns its destination. The completion callback receives the write result."""
    target = folder / f"{stem}.blend"
    work = Publishing(identity=identity, target=target, entries=tuple((Handle.of(block), mark) for block, mark in entries), kept=kept, finished=finished)
    return identity.scheduler.queued(work).map(lambda _: target)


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


def imported[T: bpy.types.ID](asset: bpy.types.AssetRepresentation, kind: type[T]) -> Outcome[T]:
    """Returns a local asset or imports an available external asset by its native import preferences."""
    match asset.local_id, asset.full_library_path:
        case (block, _) if isinstance(block, kind):
            return Ok(block)
        case (None, path) if path:
            location = Path(path)
            if asset.is_online and not location.is_file():
                return Error(Fault.of(Reason.UNMET, asset.full_path, member="downloaded asset"))
            return import_options(asset).bind(lambda load: blocks_loaded(location, kind, (asset.name,), **load)).map(lambda blocks: blocks[0])
        case _:
            return Error(Fault.of(Reason.ABSENT, asset.full_path, member=asset.name))


@dataclass(slots=True, kw_only=True, eq=False)
class Download[T: bpy.types.ID]:
    """Native download continuation holding only the expected cache path and import settings."""

    path: Path
    name: str
    kind: type[T]
    options: LoadOptions
    deadline: float
    finished: Callable[[Outcome[T]], None]
    settled: bool = False

    def advanced(self) -> Outcome[Option[Self]]:
        result: Outcome[T]
        match self.settled, self.path.is_file():
            case True, _:
                return Ok(NOTHING)
            case False, True:
                result = blocks_loaded(self.path, self.kind, (self.name,), **self.options).map(lambda blocks: blocks[0])
            case False, False if monotonic() >= self.deadline:
                result = Error(Fault.of(Reason.UNMET, self.path, member="completed asset download"))
            case _:
                return Ok(Some(self))
        self._finish(result)
        return result.map(lambda _: NOTHING)

    def close(self) -> None:
        if not self.settled:
            self._finish(Error(Fault.of(HostReason.CANCELLED, self.path)))

    def _finish(self, result: Outcome[T], /) -> None:
        self.settled = True
        self.finished(result)


def acquired[T: bpy.types.ID](
    context: bpy.types.Context, scheduler: Scheduler, asset: bpy.types.AssetRepresentation, kind: type[T], finished: Callable[[Outcome[T]], None], /, *, timeout: float = 120.0
) -> Outcome[None]:
    """Imports available assets immediately or uses Blender's downloader before importing on the main thread."""
    path = Path(asset.full_library_path)
    if asset.local_id is not None or not asset.is_online or path.is_file():
        result = imported(asset, kind)
        finished(result)
        return result.map(lambda _: None)
    if bpy.app.background or not asset.full_library_path:
        error = Error(Fault.of(Reason.UNMET, asset.full_path, member="downloaded asset"))
        finished(error)
        return error

    def requested(load: LoadOptions) -> Outcome[Download[T]]:
        return called(bpy.ops.asset.assets_download, {}, override=Some(context.temp_override(selected_assets=[asset]))).map(
            lambda _: Download(path=path, name=asset.name, kind=kind, options=load, deadline=monotonic() + timeout, finished=finished)
        )

    match import_options(asset).bind(requested):
        case Ok(work):
            return scheduler.queued(work)
        case Error() as error:
            finished(error)
            return error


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
    return joined(lambda found, method: blocks_loaded(found, kind, (name,), **loading(method, relative=True)), found, essential()).map(lambda blocks: blocks[0])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AssetLibraryInfo", "AssetMark", "UserLibrary", "acquired", "asset_libraries", "bundled", "imported", "published"]
