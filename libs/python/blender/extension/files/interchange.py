"""File handlers, collection import and export, and external file references."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from enum import auto, Enum
from functools import partial, reduce
from hashlib import file_digest
from importlib import import_module
from os.path import relpath
from pathlib import Path
from types import MappingProxyType
from typing import Literal, Self, TYPE_CHECKING

import bpy
from bpy_extras.io_utils import path_reference, poll_file_object_drop
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Faults, Outcome, Reason
from rasm.records.fields import label
from rasm.records.stores import committed, content_hash, files_copied, no_clobber_move

from ..commands.native import called, dotted, Operation, operator_type, Setting
from ..commands.operators import Operator
from ..data.ids.ownership import retained
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions, entered, registered_class
from ..data.rna.descriptors import Descriptor, Value
from ..data.rna.paths import rna_definition, Struct, subclass
from ..data.rna.properties import length_scale
from ..errors import attempt, HostReason
from .sessions import edited, restored

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


class Interchange[I: bpy.types.PropertyGroup, E: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Combined `FileHandler` registered with import and/or export operators."""

    key: Key
    extensions: tuple[str, ...]
    importing: Option[Operator[I]] = NOTHING
    exporting: Option[Operator[E]] = NOTHING
    drop: Callable[[bpy.types.Context], bool] = poll_file_object_drop
    collection_import: bool = False
    title: Option[str] = NOTHING

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns operators and `FileHandler` class with acronym-preserving label and optional collection import."""
        name = identity.name(bpy.types.FileHandler, self.key)
        kind: type[bpy.types.FileHandler] = type(
            name,
            (bpy.types.FileHandler,),
            {
                "bl_idname": name,
                "bl_label": self.title.default_with(lambda: label(self.key)),
                "bl_file_extensions": ";".join(self.extensions),
                "bl_collection_import_enabled": self.collection_import,
                **self.importing.map(
                    lambda operator: {"bl_import_operator": identity.name(bpy.types.Operator, operator.key), "poll_drop": classmethod(lambda _cls, context: self.drop(context))}
                ).default_value({}),
                **self.exporting.map(lambda operator: {"bl_export_operator": identity.name(bpy.types.Operator, operator.key)}).default_value({}),
            },
        )
        return (*self.importing.to_list(), *self.exporting.to_list(), kind)


class UsdShading(Enum):
    """Native USD material networks. MaterialX also requests Preview Surface for compatible graphs."""

    NONE = auto()
    VIEWPORT = auto()
    PREVIEW = auto()
    MATERIALX = auto()

    @property
    def settings(self) -> dict[str, bool]:
        """Retains named UV maps for shader primvar bindings and selects the native material writers."""
        return {
            "export_materials": self is not UsdShading.NONE,
            "generate_preview_surface": self in {UsdShading.PREVIEW, UsdShading.MATERIALX},
            "generate_materialx_network": self is UsdShading.MATERIALX,
            "rename_uvmaps": False,
        }


class UsdImport(msgspec.Struct, frozen=True, kw_only=True):
    """Imported scene and the render-context result for each attempted material."""

    path: Path
    editable: tuple[str, ...] = ()
    fallbacks: Mapping[str, Faults] = MappingProxyType({})


class CollectionFile(msgspec.Struct, frozen=True, kw_only=True):
    """File and operator settings for a collection import or export through its file handler."""

    handler: str
    path: str
    values: Mapping[str, Value] = MappingProxyType({})

    @classmethod
    def usd_export(cls, path: str | Path, /, *, shading: UsdShading = UsdShading.MATERIALX, **params: Value) -> Self:
        """Configures Blender's collection USD exporter with the selected material networks and native options."""
        return cls(handler="IO_FH_usd", path=str(path), values={**shading.settings, **params})

    def applied(self, item: bpy.types.CollectionImport | bpy.types.CollectionExport, /, *, rollback: ExitStack | None = None) -> Outcome[None]:
        """Writes the file path and operator settings together."""
        settings = item.import_properties if isinstance(item, bpy.types.CollectionImport) else item.export_properties
        with ExitStack() as changes:
            properties = (
                option.of_optional(settings).to_result_with(lambda: Fault.of(Reason.ABSENT, item, member=self.handler)).bind(lambda group: edited(changes, group, self.values))
                if self.values
                else Ok(None)
            )
            return retained(properties.bind(lambda _: edited(changes, item, {"filepath": self.path})), changes, option.of_optional(rollback))


