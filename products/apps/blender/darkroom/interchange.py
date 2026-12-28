"""Material designs in Properties, and MaterialX and USD in the menus that import and export files."""

from contextlib import ExitStack
from typing import Annotated, Final

from bl_ui.properties_material import MATERIAL_MT_context_menu
from bl_ui.space_topbar import TOPBAR_MT_file_export, TOPBAR_MT_file_import
import bpy
from expression import Error, Some

from rasm.addons.commands.calls import Call
from rasm.addons.commands.file_browser import Open, Save
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done, tallied
from rasm.blend_files.interchange.collections import usd_exported
from rasm.blend_files.interchange.usd import usd_imported, UsdShading
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.rna.enums import enum_items
from rasm.editors.interface.buttons import Button
from rasm.editors.interface.menus import Append
from rasm.materials.designs.rows import MATERIAL_PANEL
from rasm.materials.exchange.exports.usd_hook import export_hook
from rasm.materials.exchange.imports.materials import import_material
from rasm.materials.exchange.imports.usd_hook import import_hook
from rasm.materials.registration import MaterialRegistration
from rasm.materials.slots import ACTIVE_OBJECT, assign_material
from rasm.materials.texture_maps.imports import import_texture_set
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

_USD: Final = (".usd", ".usdc", ".usda", ".usdz")

# --- [TYPES] ----------------------------------------------------------------------------


class StageExport(bpy.types.PropertyGroup):
    """USD layer format, material networks and geometry exported from the active collection."""

    extension: Annotated[str, bpy.props.EnumProperty(name="Format", items=enum_items((suffix, suffix[1:].upper(), "") for suffix in _USD))]
    shading: Annotated[str, bpy.props.EnumProperty(name="Materials", items=enum_items(UsdShading), default=UsdShading.MATERIALX.name)]
    export_animation: Annotated[bool, bpy.props.BoolProperty(name="Animation")]
    use_instancing: Annotated[bool, bpy.props.BoolProperty(name="Preserve Instances", default=True)]
    export_hair: Annotated[bool, bpy.props.BoolProperty(name="Hair", default=True)]


class MaterialDefinition(bpy.types.PropertyGroup):
    """Optional material path within a document with several definitions."""

    material_path: Annotated[str, bpy.props.StringProperty(name="Material", description="Material name or path, blank for a single material", options={"SKIP_SAVE"})]


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(MaterialDefinition, condition=Some(ACTIVE_OBJECT), invoke=Some(Open[MaterialDefinition](extensions=lambda _: (".mtlx",))), icon=Some("IMPORT"))
def import_materialx(call: Call[MaterialDefinition]) -> Outcome[Answer]:
    """Opens a MaterialX surface, its textures and relief as editable nodes on the active object."""
    item = call.context.active_object
    if item is None:
        return Error(Fault.of(Reason.ABSENT, call.context, member="active_object"))
    data = item.evaluated_get(call.context.evaluated_depsgraph_get()).data
    charts = tuple(layer.name for layer in data.uv_layers) if isinstance(data, bpy.types.Mesh) else ()
    made = import_material(call.paths[0], call.identity.manifest.id, material_path=call.properties.material_path or None, uv_maps=charts)
    with ExitStack() as scope:
        return commit(build_id(made, lambda material: assign_material(scope, item, material)), scope).map(lambda _: Done())


@Operator.of(Empty, invoke=Some(Open[Empty](extensions=lambda _: _USD)), icon=Some("IMPORT"))
def import_usd(call: Call[Empty]) -> Outcome[Answer]:
    """Imports USD geometry and turns supported MaterialX shading into editable Blender nodes."""
    scene, layer = call.context.scene, call.context.view_layer
    if scene is None or layer is None:
        return Error(Fault.of(Reason.ABSENT, call.context, member="scene view layer"))
    results = tuple(usd_imported(path, call.identity, scene=scene, view_layer=layer, hook=import_hook, import_subdivision=True) for path in call.paths)
    imported = tuple(stage for result in results for stage in result.to_option().to_list())
    skipped = tuple(fault for stage in imported for faults in stage.fallbacks.values() for fault in faults)
    return tallied(results, tuple(("INFO", f"{stage.path.name} imported {len(stage.editable)} editable materials") for stage in imported)).map(
        lambda done: Done(notes=done.notes, skipped=(*done.skipped, *skipped))
    )


@Operator.of(StageExport, invoke=Some(Save[StageExport](extensions=lambda form: (form.extension,))), icon=Some("EXPORT"), options=frozenset())
def export_usd_collection(call: Call[StageExport]) -> Outcome[Answer]:
    """Exports the current collection with named UVs, selected shading networks, and their texture dependencies."""
    context, form = call.context, call.properties
    if context.scene is None or context.view_layer is None or context.collection is None:
        return Error(Fault.of(Reason.ABSENT, context, member="collection in a scene view layer"))
    return usd_exported(
        context.collection,
        call.paths[0],
        scene=context.scene,
        view_layer=context.view_layer,
        hook=export_hook,
        shading=UsdShading[form.shading],
        export_animation=form.export_animation,
        use_instancing=form.use_instancing,
        export_hair=form.export_hair,
    ).map(lambda path: Done.wrote((path,)))


# --- [COMPOSITION] ----------------------------------------------------------------------

rows: Final = (
    MaterialRegistration(),
    MATERIAL_PANEL,
    Append(target=MATERIAL_MT_context_menu, items=(Button(import_texture_set, text="Import Texture Set..."), Button(import_materialx, text="Import MaterialX..."))),
    Append(target=TOPBAR_MT_file_import, items=(Button(import_materialx, text="MaterialX (.mtlx)"), Button(import_usd, text="USD with Editable Materials (.usd*)"))),
    Append(target=TOPBAR_MT_file_export, items=(Button(export_usd_collection, text="Collection as USD (.usd*)"),)),
)
