"""Online, bundled and local asset acquisition."""

from collections.abc import Callable
from functools import partial
from pathlib import Path
from time import monotonic
from typing import TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch

from rasm.addons.lifecycle.scheduler import Scheduler
from rasm.blend_files.libraries.loading import blocks_loaded, inventory, LoadOptions
from rasm.blend_files.storage.sessions import Pending
from rasm.datablocks.operators import called
from rasm.datablocks.rna.paths import rooted
from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


def loading(method: "rna_enums.AssetImportMethodItems", *, relative: bool) -> LoadOptions:
    """Returns the `BlendDataLibraries.load` flags for an asset import method."""
    linked = method in {"LINK", "PACK"}
    return {"link": linked, "pack": method == "PACK", "relative": linked and relative, "recursive": not linked, "clear_asset_data": not linked, "reuse_local_id": method == "APPEND_REUSE"}


def essential() -> Outcome["rna_enums.AssetImportMethodItems"]:
    """Returns Essentials import method for packing preference."""
    return rooted(bpy.types.Preferences, bpy.context).map(lambda preferences: "APPEND_REUSE" if preferences.experimental.no_data_block_packing else "PACK")


def import_options(asset: bpy.types.AssetRepresentation, /) -> Outcome[LoadOptions]:
    """Resolves preferred import settings and the owning library defaults."""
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
    """Imports a named asset from the bundled libraries."""
    root = Path(bpy.utils.resource_path("LOCAL")) / "datafiles" / "assets"

    def listed(path: Path) -> Outcome[Option[Path]]:
        return inventory(path, kinds=(kind,), assets_only=True).map(lambda record: Some(path).filter(lambda _: name in record.names(kind)))

    found = (
        blends(root)
        .map_error(partial(Fault.of, Reason.UNREADABLE, root))
        .bind(lambda paths: accumulated(map(listed, paths)))
        .bind(lambda listings: option.of_optional(next((path for lookup in listings for path in lookup.to_list()), None)).to_result_with(lambda: Fault.of(Reason.ABSENT, root, member=name)))
    )
    return joined(lambda path, method: asset_loaded(path, kind, name, loading(method, relative=True)), found, essential())


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["acquired", "bundled", "import_options", "imported", "loading"]
