"""Material designs in Properties, and MaterialX and USD in the menus that import and export files."""

from contextlib import ExitStack
from enum import Enum
from functools import partial
from itertools import chain
from typing import Annotated, Final

from bl_ui.properties_material import MATERIAL_MT_context_menu
from bl_ui.space_topbar import TOPBAR_MT_file_export, TOPBAR_MT_file_import
import bpy
from expression import Error

from rasm.addons.operators.file_browser import OpenFiles, SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.blend_files.interchange.files import export_collection, import_file
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.rna.enums import enum_items
from rasm.editors.interface.buttons import Button
from rasm.editors.interface.menus import Append
from rasm.materials.designs.rows import MATERIAL_PANEL
from rasm.materials.interchange.exports.usd_hook import export_hook
from rasm.materials.interchange.imports.materials import import_material
from rasm.materials.interchange.imports.usd_hook import import_hook
from rasm.materials.registration import MaterialRegistration
from rasm.materials.slots import ACTIVE_OBJECT, assign_material
from rasm.materials.texture_maps.imports import import_texture_set
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

_USD: Final = (".usd", ".usdc", ".usda", ".usdz")

# --- [TYPES] ----------------------------------------------------------------------------


class UsdShading(Enum):
    """Material networks of a USD file. MaterialX comes with the Preview Surface most viewers read."""

    NONE = False, False, False
    VIEWPORT = True, False, False
    PREVIEW = True, True, False
    MATERIALX = True, True, True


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


@Operator.of(MaterialDefinition, condition=ACTIVE_OBJECT, invoke=OpenFiles[MaterialDefinition](extensions=lambda _: (".mtlx",)), icon="IMPORT")
def import_materialx(call: Call[MaterialDefinition]) -> Outcome[OperatorResult]:
    """Opens a MaterialX surface, its textures and relief as editable nodes on the active object."""
    item = call.context.active_object
    if item is None:
        return Error(Fault.of(Reason.ABSENT, call.context, member="active_object"))
    data = item.evaluated_get(call.context.evaluated_depsgraph_get()).data
    charts = tuple(layer.name for layer in data.uv_layers) if isinstance(data, bpy.types.Mesh) else ()
    made = import_material(call.paths[0], call.addon.manifest.id, material_path=call.properties.material_path or None, uv_maps=charts)
    with ExitStack() as scope:
        return commit(build_id(made, lambda material: assign_material(scope, item, material)), scope).map(lambda _: Finished())


@Operator.of(invoke=OpenFiles(extensions=lambda _: _USD), icon="IMPORT")
def import_usd(call: Call) -> Outcome[OperatorResult]:
    """Imports USD geometry and turns supported MaterialX shading into editable Blender nodes."""
    layer = call.context.view_layer
    if layer is None:
        return Error(Fault.of(Reason.ABSENT, call.context, member="view layer"))
    hook = partial(import_hook, call.addon)
    results = tuple(import_file(bpy.ops.wm.usd_import, path, view_layer=layer, hook=hook, import_subdivision=True) for path in call.paths)
    imported = tuple(stage for result in results for stage in result.to_option().to_list())
    skipped = tuple(fault for stage in imported for faults in (*stage.translated.values(), *stage.untranslated.values()) for fault in faults)
    return Finished.of(results, reports=tuple(("INFO", f"{stage.path.name} imported {len(stage.translated)} editable materials") for stage in imported)).map(
        lambda done: Finished(reports=done.reports, skipped=(*done.skipped, *skipped))
    )


@Operator.of(StageExport, invoke=SaveFile[StageExport](extensions=lambda form: (form.extension,)), icon="EXPORT", options=frozenset())
def export_usd_collection(call: Call[StageExport]) -> Outcome[OperatorResult]:
    """Exports the current collection with named UVs, selected shading networks, and their texture dependencies."""
    context, form = call.context, call.properties
    if context.view_layer is None or context.collection is None:
        return Error(Fault.of(Reason.ABSENT, context, member="collection in a view layer"))
    materials, preview, materialx = UsdShading[form.shading].value
    exported = export_collection(
        bpy.ops.wm.usd_export,
        context.collection,
        call.paths[0],
        view_layer=context.view_layer,
        hook=export_hook,
        export_materials=materials,
        generate_preview_surface=preview,
        generate_materialx_network=materialx,
        rename_uvmaps=False,
        export_animation=form.export_animation,
        use_instancing=form.use_instancing,
        export_hair=form.export_hair,
    )
    return exported.map(lambda file: Finished(reports=Finished.wrote((file.path,)).reports, skipped=tuple(chain.from_iterable(file.translated.values()))))


# --- [COMPOSITION] ----------------------------------------------------------------------

declarations: Final = (
    MaterialRegistration(),
    MATERIAL_PANEL,
    Append(target=MATERIAL_MT_context_menu, items=(Button(import_texture_set, text="Import Texture Set..."), Button(import_materialx, text="Import MaterialX..."))),
    Append(target=TOPBAR_MT_file_import, items=(Button(import_materialx, text="MaterialX (.mtlx)"), Button(import_usd, text="USD with Editable Materials (.usd*)"))),
    Append(target=TOPBAR_MT_file_export, items=(Button(export_usd_collection, text="Collection as USD (.usd*)"),)),
)