# --- [OPERATIONS] -----------------------------------------------------------------------


def referenced(
    filepath: str, destination: Path, /, *, mode: Literal["AUTO", "ABSOLUTE", "RELATIVE", "MATCH", "STRIP", "COPY"] = "AUTO", copy_subdir: str = "", library: bpy.types.Library | None = None
) -> Outcome[str]:
    """Resolves a Blender export reference and copies its source when requested."""
    copies: set[tuple[str, str]] = set()
    path = path_reference(filepath, bpy.path.abspath("//"), str(destination), mode=mode, copy_subdir=copy_subdir, copy_set=copies, library=library)
    return files_copied((Path(source), Path(target)) for source, target in copies).map(lambda _: path)


def dropped_in(spaces: frozenset["rna_enums.SpaceTypeItems"], context: bpy.types.Context) -> bool:
    """Returns whether a drop targets an editor of the given space types."""
    return option.of_optional(context.area).filter(lambda area: area.type in spaces).is_some()


def length(scene: bpy.types.Scene, source: str) -> Outcome[float]:
    """Parses length text in the scene's unit system into scene units."""
    units = scene.unit_settings
    return (
        catch(bpy.utils.units.to_value, exception=ValueError)(units.system, bpy.utils.units.categories.LENGTH, source.strip(), str_ref_unit=f"1 {units.length_unit}")
        .map(lambda value: value / length_scale(units))
        .map_error(partial(Fault.of, Reason.UNREADABLE, source))
    )


def operator_id(properties: Struct | None, /) -> str:
    return rna_definition(properties).identifier.replace("_OT_", ".").lower() if properties is not None else ""


def exporters_configured(collection: bpy.types.Collection, exporters: Mapping[str, CollectionFile]) -> Outcome[None]:
    """Prepares every exporter before removing superseded rows."""
    held = collection.exporters
    existing = dict(held.items())
    name_field = Descriptor.of(bpy.types.CollectionExport, ("name",), bpy.types.StringProperty).prop

    try:
        with ExitStack() as rollback:
            active = collection.active_exporter_index
            rollback.callback(setattr, collection, "active_exporter_index", active)

            def prepared(name: str, spec: CollectionFile) -> Outcome[bpy.types.CollectionExport | None]:
                prior = existing.get(name)
                with ExitStack() as candidate:
                    made = held.new(type=spec.handler, name=name)  # ty: ignore[invalid-argument-type]
                    candidate.callback(held.remove, made)
                    if prior is not None and operator_id(prior.export_properties) == operator_id(made.export_properties):
                        return spec.applied(prior, rollback=rollback).map(lambda _: None)
                    return retained(spec.applied(made).map(lambda _: made), candidate, Some(rollback))

            def commit(rows: tuple[bpy.types.CollectionExport | None, ...]) -> Outcome[None]:
                replacements = {name: row for name, row in zip(exporters, rows, strict=True) if row is not None}
                seq.iter(held.remove)(row for name, row in existing.items() if name in replacements or name not in exporters)
                seq.iter(lambda pair: setattr(pair[1], "name", pair[0]))(replacements.items())
                if not replacements:
                    collection.active_exporter_index = active
                return retained(Ok(None), rollback)

            return accumulated(Descriptor.validated(name_field, name).bind(lambda _: prepared(name, exporter)) for name, exporter in exporters.items()).bind(commit)

    except (ReferenceError, RuntimeError, TypeError) as error:
        return Error(Fault.of(HostReason.REFUSED, collection, error, member="exporters"))


