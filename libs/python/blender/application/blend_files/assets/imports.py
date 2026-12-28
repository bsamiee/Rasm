"""Online, bundled and local asset acquisition."""

from collections.abc import Callable
from functools import partial
from itertools import compress
from pathlib import Path
from time import monotonic
from typing import TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
from rasm.blend_files.libraries.loading import blocks_loaded, inventory, LoadOptions
from rasm.blend_files.storage.sessions import Pending

from rasm.addons.lifecycle.scheduler import Scheduler
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import context_member
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [OPERATIONS] -----------------------------------------------------------------------


def loading(method: "rna_enums.AssetImportMethodItems", *, relative: bool) -> LoadOptions:
    """Returns the `BlendDataLibraries.load` flags for an asset import method."""
    linked = method in {"LINK", "PACK"}
    return {"link": linked, "pack": method == "PACK", "relative": linked and relative, "recursive": not linked, "clear_asset_data": not linked, "reuse_local_id": method == "APPEND_REUSE"}


def essential() -> Outcome["rna_enums.AssetImportMethodItems"]:
    """Returns Essentials import method for packing preference."""
    return context_member(bpy.context, bpy.types.Preferences).map(lambda preferences: "APPEND_REUSE" if preferences.experimental.no_data_block_packing else "PACK")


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

        return call_operator(bpy.ops.asset.assets_download, {}, override=Some(context.temp_override(selected_assets=[asset]))).map(lambda _: Pending(target=path, poll=poll, finished=finished))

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


def bundled[T: bpy.types.ID](kind: type[T], name: str, /, *, root: Path | None = None) -> Outcome[T]:
    """Imports the first matching asset from Blender's bundled library or a supplied root."""
    root = Path(bpy.utils.resource_path("LOCAL")) / "datafiles" / "assets" if root is None else root

    def first(paths: list[Path]) -> Outcome[Path]:
        return accumulated(inventory(path, kinds=(kind,), assets_only=True).map(lambda record: name in record.names(kind)) for path in paths).bind(
            lambda matches: option.of_optional(next(compress(paths, matches), None)).to_result_with(lambda: Fault.of(Reason.ABSENT, root, member=name))
        )

    found = catch(lambda: sorted(root.rglob("*.blend")), exception=OSError)().map_error(partial(Fault.of, Reason.UNREADABLE, root)).bind(first)
    return combined(found, essential()).bind(lambda path, method: asset_loaded(path, kind, name, loading(method, relative=True)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["acquired", "bundled", "import_options", "imported", "loading"]
