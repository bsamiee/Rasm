"""Importers and exporters a collection stores in the file."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from pathlib import Path
from types import MappingProxyType

import bpy
from expression import Error, Ok, option
from expression.collections import seq
import msgspec

from rasm.blend_files.interchange.files import ExportedFile, scene_layer, write_export
from rasm.blend_files.interchange.usd import UsdHookFactory
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator, operator_idname, OperatorFunction, OperatorValue
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.limits import storable_text
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, completed, Fault, Faults, Outcome, Reason
from rasm.records.transactions import commit, unwrap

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
    name_field = Descriptor.of(bpy.types.CollectionExport, "name", bpy.types.StringProperty).prop

    try:
        with ExitStack() as rollback:
            active = collection.active_exporter_index
            rollback.callback(setattr, collection, "active_exporter_index", active)

            def prepared(name: str, settings: HandlerSettings) -> Outcome[bpy.types.CollectionExport | None]:
                prior = existing.get(name)
                with ExitStack() as candidate:
                    override = bpy.context.temp_override(collection=collection)
                    match call_operator(bpy.ops.collection.exporter_add, {"name": settings.handler}, override=override, accept=frozenset({"FINISHED"})):
                        case Error() as error:
                            return error
                        case Ok():
                            made = held[-1]
                    candidate.callback(held.remove, made)
                    if prior is not None and _operator_name(prior.export_properties) == _operator_name(made.export_properties):
                        return _configured(prior, settings, rollback).map(lambda _: None)
                    return commit(_configured(made, settings).map(lambda _: made), candidate, rollback)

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
) -> Outcome[Mapping[str, ExportedFile]]:
    """Runs a collection's exporters in order up to the first fault, or the one of a name.

    Each file takes its place once all of its export is written. An exporter without a file of its own writes where Blender names one, as Blender does.

    Args:
        collection: Collection holding the exporters.
        name: Exporter to run alone.
        view_layer: View layer to evaluate, the context's by default.
        hook: Translation of the materials of USD ones, which then need a file of their own, as Blender names one only while it writes.

    Returns:
        What each exporter wrote, by its name, or the faults of the first that failed.
    """

    def exported(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, index: int) -> Outcome[tuple[str, ExportedFile]]:
        item = collection.exporters[index]
        properties, label, filepath = item.export_properties, item.name, item.filepath
        operator = _operator_name(properties)
        if properties is None or (not filepath and hook is not None and operator == operator_idname(bpy.ops.wm.usd_export)):
            return Error(Fault.of(Reason.ABSENT, item, member="filepath" if properties is not None else "export_properties"))

        def run(target: Path, changes: Mapping[str, bool]) -> Outcome[object]:
            with ExitStack() as temporary:
                placed = write(item, {"filepath": str(target)}, scope=temporary).bind(lambda _: write(properties, changes, scope=temporary)) if filepath else Ok({})
                override = bpy.context.temp_override(collection=collection, scene=scene, view_layer=layer)
                return placed.bind(lambda _: call_operator(bpy.ops.collection.exporter_export, {"index": index}, override=override))

        settings = {prop.identifier: getattr(properties, prop.identifier) for prop in rna_definition(properties).properties}
        return write_export(operator, Path(filepath) if filepath else None, settings, run, scene=scene, objects=collection.all_objects, hook=hook).map(lambda file: (label, file))

    match range(len(collection.exporters)) if name is None else (collection.exporters.find(name),):
        case (-1,):
            return Error(Fault.of(Reason.ABSENT, collection, member=name))
        case indices:
            return scene_layer(view_layer).bind(lambda held: completed(map(partial(exported, *held), indices))).map(lambda rows: MappingProxyType(dict(rows)))


# --- [IMPORTERS]


def configure_importer(collection: bpy.types.Collection, settings: HandlerSettings, /, *, view_layer: bpy.types.ViewLayer | None = None, replace: bool = False) -> Outcome[bpy.types.CollectionImport]:
    """Sets the file a collection is filled from. `replace` lets another handler take over, which removes what the present one imported."""

    def within(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[bpy.types.CollectionImport]:
        def run(operator: OperatorFunction, owner: bpy.types.Collection, **options: OperatorValue) -> Outcome[object]:
            return call_operator(operator, options, override=bpy.context.temp_override(collection=owner, scene=scene, view_layer=layer))

        def configured(owner: bpy.types.Collection) -> Outcome[bpy.types.CollectionImport]:
            """Adds the importer, which Blender leaves as it is on a collection holding one of that handler."""
            with ExitStack() as rollback:
                if owner.importer is None:
                    rollback.callback(lambda: unwrap(run(bpy.ops.collection.importer_remove, owner)) if owner.importer is not None else None)
                added = run(bpy.ops.collection.importer_add, owner, name=settings.handler)
                found = added.bind(lambda _: option.of_optional(owner.importer).to_result_with(lambda: Fault.of(Reason.ABSENT, owner, member="importer")))
                return commit(found.bind(lambda item: _configured(item, settings).map(lambda _: item)), rollback)

        def replaced(_: Faults) -> Outcome[bpy.types.CollectionImport]:
            """Proves the settings on a collection of their own before the present importer goes."""
            with ExitStack() as temporary:
                candidate = bpy.data.collections.new(settings.handler)
                temporary.callback(bpy.data.collections.remove, candidate)
                return configured(candidate).bind(lambda _: run(bpy.ops.collection.importer_remove, collection)).bind(lambda _: configured(collection))

        return configured(collection).or_else_with(replaced) if replace and collection.importer is not None else configured(collection)

    return scene_layer(view_layer).bind(lambda held: within(*held))


# --- [SETTINGS]


def _operator_name(properties: BpyStruct | None, /) -> str:
    return rna_definition(properties).identifier.replace("_OT_", ".").lower() if properties is not None else ""


def _configured(item: bpy.types.CollectionImport | bpy.types.CollectionExport, settings: HandlerSettings, scope: ExitStack | None = None, /) -> Outcome[None]:
    """Writes the operator's options, then the file, both or neither."""
    group = item.import_properties if isinstance(item, bpy.types.CollectionImport) else item.export_properties
    with ExitStack() as changes:
        found = option.of_optional(group).to_result_with(lambda: Fault.of(Reason.ABSENT, item, member=settings.handler))
        written = found.bind(lambda held: write(held, settings.properties, scope=changes)) if settings.properties else Ok(None)
        return commit(written.bind(lambda _: write(item, {"filepath": settings.filepath}, scope=changes)), changes, scope)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HandlerSettings", "configure_exporters", "configure_importer", "run_exporters"]