def importer_configured(
    collection: bpy.types.Collection, importer: CollectionFile, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, replace: bool = False
) -> Outcome[bpy.types.CollectionImport]:
    """Sets importer properties. Replacing its handler can remove previously imported data."""

    def configure(owner: bpy.types.Collection, /) -> Outcome[bpy.types.CollectionImport]:
        override = Some(bpy.context.temp_override(collection=owner, scene=scene, view_layer=view_layer))
        fresh = owner.importer is None
        with ExitStack() as rollback:

            def applied(item: bpy.types.CollectionImport) -> Outcome[bpy.types.CollectionImport]:
                if fresh:
                    rollback.callback(lambda: restored(called(bpy.ops.collection.importer_remove, {}, override=override)))
                return importer.applied(item).map(lambda _: item)

            return retained(
                called(bpy.ops.collection.importer_add, {"name": importer.handler}, override=override)
                .bind(lambda _: option.of_optional(owner.importer).to_result_with(lambda: Fault.of(Reason.ABSENT, owner, member="importer")))
                .bind(applied),
                rollback,
            )

    def replaced() -> Outcome[bpy.types.CollectionImport]:
        with ExitStack() as temporary:
            candidate = bpy.data.collections.new(importer.handler)
            temporary.callback(bpy.data.collections.remove, candidate)
            override = Some(bpy.context.temp_override(collection=collection, scene=scene, view_layer=view_layer))
            return configure(candidate).bind(lambda _: called(bpy.ops.collection.importer_remove, {}, override=override)).bind(lambda _: configure(collection))

    operator = subclass(bpy.types.FileHandler, importer.handler).map(lambda handler: handler.bl_import_operator).default_value("")
    match collection.importer:
        case bpy.types.CollectionImport() as current if operator and operator_id(current.import_properties) == operator:
            return importer.applied(current).map(lambda _: current)
        case bpy.types.CollectionImport() if replace:
            return configure(collection).or_else_with(lambda _: replaced())
        case _:
            return configure(collection)


def _asset_digest(directory: Path, files: Iterable[Path], /) -> str:
    def entry(path: Path, /) -> tuple[str, bytes]:
        with path.open("rb") as stream:
            return path.relative_to(directory).as_posix(), file_digest(stream, "sha256").digest()

    return content_hash(Path, tuple(map(entry, sorted(files)))).hex()


def _usd_dependencies(staged: Path, destination: Path, /, *, relative: bool) -> Outcome[None]:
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

        return committed(bundle, write, place=no_clobber_move).or_else_with(reused)

    with ar.ResolverContextBinder(resolver.CreateDefaultContextForAsset(str(staged))):
        provisional = repository / staged.stem
        for path in files:
            if sdf.FileFormat.FormatSupportsEditing(str(path)):
                relocate(sdf.Layer.FindOrOpen(str(path)), provisional / path.relative_to(directory), provisional, relative_paths=True)
        assets = repository / _asset_digest(directory, files) if files else destination.parent
        relocate(sdf.Layer.FindOrOpen(str(staged)), destination, assets, relative_paths=relative)

    return place(assets).map(lambda _: None) if files else Ok(None)


def _usd_writer[T](path: Path, read: Callable[[str], object], run: Callable[[Path, Mapping[str, bool]], Outcome[T]], /, *, engine: str) -> Outcome[Path]:
    preview, retain = bool(read("generate_preview_surface")), bool(read("generate_materialx_network"))
    destination = Path(bpy.path.abspath(str(path))).absolute()
    destination = destination.parent.resolve() / destination.name
    relative = bool(read("relative_paths"))
    projections: list[Outcome[None]] = []

    def hook() -> type[bpy.types.USDHook]:
        module = import_module(".preview", __package__)
        registration: type[bpy.types.USDHook] = module.export_hook(engine=engine, renamed_uv=bool(read("rename_uvmaps")), retain_materialx=retain, universal=preview, report=projections.append)
        return registration

    def staged(layer: Path) -> Outcome[None]:
        def publish() -> Outcome[None]:
            return Ok(None) if layer.suffix.casefold() == ".usdz" else attempt(destination, _usd_dependencies, layer, destination, relative=relative).bind(lambda outcome: outcome)

        with ExitStack() as scope:
            changes = (
                attempt(path, hook).bind(partial(registered_class, scope)).map(lambda _: {} if retain else {"generate_materialx_network": True})
                if read("export_materials") and (preview or retain)
                else Ok({})
            )
            return changes.bind(lambda settings: run(layer, settings)).bind(lambda _: accumulated(projections)).bind(lambda _: publish())

    return committed(destination, staged).map(lambda _: path)


