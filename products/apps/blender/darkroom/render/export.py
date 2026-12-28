"""Files Darkroom writes from a finished render, and what it adds to Blender's output settings."""

from collections.abc import Iterable
from functools import lru_cache
from pathlib import Path
from typing import Final

from bl_ui.properties_freestyle import VIEWLAYER_PT_freestyle
from bl_ui.properties_output import RENDER_PT_output
from bl_ui.properties_view_layer import VIEWLAYER_PT_layer, VIEWLAYER_PT_layer_passes
from bl_ui.space_image import IMAGE_MT_image
from bl_ui.space_node import NODE_MT_node
from bl_ui.space_view3d import VIEW3D_MT_object_context_menu
import bpy
from cycles.ui import CYCLES_RENDER_PT_bake, CYCLES_RENDER_PT_passes
from expression import snd

from rasm.addons.addon import Addon
from rasm.addons.operators.calls import OperatorCall
from rasm.datablocks.rna.structs import BpyStruct
from rasm.editors.image_editor.viewers import RENDER_SHOWN
from rasm.editors.interface.buttons import Button
from rasm.editors.interface.items import Layout
from rasm.editors.interface.menus import Append
from rasm.editors.interface.panels import Subpanel
from rasm.editors.interface.text import Label, Line
from rasm.rasters.files.documents import Document
from rasm.records.faults import Outcome
from rasm.render.capture.results import Finishing, rewrite
from rasm.render.delivery.exports import Export
from rasm.render.delivery.mattes import ids_export, matte_layering
from rasm.render.execution.slots import RenderSlots
from rasm.render.files.routing import RoutingRow
from rasm.render.formats.images import format_listing
from rasm.render.panels.view_layers import LAYERS, OVERRIDES
from rasm.render.paths.edits import output_replace, output_version
from rasm.render.paths.templates import ScenePaths
from rasm.render.resolution.overscan import camera_border, FrameSize, selection_border
from rasm.render.view_layers.collections import COLLECTIONS
from rasm.render.view_layers.freestyle import FREESTYLE
from rasm.review.history import RenderHistory

from ..catalog import effect_chain
from ..effects.finish.dither import diffuse
from ..review.proof import destined

# --- [OPERATIONS] -----------------------------------------------------------------------


def _still(layout: bpy.types.UILayout, context: bpy.types.Context, _holder: BpyStruct, addon: Addon) -> None:
    """Draws the still export with the destination the scene is proofed for."""
    values = {} if context.scene is None else destined(addon, context.scene)
    Button(OperatorCall(exports.still, values), text="Export Still...", icon="FILE_IMAGE").draw(layout, context, addon)


@lru_cache(maxsize=16)
def _layer_names(path: Path, _modified: int, /) -> Outcome[tuple[str, ...]]:
    return Document.layer_names(path)


def _tiff_layers(_addon: Addon, context: bpy.types.Context) -> Iterable[str | Line]:
    """Lists the Photoshop layers of the TIFF an Image Editor shows, top layer first."""
    match context.space_data:
        case bpy.types.SpaceImageEditor(image=bpy.types.Image(source="FILE") as image, image_user=user):
            path = Path(bpy.path.abspath(image.filepath_from_user(image_user=user), library=image.library))
        case _:
            return ()
    if path.suffix.lower() not in {".tif", ".tiff"} or not path.is_file():
        return ()
    return (
        _layer_names(path, path.stat().st_mtime_ns)
        .map(lambda names: ({"text": f"{len(names)} layers in {path.name}", "icon": "RENDERLAYERS"}, *reversed(names)))
        .default_with(lambda faults: tuple({"text": fault.message, "icon": "ERROR"} for fault in faults))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

passes: Final = RoutingRow()
exports: Final = Export(selected=lambda addon, context: RenderHistory.selected(addon, context).map(snd), layering=(effect_chain.stack_editor.layering, matte_layering))
slots: Final = RenderSlots(render=effect_chain.render)
still: Final = Layout(_still, prerequisites=(exports,))
layered: Final = tuple(
    Button(command, text=text) for command, text in zip((*exports.layered, exports.linear), ("Export Layers as TIFF...", "Export Cryptomattes as TIFF...", "Export DNG..."), strict=True)
)
copied: Final = Layout(Button(OperatorCall(bpy.ops.image.save_as, {"copy": True, "save_as_render": True}), text="Save a Copy...", icon="DUPLICATE"), active=RENDER_SHOWN)
tiff_layers: Final = Label(_tiff_layers)
declarations: Final = (
    FrameSize(),
    ScenePaths(),
    passes,
    Finishing(rows=(rewrite, diffuse, ids_export), files=passes.written),
    exports,
    slots,
    Append(target=RENDER_PT_output, items=(Button(format_listing.menu()),)),
    Append(target=IMAGE_MT_image, items=(Button(exports.still, text="Export Still..."), *layered)),
    Append(target=NODE_MT_node, items=(Button(output_replace), Button(output_version))),
    Append(target=VIEW3D_MT_object_context_menu, items=(Button(camera_border), Button(selection_border))),
    Append(target=CYCLES_RENDER_PT_bake, items=(Button(RenderSlots.bake_presets),)),
    ScenePaths.panel.placed(Subpanel(RENDER_PT_output)),
    passes.panel().placed(Subpanel(VIEWLAYER_PT_layer_passes), Subpanel(CYCLES_RENDER_PT_passes)),
    LAYERS.placed(Subpanel(VIEWLAYER_PT_layer), subpanels=(OVERRIDES, COLLECTIONS)),
    FREESTYLE.placed(Subpanel(VIEWLAYER_PT_freestyle)),
)
