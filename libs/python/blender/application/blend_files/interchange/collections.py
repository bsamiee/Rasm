"""Configuring and running collection importers and exporters."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial, reduce
from pathlib import Path
from types import MappingProxyType
from typing import Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.blend_files.interchange.usd import ExportHook, UsdShading, write_stage
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator, operator_idname, operator_type, OperatorFunction, OperatorValue
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.limits import storable_text
from rasm.datablocks.rna.structs import bpy_type, BpyStruct, rna_definition
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import edited
from rasm.records import transactions
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.transactions import unwrap

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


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
            return transactions.commit(properties.bind(lambda _: edited(changes, item, {"filepath": self.path})), changes, option.of_optional(rollback))


# --- [OPERATIONS] -----------------------------------------------------------------------


def operator_id(properties: BpyStruct | None, /) -> str:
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
                    override = Some(bpy.context.temp_override(collection=collection))
                    match call_operator(bpy.ops.collection.exporter_add, {"name": spec.handler}, override=override, accept=frozenset({"FINISHED"})):
                        case Error() as error:
                            return error
                        case Ok():
                            made = held[-1]
                    candidate.callback(held.remove, made)
                    if prior is not None and operator_id(prior.export_properties) == operator_id(made.export_properties):
                        return spec.applied(prior, rollback=rollback).map(lambda _: None)
                    return transactions.commit(spec.applied(made).map(lambda _: made), candidate, Some(rollback))

            def commit(rows: tuple[bpy.types.CollectionExport | None, ...]) -> Outcome[None]:
                replacements = {name: row for name, row in zip(exporters, rows, strict=True) if row is not None}
                seq.iter(held.remove)(row for name, row in existing.items() if name in replacements or name not in exporters)
                seq.iter(lambda pair: setattr(pair[1], "name", pair[0]))(replacements.items())
                if not replacements:
                    collection.active_exporter_index = active
                return transactions.commit(Ok(None), rollback)

            return accumulated(storable_text(name_field, name).bind(lambda _: prepared(name, exporter)) for name, exporter in exporters.items()).bind(commit)

    except (ReferenceError, RuntimeError, TypeError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, collection, error, member="exporters"))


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
                    rollback.callback(lambda: unwrap(call_operator(bpy.ops.collection.importer_remove, {}, override=override)))
                return importer.applied(item).map(lambda _: item)

            return transactions.commit(
                call_operator(bpy.ops.collection.importer_add, {"name": importer.handler}, override=override)
                .bind(lambda _: option.of_optional(owner.importer).to_result_with(lambda: Fault.of(Reason.ABSENT, owner, member="importer")))
                .bind(applied),
                rollback,
            )

    def replaced() -> Outcome[bpy.types.CollectionImport]:
        with ExitStack() as temporary:
            candidate = bpy.data.collections.new(importer.handler)
            temporary.callback(bpy.data.collections.remove, candidate)
            override = Some(bpy.context.temp_override(collection=collection, scene=scene, view_layer=view_layer))
            return configure(candidate).bind(lambda _: call_operator(bpy.ops.collection.importer_remove, {}, override=override)).bind(lambda _: configure(collection))

    operator = bpy_type(bpy.types.FileHandler, importer.handler).map(lambda handler: handler.bl_import_operator).default_value("")
    match collection.importer:
        case bpy.types.CollectionImport() as current if operator and operator_id(current.import_properties) == operator:
            return importer.applied(current).map(lambda _: current)
        case bpy.types.CollectionImport() if replace:
            return configure(collection).or_else_with(lambda _: replaced())
        case _:
            return configure(collection)


def exported(
    operator: OperatorFunction, collection: bpy.types.Collection, path: Path, /, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, hook: ExportHook | None = None, **params: OperatorValue
) -> Outcome[Path]:
    """Exports a collection and publishes the USD layer after its material and texture dependencies. USD material networks require `hook`."""
    override = Some(bpy.context.temp_override(scene=scene, view_layer=view_layer))
    values: dict[str, OperatorValue] = {"collection": "" if collection == scene.collection else collection.name, **params}

    def run(target: Path, changes: Mapping[str, bool], /) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        return call_operator(operator, {**values, **changes, "filepath": str(target)}, override=override)

    def write(definition: bpy.types.Struct, /) -> Outcome[Path]:
        def read(name: str, /) -> OperatorValue:
            prop = definition.properties[name]
            return values.get(name, prop.default) if isinstance(prop, bpy.types.BoolProperty) else False

        return write_stage(path, read, run, engine=scene.render.engine, hook=hook)

    return operator_type(operator).bind(write) if operator_idname(operator) == operator_idname(bpy.ops.wm.usd_export) else run(path, {}).map(lambda _: path)


def usd_exported(
    collection: bpy.types.Collection,
    path: Path,
    /,
    *,
    scene: bpy.types.Scene,
    view_layer: bpy.types.ViewLayer,
    hook: ExportHook | None,
    shading: UsdShading = UsdShading.MATERIALX,
    **params: OperatorValue,
) -> Outcome[Path]:
    """Exports native USD, `hook` filling a missing universal surface alongside exported OpenPBR. Shading without material networks takes `None`."""
    return exported(bpy.ops.wm.usd_export, collection, path, scene=scene, view_layer=view_layer, hook=hook, **{**shading.settings, **params})


def exporters_run(collection: bpy.types.Collection, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, exporter: Option[str] = NOTHING, hook: ExportHook | None = None) -> Outcome[None]:
    """Runs the collection's configured exporters in order, or runs one by name. USD exporters writing material networks require `hook`."""
    override = Some(bpy.context.temp_override(collection=collection, scene=scene, view_layer=view_layer))
    operator = bpy.ops.collection.exporter_export

    def export(index: int, /) -> Outcome[None]:
        run = partial(call_operator, operator, {"index": index}, override=override)
        item = collection.exporters[index]
        props = item.export_properties
        if props is None or not item.filepath or operator_id(props) != operator_idname(bpy.ops.wm.usd_export):
            return run().map(lambda _: None)

        def write(target: Path, changes: Mapping[str, bool], /) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            with ExitStack() as temporary:
                return edited(temporary, item, {"filepath": str(target)}).bind(lambda _: edited(temporary, props, changes)).bind(lambda _: run())

        return write_stage(Path(item.filepath), partial(getattr, props), write, engine=scene.render.engine, hook=hook).map(lambda _: None)

    return exporter.map(
        lambda name: Ok(collection.exporters.find(name)).filter_with(lambda index: index >= 0, lambda _: Fault.of(Reason.ABSENT, f"{collection!r}.exporters", member=name)).bind(export)
    ).default_with(lambda: reduce(lambda result, index: result.bind(lambda _: export(index)), range(len(collection.exporters)), Ok(None)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CollectionFile", "exported", "exporters_configured", "exporters_run", "importer_configured", "usd_exported"]