def exported(operator: Operation, collection: bpy.types.Collection, path: Path, /, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, **params: Setting) -> Outcome[Path]:
    """Exports a collection and publishes the USD layer after its material and texture dependencies."""
    override = Some(bpy.context.temp_override(scene=scene, view_layer=view_layer))
    values: dict[str, Setting] = {"collection": "" if collection == scene.collection else collection.name, **params}

    def run(target: Path, changes: Mapping[str, bool], /) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        return called(operator, {**values, **changes, "filepath": str(target)}, override=override)

    def write(definition: bpy.types.Struct, /) -> Outcome[Path]:
        def read(name: str, /) -> Setting:
            prop = definition.properties[name]
            return values.get(name, prop.default) if isinstance(prop, bpy.types.BoolProperty) else False

        return _usd_writer(path, read, run, engine=scene.render.engine)

    return operator_type(operator).bind(write) if dotted(operator) == dotted(bpy.ops.wm.usd_export) else run(path, {}).map(lambda _: path)


def usd_exported(
    collection: bpy.types.Collection, path: Path, /, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, shading: UsdShading = UsdShading.MATERIALX, **params: Setting
) -> Outcome[Path]:
    """Exports native USD and fills a missing universal surface alongside exported OpenPBR."""
    return exported(bpy.ops.wm.usd_export, collection, path, scene=scene, view_layer=view_layer, **{**shading.settings, **params})


def usd_imported(path: Path, identity: Identity, /, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, materialx: bool = True, **params: Setting) -> Outcome[UsdImport]:
    """Import a stage and report which materials reached editable OpenPBR or native fallback."""
    operator = bpy.ops.wm.usd_import
    materials: dict[str, Faults | None] = {}

    def run() -> Outcome[UsdImport]:
        return called(operator, {"filepath": str(path), **params}, override=Some(bpy.context.temp_override(scene=scene, view_layer=view_layer))).map(
            lambda _: UsdImport(
                path=path,
                editable=tuple(sorted(prim for prim, fault in materials.items() if fault is None)),
                fallbacks=MappingProxyType({prim: fault for prim, fault in sorted(materials.items()) if fault is not None}),
            )
        )

    if not materialx or not params.get("import_materials", True):
        return run()
    with ExitStack() as scope:
        return (
            attempt(path, lambda: import_module(".materialx", __package__).import_hook(identity, copy_textures=params.get("import_textures_mode") != "IMPORT_NONE", report=materials.__setitem__))
            .bind(lambda kind: entered(identity, scope, (kind,)))
            .bind(lambda _: run())
        )


def exporters_run(collection: bpy.types.Collection, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, exporter: Option[str] = NOTHING) -> Outcome[None]:
    """Runs the collection's configured exporters in order, or runs one by name."""
    override = Some(bpy.context.temp_override(collection=collection, scene=scene, view_layer=view_layer))
    operator = bpy.ops.collection.exporter_export

    def export(index: int, /) -> Outcome[None]:
        run = partial(called, operator, {"index": index}, override=override)
        item = collection.exporters[index]
        props = item.export_properties
        if props is None or not item.filepath or operator_id(props) != dotted(bpy.ops.wm.usd_export):
            return run().map(lambda _: None)

        def write(target: Path, changes: Mapping[str, bool], /) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            with ExitStack() as temporary:
                return edited(temporary, item, {"filepath": str(target)}).bind(lambda _: edited(temporary, props, changes)).bind(lambda _: run())

        return _usd_writer(Path(item.filepath), partial(getattr, props), write, engine=scene.render.engine).map(lambda _: None)

    return exporter.map(
        lambda name: Ok(collection.exporters.find(name)).filter_with(lambda index: index >= 0, lambda _: Fault.of(Reason.ABSENT, f"{collection!r}.exporters", member=name)).bind(export)
    ).default_with(lambda: reduce(lambda result, index: result.bind(lambda _: export(index)), range(len(collection.exporters)), Ok(None)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "CollectionFile",
    "Interchange",
    "UsdImport",
    "UsdShading",
    "dropped_in",
    "exported",
    "exporters_configured",
    "exporters_run",
    "importer_configured",
    "length",
    "referenced",
    "usd_exported",
    "usd_imported",
]
