"""Importing the assets Blender's asset browser lists."""

from datetime import timedelta
from pathlib import Path
from time import monotonic

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.blend_files.assets.libraries import AssetLibrary, import_block
from rasm.blend_files.jobs import FileJob
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.operators import call_operator
from rasm.records.faults import Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def import_asset[T: bpy.types.ID](asset: bpy.types.AssetRepresentation, kind: type[T], /, *, timeout: timedelta = timedelta(minutes=2)) -> Outcome[FileJob[T]]:
    """Brings an asset into the open file by the import method it prefers, else its library's.

    An asset of the open file is that data-block. An online one is downloaded first, within `timeout`, which takes a window session.

    Returns:
        The job importing it, or a fault for an asset of another type or one no library here lists.
    """
    name, full_path, online, local = asset.name, asset.full_path, asset.is_online, asset.local_id
    path = Path(asset.full_library_path)

    def requested(library: AssetLibrary) -> Outcome[FileJob[T]]:
        job = FileJob(target=path, poll=lambda: import_block(path, kind, name, library).map(Some))
        if not online or path.is_file():
            return Ok(job)
        if bpy.app.background:
            return Error(Fault.of(Reason.UNMET, full_path, member="downloaded asset"))
        deadline = monotonic() + timeout.total_seconds()

        def downloaded() -> Outcome[Option[T]]:
            if path.is_file():
                return job.poll()
            return Error(Fault.of(Reason.UNMET, path, timeout, member="completed asset download")) if monotonic() >= deadline else Ok(NOTHING)

        override = Some(bpy.context.temp_override(selected_assets=[asset]))
        return call_operator(bpy.ops.asset.assets_download, {}, override=override).map(lambda _: FileJob(target=path, poll=downloaded))

    if isinstance(local, kind):
        held = IdReference.of(local)
        return Ok(FileJob(target=path, poll=lambda: held.resolve().map(Some)))
    if local is not None or not asset.full_library_path:
        return Error(Fault.of(Reason.ABSENT, full_path, member=name))
    return _import_settings(asset).bind(requested)


def _import_settings(asset: bpy.types.AssetRepresentation, /) -> Outcome[AssetLibrary]:
    def owning(library: bpy.types.AssetLibrary) -> Outcome[AssetLibrary]:
        match library.type, library.user_library:
            case (("ESSENTIALS" | "ONLINE_ESSENTIALS"), _):
                return AssetLibrary.essentials()
            case _, (bpy.types.PreferencesAssetLibrary() | bpy.types.ProjectAssetLibrary()) as row:
                return Ok(AssetLibrary.of(row))
            case _:
                return Error(Fault.of(Reason.ABSENT, asset.full_path, member="user_library"))

    preferred = option.of_optional(asset.metadata).filter(lambda data: data.use_preferred_import_method).map(lambda data: data.preferred_import_method).to_optional()
    library = option.of_optional(asset.owner_asset_library).to_result_with(lambda: Fault.of(Reason.ABSENT, asset.full_path, member="owner_asset_library")).bind(owning)
    return library.map(lambda held: held if preferred is None else msgspec.structs.replace(held, import_method=preferred))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["import_asset"]
