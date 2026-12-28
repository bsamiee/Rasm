"""USD layers written with their materials, textures and referenced layers, or not at all."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from hashlib import file_digest
from importlib import import_module
from itertools import chain
from os.path import relpath
from pathlib import Path
from types import MappingProxyType
from typing import Protocol

import bpy
from expression import Error, identity, Ok
from expression.collections import seq

from rasm.datablocks.errors import bpy_call
from rasm.records.faults import Fault, Faults, Outcome
from rasm.records.files import atomic_write
from rasm.records.hashes import content_hash

# --- [TYPES] ----------------------------------------------------------------------------


class UsdHookFactory(Protocol):
    """Builds the hook that translates materials during one USD import or export."""

    def __call__(self, scene: bpy.types.Scene, settings: Mapping[str, object], report: Callable[[str, Outcome[tuple[Fault, ...]]], None], /) -> type[bpy.types.USDHook]:
        """Returns the hook for a scene and the settings of its USD operator, by the operator's own option names.

        The hook reports each material by prim path, `Ok` with what the other side could not hold of a translated one, `Error` with the faults that left it to Blender.
        """


# --- [OPERATIONS] -----------------------------------------------------------------------


def register_hook(scope: ExitStack, factory: UsdHookFactory, scene: bpy.types.Scene, settings: Mapping[str, object], report: Callable[[str, Outcome[tuple[Fault, ...]]], None], /) -> Outcome[None]:
    """Builds a hook and holds it registered until the scope closes."""

    def registered(kind: type[bpy.types.USDHook]) -> None:
        bpy.utils.register_class(kind)  # type: ignore[arg-type]  # ty: ignore[invalid-argument-type]
        scope.callback(bpy.utils.unregister_class, kind)  # type: ignore[arg-type]  # ty: ignore[invalid-argument-type]

    return bpy_call(factory, factory, scene, settings, report).bind(lambda kind: bpy_call(kind, registered, kind))


def write_layer[T](
    path: Path, settings: Mapping[str, object], run: Callable[[Path, Mapping[str, bool]], Outcome[T]], /, *, scene: bpy.types.Scene, hook: UsdHookFactory | None
) -> Outcome[Mapping[str, tuple[Fault, ...]]]:
    """Publishes a layer once `run` wrote it beside its path, the hook translated its materials and its files have their places.

    A hook starts from Blender's MaterialX network, which `run` is told to write even where the settings leave it out.

    Returns:
        What the layer lost of each material the hook translated, by prim path, or the faults of `run`, of each material the hook refused, or of the write.
    """
    destination = Path(bpy.path.abspath(str(path))).absolute()
    destination = destination.parent.resolve() / destination.name
    reports: dict[str, Outcome[tuple[Fault, ...]]] = {}

    def staged(layer: Path) -> Outcome[None]:
        def settled(_: T) -> Outcome[None]:
            match tuple(chain.from_iterable(untranslated(reports).values())):
                case (first, *rest):
                    return Error((first, *rest))
                case _:
                    return Ok(None)

        def published(_: None) -> Outcome[None]:
            relative = bool(settings["relative_paths"])
            return Ok(None) if layer.suffix.casefold() == ".usdz" else bpy_call(destination, publish_dependencies, layer, destination, relative=relative).bind(identity)

        with ExitStack() as scope:
            networks = settings["export_materials"] and (settings["generate_preview_surface"] or settings["generate_materialx_network"])
            hooked = register_hook(scope, hook, scene, settings, reports.__setitem__) if hook is not None and networks else None
            layered = run(layer, {}) if hooked is None else hooked.bind(lambda _: run(layer, {"generate_materialx_network": True}))
            return layered.bind(settled).bind(published)

    return atomic_write(destination, staged).map(lambda _: translated(reports))


def translated(reports: Mapping[str, Outcome[tuple[Fault, ...]]], /) -> Mapping[str, tuple[Fault, ...]]:
    """Returns the losses of each material a hook translated, by prim path."""
    return MappingProxyType({prim: losses for prim, report in sorted(reports.items()) for losses in report.to_option().to_list()})


def untranslated(reports: Mapping[str, Outcome[tuple[Fault, ...]]], /) -> Mapping[str, Faults]:
    """Returns the faults of each material a hook left to Blender, by prim path."""
    return MappingProxyType({prim: faults for prim, report in sorted(reports.items()) for faults in report.swap().to_option().to_list()})


# --- [DEPENDENCIES]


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

__all__ = ["UsdHookFactory"]
