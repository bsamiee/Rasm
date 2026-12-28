"""USD layer references and texture publication."""

from collections.abc import Iterable
from hashlib import file_digest
from importlib import import_module
from os.path import relpath
from pathlib import Path

import bpy
from expression import Error, Ok
from expression.collections import seq

from rasm.records.faults import Fault, Faults, Outcome
from rasm.records.files import atomic_write
from rasm.records.hashes import content_hash

# --- [OPERATIONS] -----------------------------------------------------------------------


def publish_dependencies(staged: Path, destination: Path, /, *, relative: bool) -> Outcome[None]:
    """Relocates USD layer references and publishes their content-addressed sidecar files."""
    bpy.utils.expose_bundled_modules()
    ar, sdf, shade, utilities = map(import_module, ("pxr.Ar", "pxr.Sdf", "pxr.UsdShade", "pxr.UsdUtils"))
    resolver = ar.GetResolver()
    directory = staged.parent
    repository = destination.with_name(f"{destination.name}.assets")
    entries = tuple(path for path in directory.iterdir() if path != staged)
    names = frozenset(path.name for path in entries)
    files = tuple(path for path in directory.rglob("*") if path != staged and path.is_file())

    def relocate(layer: object, target: Path, bundle: Path, /, *, relative_paths: bool) -> None:
        def rewrite(asset: str, /) -> str:
            identifier, arguments = sdf.Layer.SplitIdentifier(asset)
            original, _ = ar.SplitPackageRelativePathOuter(identifier)
            if not identifier or sdf.VariableExpression.IsExpression(identifier):
                return asset
            anchored = (shade.UdimUtils.ResolveUdimPath(identifier, layer) if shade.UdimUtils.IsUdimIdentifier(identifier) else "") or sdf.ComputeAssetPathRelativeToLayer(layer, identifier)
            outer, member = ar.SplitPackageRelativePathOuter(anchored)
            path = Path(outer)
            if not path.is_absolute():
                return asset
            local = path.is_relative_to(directory)
            if not local and Path(original).is_absolute():
                return asset
            published = path
            if local:
                sibling = path.relative_to(directory)
                owner = bundle if next(iter(sibling.parts), "") in names else destination.parent
                published = destination if path == staged else owner / sibling
            name = published.as_posix()
            if relative_paths and published.drive == target.drive:
                reference = Path(relpath(published, target.parent)).as_posix()
                name = reference if reference == ".." or reference.startswith("../") else f"./{reference}"
            return str(sdf.Layer.CreateIdentifier(ar.JoinPackageRelativePath(name, member) if member else name, arguments))

        utilities.ModifyAssetPaths(layer, rewrite, keepEmptyPathsInArrays=True)
        if not sdf.Layer.Save(layer):
            raise OSError(f"Cannot save relocated USD layer: {target}")

    def place(bundle: Path) -> Outcome[Path]:
        def write(folder: Path, /) -> Outcome[None]:
            folder.mkdir()
            seq.iter(lambda entry: entry.replace(folder / entry.name))(entries)
            return Ok(None)

        def reused(faults: Faults, /) -> Outcome[Path]:
            match faults:
                case (Fault(cause=FileExistsError()),) if bundle.is_dir(follow_symlinks=False):
                    held = tuple(path for path in bundle.rglob("*") if path.is_file())
                    return Ok(bundle) if held and _asset_digest(bundle, held) == bundle.name else Error(faults)
                case _:
                    return Error(faults)

        return atomic_write(bundle, write, overwrite=False).or_else_with(reused)

    with ar.ResolverContextBinder(resolver.CreateDefaultContextForAsset(str(staged))):
        provisional = repository / staged.stem
        for path in files:
            if sdf.FileFormat.FormatSupportsEditing(str(path)):
                relocate(sdf.Layer.FindOrOpen(str(path)), provisional / path.relative_to(directory), provisional, relative_paths=True)
        assets = repository / _asset_digest(directory, files) if files else destination.parent
        relocate(sdf.Layer.FindOrOpen(str(staged)), destination, assets, relative_paths=relative)

    return place(assets).map(lambda _: None) if files else Ok(None)


def _asset_digest(directory: Path, files: Iterable[Path], /) -> str:
    def entry(path: Path, /) -> tuple[str, bytes]:
        with path.open("rb") as stream:
            return path.relative_to(directory).as_posix(), file_digest(stream, "sha256").digest()

    return content_hash(Path, tuple(map(entry, sorted(files)))).hex()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
