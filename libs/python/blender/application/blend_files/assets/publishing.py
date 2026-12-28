"""Writing data-blocks into a library as assets."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from pathlib import Path
from tempfile import NamedTemporaryFile

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch

from rasm.blend_files.assets.catalogs import CatalogFile
from rasm.blend_files.assets.metadata import AssetMetadata
from rasm.blend_files.jobs import FileJob
from rasm.datablocks.ids.references import IdReference
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import make_folder
from rasm.records.transactions import commit

# --- [OPERATIONS] -----------------------------------------------------------------------


def publish_assets(library: Path, name: str, assets: Mapping[bpy.types.ID, AssetMetadata], /, *, namespace: str, keep_marked: bool = False, compress: bool = False) -> Outcome[FileJob[Path]]:
    """Writes data-blocks to `<name>.blend` below a library folder once their previews are rendered, adding the catalogs the library lacks.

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
    requested = False

    def rendered(blocks: tuple[tuple[bpy.types.ID, AssetMetadata], ...]) -> Outcome[Option[Path]]:
        nonlocal requested
        if not requested:
            seq.iter(lambda block: block.asset_generate_preview())(block for block, _ in blocks if block.preview is None)
            requested = True
        return Ok(NOTHING) if bpy.app.is_job_running("RENDER_PREVIEW") else _written(root, target, blocks, namespace=namespace, keep_marked=keep_marked, compress=compress).map(Some)

    def poll() -> Outcome[Option[Path]]:
        return accumulated(held.resolve().map(lambda block: (block, metadata)) for held, metadata in entries).bind(rendered)

    return Ok(FileJob(target=target, poll=poll))


def _written(root: Path, target: Path, assets: tuple[tuple[bpy.types.ID, AssetMetadata], ...], /, *, namespace: str, keep_marked: bool, compress: bool) -> Outcome[Path]:
    def publish(prior: CatalogFile) -> Outcome[Path]:
        catalogs = prior.extended((metadata.catalog for _, metadata in assets if isinstance(metadata.catalog, str)), namespace=namespace)
        added = catalogs is not prior
        with ExitStack() as marks, ExitStack() as staging:
            blocks = accumulated(metadata.mark(block, catalogs, namespace=namespace, scope=marks, preview=False) for block, metadata in assets)
            if isinstance(blocks, Error):
                return blocks
            with NamedTemporaryFile(dir=target.parent, prefix=f".{target.stem}-", suffix=target.suffix, delete=False) as temporary:
                stage = Path(temporary.name)
            staging.callback(stage.unlink, missing_ok=True)
            bpy.data.libraries.write(str(stage), set(blocks.ok), path_remap="RELATIVE_ALL", fake_user=True, compress=compress)
            if added and isinstance(filed := catalogs.write(), Error):
                return filed
            result = catch(stage.replace, exception=OSError)(target).map_error(partial(Fault.of, Reason.UNWRITABLE, target))
            if added and isinstance(result, Error):
                return Error((*result.error, *prior.write().swap().default_value(())))
            return commit(result, marks) if keep_marked else result

    try:
        return make_folder(target.parent).bind(lambda _: CatalogFile.read(root)).bind(publish)
    except (OSError, RuntimeError) as error:
        return Error(Fault.of(Reason.UNWRITABLE, target, error))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["publish_assets"]
