"""File handlers (`Importer` and `Interchange`), collection importers and exporters, export references, and scene length parsing."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import starmap
from pathlib import Path
from types import MappingProxyType
from typing import Literal, TYPE_CHECKING

import bpy
from bpy_extras.io_utils import path_reference, poll_file_object_drop
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records import accumulated, Fault, files_copied, label, Outcome, paired, Reason

from ..commands.operators import called, Operation, Operator, Setting
from ..data.ids.ownership import retained, tracked
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.descriptors import Descriptor, Value
from ..data.rna.paths import rna_definition, subclass
from ..data.rna.properties import length_scale
from ..data.rna.snapshots import assigned
from ..errors import HostReason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


class Importer[I: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Blender 5.4 `FileHandler` importer supporting single/multi-file drag-and-drop and collection import."""

    key: Key
    extensions: tuple[str, ...]
    operator: Operator[I]
    drop: Callable[[bpy.types.Context], bool] = poll_file_object_drop
    collection_import: bool = False
    title: Option[str] = NOTHING

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Registers the import operator and its `FileHandler` with `bl_import_operator`, `poll_drop`, and `bl_collection_import_enabled`."""
        name = identity.name(bpy.types.FileHandler, self.key)
        kind: type[bpy.types.FileHandler] = type(
            name,
            (bpy.types.FileHandler,),
            {
                "bl_idname": name,
                "bl_label": self.title.default_with(lambda: label(self.key)),
                "bl_file_extensions": ";".join(self.extensions),
                "bl_import_operator": identity.name(bpy.types.Operator, self.operator.key),
                "bl_collection_import_enabled": self.collection_import,
                "poll_drop": classmethod(lambda _cls, context: self.drop(context)),
            },
        )
        return (self.operator, kind)


class Interchange[I: bpy.types.PropertyGroup, E: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Combined Blender 5.4 `FileHandler` registered with import and/or export operators."""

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


class References(msgspec.Struct, frozen=True, kw_only=True):
    """Export path mode and optional destination subfolder for copied external files."""

    mode: Literal["AUTO", "ABSOLUTE", "RELATIVE", "MATCH", "STRIP", "COPY"] | None = None
    subfolder: str | None = None

    def path(self, filepath: str, destination: Path, library: Option[bpy.types.Library] = NOTHING) -> Outcome[str]:
        """Copies referenced files, returning export path."""
        copies: set[tuple[str, str]] = set()
        reference = path_reference(
            filepath,
            bpy.path.abspath("//"),
            str(destination),
            copy_set=copies,
            library=library.to_optional(),
            **option.of_optional(self.mode).map(lambda mode: {"mode": mode}).default_value({}),
            **option.of_optional(self.subfolder).map(lambda folder: {"copy_subdir": folder}).default_value({}),
        )
        return files_copied((Path(source), Path(target)) for source, target in copies).map(lambda _: reference)


class Exporter(msgspec.Struct, frozen=True, kw_only=True):
    """Collection exporter over a `FileHandler` `bl_idname`."""

    handler: str
    path: str
    values: Mapping[str, Value] = MappingProxyType({})


class CollectionImporter(msgspec.Struct, frozen=True, kw_only=True):
    """Blender 5.4 collection importer configuration targeting `Collection.importer`."""

    handler: str
    path: str
    values: Mapping[str, Value] = MappingProxyType({})


# --- [OPERATIONS] -----------------------------------------------------------------------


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


