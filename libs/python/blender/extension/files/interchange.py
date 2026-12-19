"""File handlers, collection import and export, and external file references."""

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
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import label
from rasm.records.stores import files_copied

from ..commands.native import called, Operation, Setting
from ..commands.operators import Operator
from ..data.ids.ownership import retained, tracked
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.descriptors import Descriptor, Value
from ..data.rna.paths import rna_definition, Struct, subclass
from ..data.rna.properties import length_scale
from ..data.rna.snapshots import assigned
from ..errors import HostReason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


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


class CollectionFile(msgspec.Struct, frozen=True, kw_only=True):
    """File and operator settings for a collection import or export through its file handler."""

    handler: str
    path: str
    values: Mapping[str, Value] = MappingProxyType({})

    def applied(self, item: bpy.types.CollectionImport | bpy.types.CollectionExport, /) -> Outcome[None]:
        """Writes the collection file path and its operator settings."""
        settings = item.import_properties if isinstance(item, bpy.types.CollectionImport) else item.export_properties
        properties = (
            option
            .of_optional(settings)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, item, member=self.handler))
            .bind(lambda group: assigned(group, {(key,): value for key, value in self.values.items()}))
            if self.values
            else Ok(None)
        )
        return properties.bind(lambda _: assigned(item, {("filepath",): self.path}))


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


def operator_id(properties: Struct | None, /) -> str:
    return rna_definition(properties).identifier.replace("_OT_", ".").lower() if properties is not None else ""


def exporters_configured(collection: bpy.types.Collection, exporters: Mapping[str, CollectionFile]) -> Outcome[None]:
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

        def placed(name: str, exporter: CollectionFile) -> Outcome[None]:
            def updated() -> Outcome[None]:
                prior = existing.get(name)
                operator = subclass(bpy.types.FileHandler, exporter.handler).map(lambda handler: handler.bl_export_operator).default_value("")
                match prior:
                    case bpy.types.CollectionExport() as item if operator and operator_id(item.export_properties) == operator:
                        return exporter.applied(item)
                    case _:
                        return made(name, exporter.handler).bind(
                            lambda item: (
                                exporter
                                .applied(item)
                                .bind(lambda _: catch(held.remove, exception=RuntimeError)(prior).map_error(partial(Fault.of, HostReason.REFUSED, request)) if prior is not None else Ok(None))
                                .bind(lambda _: assigned(item, {("name",): name}))
                            )
                        )

            return Descriptor.resolve(bpy.types.CollectionExport, ("name",), bpy.types.StringProperty).bind(lambda field: Descriptor.validated(field.prop, name)).bind(lambda _: updated())

        def completed(_: tuple[None, ...]) -> Outcome[None]:
            return retained(
                accumulated(catch(held.remove, exception=RuntimeError)(item).map_error(partial(Fault.of, HostReason.REFUSED, request)) for name, item in existing.items() if name not in exporters),
                cleanup,
            ).map(lambda _: None)

        return accumulated(starmap(placed, exporters.items())).bind(completed)


def importer_configured(collection: bpy.types.Collection, importer: CollectionFile, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer) -> Outcome[bpy.types.CollectionImport]:
    """Configures a Blender 5.4 `Collection.importer` over `handler`, replacing any mismatched importer before writing `filepath` and `import_properties`."""
    override = Some(bpy.context.temp_override(collection=collection, scene=scene, view_layer=view_layer))

    def added() -> Outcome[bpy.types.CollectionImport]:
        return called(bpy.ops.collection.importer_add, {"name": importer.handler, "filepath": importer.path}, override=override).bind(
            lambda _: option.of_optional(collection.importer).to_result_with(lambda: Fault.of(Reason.ABSENT, collection, member="importer"))
        )

    def ensured() -> Outcome[bpy.types.CollectionImport]:
        operator = subclass(bpy.types.FileHandler, importer.handler).map(lambda handler: handler.bl_import_operator).default_value("")
        match collection.importer:
            case bpy.types.CollectionImport() as existing if operator and operator_id(existing.import_properties) == operator:
                return Ok(existing)
            case bpy.types.CollectionImport():
                return called(bpy.ops.collection.importer_remove, {}, override=override).bind(lambda _: added())
            case None:
                return added()

    return ensured().bind(lambda item: importer.applied(item).map(lambda _: item))


def exported(operator: Operation, collection: bpy.types.Collection, path: Path, /, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, **params: Setting) -> Outcome[Path]:
    """Exports collection through an exporter operator and its keywords under the scene and view layer context."""
    return called(operator, {"filepath": str(path), "collection": collection.name, **params}, override=Some(bpy.context.temp_override(scene=scene, view_layer=view_layer))).map(lambda _: path)


def exporters_run(collection: bpy.types.Collection, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, exporter: Option[str] = NOTHING) -> Outcome[None]:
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

__all__ = ["CollectionFile", "Interchange", "References", "dropped_in", "exported", "exporters_configured", "exporters_run", "importer_configured", "length"]
