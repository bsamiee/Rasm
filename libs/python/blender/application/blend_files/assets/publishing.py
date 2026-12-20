"""Publishing asset files with their previews and catalog entries."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
from pathlib import Path
from tempfile import NamedTemporaryFile
from uuid import UUID

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch

from rasm.addons.lifecycle.identity import Identity
from rasm.blend_files.assets.catalogs import CATALOG_FILENAME, CatalogEntry, format_catalogs, indexed_catalogs, read_catalogs
from rasm.blend_files.assets.libraries import library_root
from rasm.blend_files.assets.metadata import AssetMark
from rasm.blend_files.storage.sessions import Pending
from rasm.datablocks.ids.blocks import retained
from rasm.datablocks.ids.references import Handle
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.stores import committed, folder_made, removed


def published(
    identity: Identity,
    folder: Path | bpy.types.UserAssetLibrary,
    stem: str,
    entries: tuple[tuple[bpy.types.ID, AssetMark], ...],
    *,
    catalog_id: UUID | None = None,
    kept: bool = False,
    finished: Callable[[Outcome[Path]], None] = lambda _: None,
) -> Outcome[Path]:
    """Schedules a relative blend stem below the library root, returning its path before completion."""
    match Some(folder) if isinstance(folder, Path) else library_root(folder):
        case Some(location):
            root = location.absolute()
        case _:
            return Error(Fault.of(Reason.ABSENT, folder, member="local library root"))
    target = root / f"{stem}.blend"
    handles = tuple((Handle.of(block), mark) for block, mark in entries)
    previewed = False

    def ready(assets: tuple[tuple[bpy.types.ID, AssetMark], ...]) -> Outcome[Option[Path]]:
        nonlocal previewed
        if not previewed:
            seq.iter(lambda block: block.asset_generate_preview())(block for block, _ in assets if block.preview is None)
            previewed = True
        return Ok(NOTHING) if bpy.app.is_job_running("RENDER_PREVIEW") else written(identity, target, assets, kept=kept, catalog_root=root, catalog_id=catalog_id).map(Some)

    def poll() -> Outcome[Option[Path]]:
        return accumulated(handle.resolve().map(lambda block: (block, mark)) for handle, mark in handles).bind(ready)

    return identity.scheduler.queued(Pending(target=target, poll=poll, finished=finished)).map(lambda _: target)


def written(identity: Identity, target: Path, entries: tuple[tuple[bpy.types.ID, AssetMark], ...], /, *, kept: bool, catalog_root: Path | None = None, catalog_id: UUID | None = None) -> Outcome[Path]:
    """Writes the blend and updates the owning library's catalog definition."""
    root = target.parent if catalog_root is None else catalog_root
    catalog = root / CATALOG_FILENAME

    def write(blocks: tuple[bpy.types.ID, ...], prior: Option[str], addition: str | None) -> Outcome[Path]:
        with NamedTemporaryFile(dir=target.parent, prefix=f".{target.stem}-", suffix=target.suffix, delete=False) as temporary:
            stage = Path(temporary.name)

        def moved(_: Path) -> Outcome[Path]:
            result = catch(stage.replace, exception=OSError)(target).map_error(partial(Fault.of, Reason.UNWRITABLE, target))
            if isinstance(result, Error) and addition is not None:
                undo = prior.map(lambda text: committed(catalog, text.encode())).default_with(lambda: removed(catalog))
                return accumulated((result, undo)).map(lambda _: target)
            return result

        try:
            bpy.data.libraries.write(str(stage), set(blocks), path_remap="RELATIVE_ALL", fake_user=True)
            return (committed(catalog, addition.encode()) if addition is not None else Ok(catalog)).bind(moved)
        finally:
            stage.unlink(missing_ok=True)

    def marked(contents: tuple[Option[str], tuple[CatalogEntry, ...]]) -> Outcome[Path]:
        prior, existing = contents

        def staged(plan: tuple[dict[str, str], tuple[CatalogEntry, ...]]) -> Outcome[Path]:
            uids, added = plan
            addition = format_catalogs(added, prior=prior.to_optional() if existing else None) if added else None
            with ExitStack() as marks:
                result = accumulated(mark.marked(identity.manifest.id, block, uids[mark.catalog], rollback=marks, preview=False) for block, mark in entries).bind(
                    lambda blocks: write(blocks, prior, addition)
                )
                return retained(result, marks) if kept else result

        limit = Descriptor.of(bpy.types.AssetMetaData, ("catalog_simple_name",), bpy.types.StringProperty).prop.length_max
        return indexed_catalogs(existing, (mark.catalog for _, mark in entries), identity.manifest.id, limit, selected=catalog_id, subject=catalog).bind(staged)

    try:
        if not target.parent.resolve().is_relative_to(root.resolve()):
            return Error(Fault.of(Reason.OUTSIDE, catalog, target, member=root))
        return folder_made(target.parent).bind(lambda _: read_catalogs(catalog)).bind(marked)
    except (OSError, RuntimeError) as error:
        return Error(Fault.of(Reason.UNWRITABLE, target, error))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["published", "written"]
