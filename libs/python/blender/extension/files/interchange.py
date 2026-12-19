"""File handlers, collection import and export, and external file references."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from enum import auto, Enum
from functools import partial, reduce
from importlib import import_module
from pathlib import Path
from types import MappingProxyType
from typing import Literal, Self, TYPE_CHECKING

import bpy
from bpy_extras.io_utils import path_reference, poll_file_object_drop
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, paired, Reason
from rasm.records.fields import label
from rasm.records.stores import files_copied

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


def _with_preview[T](subject: object, run: Callable[[], Outcome[T]], /, *, retain_materialx: bool, renamed_uv: bool) -> Outcome[T]:
    projections: list[Outcome[None]] = []
    with ExitStack() as scope:
        return (
            attempt(subject, lambda: import_module(".preview", __package__).export_hook(renamed_uv=renamed_uv, retain_materialx=retain_materialx, report=projections.append))
            .bind(partial(registered_class, scope))
            .bind(lambda _: paired(run(), accumulated(projections)).map(lambda results: results[0]))
        )


def exported(operator: Operation, collection: bpy.types.Collection, path: Path, /, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, **params: Setting) -> Outcome[Path]:
    """Exports a collection using the native operator and completes the requested OpenPBR preview."""
    override = Some(bpy.context.temp_override(scene=scene, view_layer=view_layer))
    values: dict[str, Setting] = {"filepath": str(path), "collection": "" if collection == scene.collection else collection.name, **params}
    run = partial(called, operator, values, override=override)
    if dotted(operator) != dotted(bpy.ops.wm.usd_export):
        return run().map(lambda _: path)

    def projected(definition: bpy.types.Struct, /) -> Outcome[Path]:
        def enabled(name: str, /) -> bool:
            prop = definition.properties[name]
            return bool(values.get(name, prop.default)) if isinstance(prop, bpy.types.BoolProperty) else False

        if enabled("export_materials") and enabled("generate_preview_surface"):
            export = partial(called, operator, {**values, "generate_materialx_network": True}, override=override)
            return _with_preview(path, export, retain_materialx=enabled("generate_materialx_network"), renamed_uv=enabled("rename_uvmaps")).map(lambda _: path)
        return run().map(lambda _: path)

    return operator_type(operator).bind(projected)


def usd_exported(
    collection: bpy.types.Collection, path: Path, /, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, shading: UsdShading = UsdShading.MATERIALX, **params: Setting
) -> Outcome[Path]:
    """Exports native USD and fills a missing universal surface alongside exported OpenPBR."""
    return exported(bpy.ops.wm.usd_export, collection, path, scene=scene, view_layer=view_layer, **{**shading.settings, **params})


def usd_imported(path: Path, identity: Identity, /, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, materialx: bool = True, **params: Setting) -> Outcome[Path]:
    """Imports USD and rebuilds supported OpenPBR networks as editable Blender nodes."""
    with ExitStack() as scope:
        copy_textures = params.get("import_textures_mode") != "IMPORT_NONE"
        hook = (
            attempt(path, lambda: import_module(".materialx", __package__).import_hook(identity, copy_textures=copy_textures)).bind(lambda kind: entered(identity, scope, (kind,)))
            if materialx and params.get("import_materials", True)
            else Ok(None)
        )
        return hook.bind(lambda _: called(bpy.ops.wm.usd_import, {"filepath": str(path), **params}, override=Some(bpy.context.temp_override(scene=scene, view_layer=view_layer)))).map(lambda _: path)


def exporters_run(collection: bpy.types.Collection, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, exporter: Option[str] = NOTHING) -> Outcome[None]:
    """Runs the collection's configured exporters in order, or runs one by name."""
    override = Some(bpy.context.temp_override(collection=collection, scene=scene, view_layer=view_layer))
    operator = bpy.ops.collection.exporter_export

    def settings(index: int, /) -> Struct | None:
        props = collection.exporters[index].export_properties
        if props is not None and operator_id(props) == dotted(bpy.ops.wm.usd_export) and all(getattr(props, name) for name in ("export_materials", "generate_preview_surface")):
            return props
        return None

    def export(index: int, /) -> Outcome[None]:
        run = partial(called, operator, {"index": index}, override=override)
        props = settings(index)
        if props is None:
            return run().map(lambda _: None)
        retain, renamed = (bool(getattr(props, name)) for name in ("generate_materialx_network", "rename_uvmaps"))
        with ExitStack() as temporary:
            changed = Ok(None) if retain else edited(temporary, props, {"generate_materialx_network": True})
            return changed.bind(lambda _: _with_preview(collection, run, retain_materialx=retain, renamed_uv=renamed)).map(lambda _: None)

    def export_all() -> Outcome[None]:
        indices = range(len(collection.exporters))
        if all(settings(index) is None for index in indices):
            return called(bpy.ops.collection.export_all, {}, override=override).map(lambda _: None)
        return reduce(lambda result, index: result.bind(lambda _: export(index)), indices, Ok(None))

    return exporter.map(
        lambda name: Ok(collection.exporters.find(name)).filter_with(lambda index: index >= 0, lambda _: Fault.of(Reason.ABSENT, f"{collection!r}.exporters", member=name)).bind(export)
    ).default_with(export_all)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "CollectionFile",
    "Interchange",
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
