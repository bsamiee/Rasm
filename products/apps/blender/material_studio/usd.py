"""USD in the menus that import and export files, its materials editable on both sides."""

from enum import auto, IntEnum
from functools import partial
from itertools import chain
from typing import Annotated, Final

from bl_ui.space_topbar import TOPBAR_MT_file_export, TOPBAR_MT_file_import
import bpy
from expression import Error

from rasm.addons.layout.buttons import Button
from rasm.addons.menus import Append
from rasm.addons.operators.files import OpenFiles, SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.blend_files.interchange.files import export_collection, ExportedFile, import_file
from rasm.datablocks.rna.enums import enum_items
from rasm.materials.interchange.stages import export_hook, import_hook
from rasm.records.faults import Outcome, present

# --- [VALUES] ---------------------------------------------------------------------------

_USD: Final = (".usd", ".usdc", ".usda", ".usdz")

# --- [TYPES] ----------------------------------------------------------------------------


class UsdShading(IntEnum):
    """Material networks of a USD file. MaterialX comes with the Preview Surface most viewers read."""

    NONE = auto()
    VIEWPORT = auto()
    PREVIEW = auto()
    MATERIALX = auto()


class StageExport(bpy.types.PropertyGroup):
    """USD layer format, material networks and geometry exported from the active collection."""

    extension: Annotated[str, bpy.props.EnumProperty(name="Format", items=enum_items((suffix, suffix[1:].upper(), "") for suffix in _USD))]
    shading: Annotated[str, bpy.props.EnumProperty(name="Materials", items=enum_items(UsdShading), default=UsdShading.MATERIALX.name)]
    export_animation: Annotated[bool, bpy.props.BoolProperty(name="Animation")]
    use_instancing: Annotated[bool, bpy.props.BoolProperty(name="Preserve Instances", default=True)]
    export_hair: Annotated[bool, bpy.props.BoolProperty(name="Hair", default=True)]


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(invoke=OpenFiles(extensions=_USD), icon="IMPORT", label="Import USD")
def import_usd(call: Call) -> Outcome[OperatorResult]:
    """Imports USD geometry and turns supported MaterialX shading into editable Blender nodes."""
    hook, layer = partial(import_hook, call.addon), call.context.view_layer
    results = tuple(import_file(bpy.ops.wm.usd_import, path, view_layer=layer, hook=hook, import_subdivision=True) for path in call.paths)
    imported = tuple(stage for result in results for stage in result.to_option().to_list())
    lost = (Error((fault,)) for stage in imported for faults in (*stage.translated.values(), *stage.untranslated.values()) for fault in faults)
    reports = ((("INFO", f"{stage.path.name} imported {len(stage.translated)} editable materials"), *(("WARNING", text) for text in stage.warnings)) for stage in imported)
    return Finished.of((*results, *lost), reports=tuple(chain.from_iterable(reports)))


@Operator.of(StageExport, invoke=SaveFile[StageExport](extensions=lambda form: (form.extension,)), icon="EXPORT", options=frozenset(), label="Export USD Collection")
def export_usd_collection(call: Call[StageExport]) -> Outcome[OperatorResult]:
    """Exports the current collection with named UVs, selected shading networks, and their texture dependencies."""
    form = call.properties
    shading = UsdShading[form.shading]

    def exported(collection: bpy.types.Collection, /) -> Outcome[ExportedFile]:
        return export_collection(
            bpy.ops.wm.usd_export,
            collection,
            call.paths[0],
            view_layer=call.context.view_layer,
            hook=export_hook,
            export_materials=shading >= UsdShading.VIEWPORT,
            generate_preview_surface=shading >= UsdShading.PREVIEW,
            generate_materialx_network=shading >= UsdShading.MATERIALX,
            rename_uvmaps=False,
            export_animation=form.export_animation,
            use_instancing=form.use_instancing,
            export_hair=form.export_hair,
        )

    def finished(file: ExportedFile, /) -> OperatorResult:
        warned = tuple(("WARNING", text) for text in file.warnings)
        return Finished(reports=(*Finished.wrote((file.path,)).reports, *warned), skipped=tuple(chain.from_iterable(file.translated.values())))

    return present("The view layer", "active collection", call.context.collection).bind(exported).map(finished)


# --- [COMPOSITION] ----------------------------------------------------------------------

declarations: Final = (
    Append(target=TOPBAR_MT_file_import, items=(Button(import_usd, text="USD with Editable Materials (.usd*)"),)),
    Append(target=TOPBAR_MT_file_export, items=(Button(export_usd_collection, text="Collection as USD (.usd*)"),)),
)