def reconciled(collection: bpy.types.Collection, exporters: Mapping[str, Exporter]) -> Outcome[None]:
    """Reconciles collection exporters by name, removing created exporters if any write refuses."""
    held = collection.exporters
    existing = dict(held.items())
    request = f"{collection!r}.exporters"

    with ExitStack() as cleanup:

        def made(name: str, handler: str) -> Outcome[bpy.types.CollectionExport]:
            try:
                item = held.new(type=handler, name=name)  # ty: ignore[invalid-argument-type]
            except (ReferenceError, RuntimeError, TypeError) as error:
                return Error(Fault.of(HostReason.REFUSED, request, error))
            return tracked(cleanup, held.remove, Ok(item))

        def placed(name: str, exporter: Exporter) -> Outcome[None]:
            def filled(item: bpy.types.CollectionExport) -> Outcome[None]:
                return paired(
                    assigned(item, {("filepath",): exporter.path}),
                    option
                    .of_optional(item.export_properties)
                    .map(lambda properties: assigned(properties, {(key,): value for key, value in exporter.values.items()}))
                    .default_with(lambda: Error(Fault.of(Reason.ABSENT, item, member="export_properties"))),
                ).map(lambda _: None)

            def replaced() -> Outcome[bpy.types.CollectionExport]:
                seq.iter(held.remove)(option.of_optional(existing.get(name)).to_list())
                return made(name, exporter.handler)

            def current(item: bpy.types.CollectionExport) -> bool:
                wanted = subclass(bpy.types.FileHandler, exporter.handler).to_option().map(lambda handler: handler.bl_export_operator)
                return option.of_optional(item.export_properties).map(lambda properties: rna_definition(properties).identifier.replace("_OT_", ".").lower()) == wanted

            return (
                Descriptor
                .resolve(bpy.types.CollectionExport, ("name",), bpy.types.StringProperty)
                .bind(lambda field: Descriptor.validated(field.prop, name))
                .bind(lambda _: option.of_optional(existing.get(name)).filter(current).map(Ok).default_with(replaced).bind(filled))
            )

        def completed(_: tuple[None, ...]) -> Outcome[None]:
            return retained(
                accumulated(catch(held.remove, exception=RuntimeError)(item).map_error(partial(Fault.of, HostReason.REFUSED, request)) for name, item in existing.items() if name not in exporters),
                cleanup,
            ).map(lambda _: None)

        return accumulated(starmap(placed, exporters.items())).bind(completed)


def reconciled_importer(collection: bpy.types.Collection, importer: CollectionImporter, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer) -> Outcome[bpy.types.CollectionImport]:
    """Configures a Blender 5.4 `Collection.importer` over `handler`, replacing any mismatched importer before writing `filepath` and `import_properties`."""
    override = Some(bpy.context.temp_override(collection=collection, scene=scene, view_layer=view_layer))
    wanted = subclass(bpy.types.FileHandler, importer.handler).to_option().map(lambda handler: handler.bl_import_operator)

    def matches(item: bpy.types.CollectionImport) -> bool:
        return option.of_optional(item.import_properties).map(lambda properties: rna_definition(properties).identifier.replace("_OT_", ".").lower()) == wanted

    def added() -> Outcome[bpy.types.CollectionImport]:
        return called(bpy.ops.collection.importer_add, {"name": importer.handler, "filepath": importer.path}, override=override).bind(
            lambda _: option.of_optional(collection.importer).to_result_with(lambda: Fault.of(Reason.ABSENT, collection, member="importer"))
        )

    def configured_item(item: bpy.types.CollectionImport) -> Outcome[bpy.types.CollectionImport]:
        writes = assigned(item, {("filepath",): importer.path})
        props = (
            option.of_optional(item.import_properties).map(lambda properties: assigned(properties, {(key,): value for key, value in importer.values.items()})).default_value(Ok(None))
            if importer.values
            else Ok(None)
        )
        return paired(writes, props).map(lambda _: item)

    match collection.importer:
        case bpy.types.CollectionImport() as existing if matches(existing):
            ensured: Outcome[bpy.types.CollectionImport] = Ok(existing)
        case bpy.types.CollectionImport():
            ensured = called(bpy.ops.collection.importer_remove, {}, override=override).bind(lambda _: added())
        case None:
            ensured = added()
    return ensured.bind(configured_item)


def exported(operator: Operation, collection: bpy.types.Collection, path: Path, /, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, **params: Setting) -> Outcome[Path]:
    """Exports collection through an exporter operator and its keywords under the scene and view layer context."""
    return called(operator, {"filepath": str(path), "collection": collection.name, **params}, override=Some(bpy.context.temp_override(scene=scene, view_layer=view_layer))).map(lambda _: path)


def configured(collection: bpy.types.Collection, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, exporter: Option[str] = NOTHING) -> Outcome[None]:
    """Runs the collection's configured exporters through `collection.export_all`, or one named exporter."""
    override = Some(bpy.context.temp_override(collection=collection, scene=scene, view_layer=view_layer))
    return (
        exporter
        .map(
            lambda name: (
                Ok(collection.exporters.find(name))
                .filter_with(lambda index: index >= 0, lambda _: Fault.of(Reason.ABSENT, f"{collection!r}.exporters", member=name))
                .bind(lambda index: called(bpy.ops.collection.exporter_export, {"index": index}, override=override))
            )
        )
        .default_with(lambda: called(bpy.ops.collection.export_all, {}, override=override))
        .map(lambda _: None)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CollectionImporter", "Exporter", "Importer", "Interchange", "References", "configured", "dropped_in", "exported", "length", "reconciled", "reconciled_importer"]
