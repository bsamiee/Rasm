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
from rasm.blend_files.storage.sessions import Pending

from rasm.addons.lifecycle.identity import Identity
from rasm.blend_files.assets.catalogs import CATALOG_FILENAME, CatalogEntry, format_catalogs, indexed_catalogs, read_catalogs
from rasm.blend_files.assets.libraries import library_root
from rasm.blend_files.assets.metadata import AssetMark
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import atomic_write, make_folder, remove_file
from rasm.records.transactions import commit

# --- [OPERATIONS] -----------------------------------------------------------------------


def published(
    identity: Identity,
    folder: Path | bpy.types.UserAssetLibrary,
    stem: str,
    entries: tuple[tuple[bpy.types.ID, AssetMark], ...],
    *,
    catalog_id: UUID | None = None,
    kept: bool = False,
    compress: bool = False,
    finished: Callable[[Outcome[Path]], None] = lambda _: None,
) -> Outcome[Path]:
    """Schedules a relative blend stem below the library root, returning its path before completion."""
    match Some(folder) if isinstance(folder, Path) else library_root(folder):
        case Some(location):
            root = location.absolute()
        case _:
            return Error(Fault.of(Reason.ABSENT, folder, member="local library root"))
    target = root / f"{stem}.blend"
    handles = tuple((IdReference.of(block), mark) for block, mark in entries)
    previewed = False

    def ready(assets: tuple[tuple[bpy.types.ID, AssetMark], ...]) -> Outcome[Option[Path]]:
        nonlocal previewed
        if not previewed:
            seq.iter(lambda block: block.asset_generate_preview())(block for block, _ in assets if block.preview is None)
            previewed = True
        return Ok(NOTHING) if bpy.app.is_job_running("RENDER_PREVIEW") else written(identity, target, assets, kept=kept, catalog_root=root, catalog_id=catalog_id, compress=compress).map(Some)

    def poll() -> Outcome[Option[Path]]:
        return accumulated(handle.resolve().map(lambda block: (block, mark)) for handle, mark in handles).bind(ready)

    return identity.scheduler.queued(Pending(target=target, poll=poll, finished=finished)).map(lambda _: target)


def written(
    identity: Identity, target: Path, entries: tuple[tuple[bpy.types.ID, AssetMark], ...], /, *, kept: bool, catalog_root: Path | None = None, catalog_id: UUID | None = None, compress: bool = False
) -> Outcome[Path]:
    """Writes the blend and updates the owning library's catalog definition."""
    root = target.parent if catalog_root is None else catalog_root
    catalog = root / CATALOG_FILENAME

    def publish(records: tuple[Option[str], tuple[CatalogEntry, ...]]) -> Outcome[Path]:
        prior, existing = records
        namespace = identity.manifest.id
        limit = Descriptor.of(bpy.types.AssetMetaData, ("catalog_simple_name",), bpy.types.StringProperty).prop.length_max
        index = indexed_catalogs(existing, (mark.catalog for _, mark in entries), namespace, limit, selected=catalog_id, subject=catalog)
        if isinstance(index, Error):
            return index
        uids, added = index.ok
        with ExitStack() as marks, ExitStack() as staging:
            blocks = accumulated(mark.tag(namespace, block, str(uids[mark.catalog]), rollback=marks, preview=False) for block, mark in entries)
            if isinstance(blocks, Error):
                return blocks
            with NamedTemporaryFile(dir=target.parent, prefix=f".{target.stem}-", suffix=target.suffix, delete=False) as temporary:
                stage = Path(temporary.name)
            staging.callback(stage.unlink, missing_ok=True)
            bpy.data.libraries.write(str(stage), set(blocks.ok), path_remap="RELATIVE_ALL", fake_user=True, compress=compress)
            if added and isinstance(saved := atomic_write(catalog, format_catalogs(added, prior=prior.to_optional()).encode()), Error):
                return saved
            result = catch(stage.replace, exception=OSError)(target).map_error(partial(Fault.of, Reason.UNWRITABLE, target))
            if added and isinstance(result, Error):
                undo = prior.map(lambda text: atomic_write(catalog, text.encode())).default_with(lambda: remove_file(catalog))
                return Error((*result.error, *undo.swap().default_value(())))
            return commit(result, marks) if kept else result

    try:
        if not target.parent.resolve().is_relative_to(root.resolve()):
            return Error(Fault.of(Reason.OUTSIDE, catalog, target, member=root))
        return make_folder(target.parent).bind(lambda _: read_catalogs(catalog)).bind(publish)
    except (OSError, RuntimeError) as error:
        return Error(Fault.of(Reason.UNWRITABLE, target, error))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["published", "written"]
