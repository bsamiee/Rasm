"""Importing files and exporting collections through any of Blender's importers and exporters."""

from collections.abc import Mapping
from contextlib import ExitStack
from pathlib import Path
from types import MappingProxyType
from typing import TYPE_CHECKING

import bpy
from expression import Error, Ok, Some
import msgspec

from rasm.blend_files.interchange.usd import register_hook, translated, untranslated, UsdHookFactory, write_layer
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.operators import call_operator, operator_idname, operator_type, OperatorFunction, OperatorValue
from rasm.datablocks.rna.structs import context_member, owning_id
from rasm.records.faults import Fault, Faults, Outcome, Reason
from rasm.records.files import make_folder

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class ExportedFile(msgspec.Struct, frozen=True, kw_only=True):
    """File written, with what it could not hold of each material a USD hook translated, by prim path."""

    path: Path
    translated: Mapping[str, tuple[Fault, ...]] = MappingProxyType({})


class ImportedFile(msgspec.Struct, frozen=True, kw_only=True):
    """Data-blocks a file became.

    A USD hook adds its materials by prim path: `translated` holds what Blender could not hold of each it made editable, `untranslated` the faults of each left to Blender's importer.
    """

    path: Path
    blocks: tuple[bpy.types.ID, ...]
    translated: Mapping[str, tuple[Fault, ...]] = MappingProxyType({})
    untranslated: Mapping[str, Faults] = MappingProxyType({})


# --- [OPERATIONS] -----------------------------------------------------------------------


def export_collection(
    operator: OperatorFunction, collection: bpy.types.Collection, path: Path, /, *, view_layer: bpy.types.ViewLayer | None = None, hook: UsdHookFactory | None = None, **options: OperatorValue
) -> Outcome[ExportedFile]:
    """Exports a collection with an export operator that takes a `collection`, under the operator's own options.

    Args:
        operator: Exporter of the format (`bpy.ops.wm.usd_export`, `bpy.ops.export_scene.gltf`).
        collection: Collection to export. A scene's own collection exports the whole scene.
        path: File to write, its folder created. A USD layer replaces it only once its materials, textures and referenced layers are written.
        view_layer: View layer to evaluate, the context's by default.
        hook: Translation of materials for USD. Blender's own networks are written without one.
        **options: Options of the operator.

    Returns:
        The file, or the faults of the exporter and of each material the hook refused, the file at `path` left as it was for USD.
    """
    usd = operator_idname(operator) == operator_idname(bpy.ops.wm.usd_export)

    def exported(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[ExportedFile]:
        values: dict[str, OperatorValue] = {"collection": "" if collection == scene.collection else collection.name, **options}

        def run(target: Path, changes: Mapping[str, bool]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            return call_operator(operator, {**values, **changes, "filepath": str(target)}, override=Some(bpy.context.temp_override(scene=scene, view_layer=layer)))

        if usd:
            return operator_settings(operator, options).bind(lambda settings: write_layer(path, settings, run, scene=scene, hook=hook)).map(lambda losses: ExportedFile(path=path, translated=losses))
        target = Path(bpy.path.abspath(str(path)))
        return make_folder(target.parent).bind(lambda _: run(target, {})).map(lambda _: ExportedFile(path=path))

    return _hooked_operator(operator, hook, usd=usd).bind(lambda _: scene_layer(view_layer)).bind(lambda held: exported(*held))


def import_file(operator: OperatorFunction, path: Path, /, *, view_layer: bpy.types.ViewLayer | None = None, hook: UsdHookFactory | None = None, **options: OperatorValue) -> Outcome[ImportedFile]:
    """Imports a file with an import operator under the operator's own options, removing what a failed import created.

    Args:
        operator: Importer of the format (`bpy.ops.wm.usd_import`, `bpy.ops.import_scene.gltf`).
        path: File to read.
        view_layer: View layer whose active collection takes the objects, the context's by default.
        hook: Translation of USD materials. Blender's importer reads each one it leaves.
        **options: Options of the operator.

    Returns:
        The data-blocks created and what became of the materials, or the importer's faults.
    """
    reports: dict[str, Outcome[tuple[Fault, ...]]] = {}
    before = frozenset(bpy.data.all_ids)

    def imported(settings: Mapping[str, object], scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        with ExitStack() as scope:
            ready = register_hook(scope, hook, scene, settings, reports.__setitem__) if hook is not None and settings["import_materials"] else Ok(None)
            return ready.bind(lambda _: call_operator(operator, {**options, "filepath": str(path)}, override=Some(bpy.context.temp_override(scene=scene, view_layer=layer))))

    usd = operator_idname(operator) == operator_idname(bpy.ops.wm.usd_import)
    ready = _hooked_operator(operator, hook, usd=usd).bind(lambda _: scene_layer(view_layer))
    answer = ready.bind(lambda held: operator_settings(operator, options).bind(lambda settings: imported(settings, *held)))
    created = tuple(block for block in bpy.data.all_ids if block not in before)
    match answer:
        case Error(faults):
            return Error((*faults, *remove_ids(created).swap().default_value(())))
        case _:
            return Ok(ImportedFile(path=path, blocks=created, translated=translated(reports), untranslated=untranslated(reports)))


# --- [CONTEXT]


def scene_layer(view_layer: bpy.types.ViewLayer | None, /) -> Outcome[tuple[bpy.types.Scene, bpy.types.ViewLayer]]:
    """Returns a view layer, the context's when none is given, after the scene holding it."""
    held = Ok(view_layer) if view_layer is not None else context_member(bpy.context, bpy.types.ViewLayer)
    return held.bind(lambda layer: owning_id(layer, bpy.types.Scene).to_result_with(lambda: Fault.of(Reason.ABSENT, layer, member="scene")).map(lambda scene: (scene, layer)))


def operator_settings(operator: OperatorFunction, options: Mapping[str, OperatorValue], /) -> Outcome[Mapping[str, object]]:
    """Returns every setting an operator runs with, its own defaults under the options given."""
    return operator_type(operator).map(lambda definition: {prop.identifier: options.get(prop.identifier, getattr(prop, "default", None)) for prop in definition.properties})


def _hooked_operator(operator: OperatorFunction, hook: UsdHookFactory | None, /, *, usd: bool) -> Outcome[None]:
    return Ok(None) if usd or hook is None else Error(Fault.of(Reason.OUTSIDE, "hook", operator_idname(operator), member="USD operator"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ExportedFile", "ImportedFile", "export_collection", "import_file"]
