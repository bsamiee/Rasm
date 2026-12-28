"""Importers and exporters a collection stores in the file."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import TYPE_CHECKING

import bpy
from expression import Error, Ok, option, Some
from expression.collections import seq
import msgspec

from rasm.blend_files.interchange.files import scene_layer
from rasm.blend_files.interchange.usd import UsdHookFactory, write_layer
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator, operator_idname, OperatorFunction, OperatorValue
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.limits import storable_text
from rasm.datablocks.rna.structs import bpy_type, BpyStruct, rna_definition
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import edited
from rasm.records.faults import accumulated, completed, Fault, Faults, Outcome, Reason
from rasm.records.transactions import commit, unwrap

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class HandlerSettings(msgspec.Struct, frozen=True, kw_only=True):
    """File handler a collection imports or exports through (`IO_FH_usd`), its file, and the options of its operator."""

    handler: str
    filepath: str
    properties: Mapping[str, Value] = MappingProxyType({})


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [EXPORTERS]


def configure_exporters(collection: bpy.types.Collection, exporters: Mapping[str, HandlerSettings], /) -> Outcome[None]:
    """Gives a collection these exporters by name and removes any other, leaving it as it was on a fault."""
    held = collection.exporters
    existing = dict(held.items())
    name_field = Descriptor.of(bpy.types.CollectionExport, ("name",), bpy.types.StringProperty).prop

    try:
        with ExitStack() as rollback:
            active = collection.active_exporter_index
            rollback.callback(setattr, collection, "active_exporter_index", active)

            def prepared(name: str, settings: HandlerSettings) -> Outcome[bpy.types.CollectionExport | None]:
                prior = existing.get(name)
                with ExitStack() as candidate:
                    override = Some(bpy.context.temp_override(collection=collection))
                    match call_operator(bpy.ops.collection.exporter_add, {"name": settings.handler}, override=override, accept=frozenset({"FINISHED"})):
                        case Error() as error:
                            return error
                        case Ok():
                            made = held[-1]
                    candidate.callback(held.remove, made)
                    if prior is not None and _operator_name(prior.export_properties) == _operator_name(made.export_properties):
                        return _configured(prior, settings, rollback).map(lambda _: None)
                    return commit(_configured(made, settings).map(lambda _: made), candidate, Some(rollback))

            def replaced(rows: tuple[bpy.types.CollectionExport | None, ...]) -> Outcome[None]:
                replacements = {name: row for name, row in zip(exporters, rows, strict=True) if row is not None}
                seq.iter(held.remove)(row for name, row in existing.items() if name in replacements or name not in exporters)
                seq.iter(lambda pair: setattr(pair[1], "name", pair[0]))(replacements.items())
                if not replacements:
                    collection.active_exporter_index = active
                return commit(Ok(None), rollback)

            return accumulated(storable_text(name_field, name).bind(lambda _: prepared(name, settings)) for name, settings in exporters.items()).bind(replaced)

    except (ReferenceError, RuntimeError, TypeError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, collection, error, member="exporters"))


def run_exporters(
    collection: bpy.types.Collection, name: str | None = None, /, *, view_layer: bpy.types.ViewLayer | None = None, hook: UsdHookFactory | None = None
) -> Outcome[Mapping[str, Mapping[str, tuple[Fault, ...]]]]:
    """Runs a collection's exporters in order up to the first fault, or the one of a name.

    `hook` translates the materials of USD ones, which then need a file of their own, as Blender names one only while it writes.

    Returns:
        What each exporter's file could not hold of the materials the hook translated, by exporter name and prim path, or the faults of the first that failed.
    """
    operator = bpy.ops.collection.exporter_export

    def exported(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, index: int) -> Outcome[tuple[str, Mapping[str, tuple[Fault, ...]]]]:
        item = collection.exporters[index]
        properties = item.export_properties

        def run() -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            return call_operator(operator, {"index": index}, override=Some(bpy.context.temp_override(collection=collection, scene=scene, view_layer=layer)))

        usd = properties is not None and _operator_name(properties) == operator_idname(bpy.ops.wm.usd_export)
        if usd and hook is not None and not item.filepath:
            return Error(Fault.of(Reason.ABSENT, item, member="filepath"))
        if properties is None or not usd or not item.filepath:
            return run().map(lambda _: (item.name, MappingProxyType({})))

        def staged(target: Path, changes: Mapping[str, bool]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            with ExitStack() as temporary:
                return edited(temporary, item, {"filepath": str(target)}).bind(lambda _: edited(temporary, properties, changes)).bind(lambda _: run())

        settings = {prop.identifier: getattr(properties, prop.identifier) for prop in rna_definition(properties).properties}
        return write_layer(Path(item.filepath), settings, staged, scene=scene, hook=hook).map(lambda losses: (item.name, losses))

    match range(len(collection.exporters)) if name is None else (collection.exporters.find(name),):
        case (-1,):
            return Error(Fault.of(Reason.ABSENT, collection, member=name))
        case indices:
            return scene_layer(view_layer).bind(lambda held: completed(map(partial(exported, *held), indices))).map(lambda rows: MappingProxyType(dict(rows)))


# --- [IMPORTERS]


def configure_importer(collection: bpy.types.Collection, settings: HandlerSettings, /, *, view_layer: bpy.types.ViewLayer | None = None, replace: bool = False) -> Outcome[bpy.types.CollectionImport]:
    """Sets the file a collection is filled from. `replace` lets another handler take over, which removes what the present one imported."""

    def within(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[bpy.types.CollectionImport]:
        def run(operator: OperatorFunction, owner: bpy.types.Collection, **options: OperatorValue) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            return call_operator(operator, options, override=Some(bpy.context.temp_override(collection=owner, scene=scene, view_layer=layer)))

        def configured(owner: bpy.types.Collection) -> Outcome[bpy.types.CollectionImport]:
            fresh = owner.importer is None
            with ExitStack() as rollback:

                def applied(item: bpy.types.CollectionImport) -> Outcome[bpy.types.CollectionImport]:
                    if fresh:
                        rollback.callback(lambda: unwrap(run(bpy.ops.collection.importer_remove, owner)))
                    return _configured(item, settings).map(lambda _: item)

                added = run(bpy.ops.collection.importer_add, owner, name=settings.handler)
                found = added.bind(lambda _: option.of_optional(owner.importer).to_result_with(lambda: Fault.of(Reason.ABSENT, owner, member="importer")))
                return commit(found.bind(applied), rollback)

        def replaced(_: Faults) -> Outcome[bpy.types.CollectionImport]:
            """Proves the settings on a collection of their own before the present importer goes."""
            with ExitStack() as temporary:
                candidate = bpy.data.collections.new(settings.handler)
                temporary.callback(bpy.data.collections.remove, candidate)
                return configured(candidate).bind(lambda _: run(bpy.ops.collection.importer_remove, collection)).bind(lambda _: configured(collection))

        operator = bpy_type(bpy.types.FileHandler, settings.handler).map(lambda handler: handler.bl_import_operator).default_value("")
        match collection.importer:
            case bpy.types.CollectionImport() as current if operator and _operator_name(current.import_properties) == operator:
                return _configured(current, settings).map(lambda _: current)
            case bpy.types.CollectionImport() if replace:
                return configured(collection).or_else_with(replaced)
            case _:
                return configured(collection)

    return scene_layer(view_layer).bind(lambda held: within(*held))


# --- [SETTINGS]


def _operator_name(properties: BpyStruct | None, /) -> str:
    return rna_definition(properties).identifier.replace("_OT_", ".").lower() if properties is not None else ""


def _configured(item: bpy.types.CollectionImport | bpy.types.CollectionExport, settings: HandlerSettings, scope: ExitStack | None = None, /) -> Outcome[None]:
    """Writes the operator's options, then the file, both or neither."""
    group = item.import_properties if isinstance(item, bpy.types.CollectionImport) else item.export_properties
    with ExitStack() as changes:
        found = option.of_optional(group).to_result_with(lambda: Fault.of(Reason.ABSENT, item, member=settings.handler))
        written = found.bind(lambda held: edited(changes, held, settings.properties)) if settings.properties else Ok(None)
        return commit(written.bind(lambda _: edited(changes, item, {"filepath": settings.filepath})), changes, option.of_optional(scope))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HandlerSettings", "configure_exporters", "configure_importer", "run_exporters"]
