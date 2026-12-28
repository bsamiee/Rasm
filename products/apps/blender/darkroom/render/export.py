"""Deliverables and single exports of a finished render, and what Darkroom adds to Blender's output settings."""

from collections.abc import Iterable
from functools import lru_cache
from pathlib import Path
from types import MappingProxyType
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
from rasm.addons.image_editor.viewers import image_shown
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Layout
from rasm.addons.layout.text import Label, Line
from rasm.addons.menus import Append
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.panels import Panel, Subpanel
from rasm.datablocks.rna.structs import BpyStruct
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.documents import Document
from rasm.rasters.files.formats import Quality
from rasm.records.faults import Outcome
from rasm.render.capture.results import Finishing, rewrite
from rasm.render.delivery.deliverables import Delivery
from rasm.render.delivery.exports import Export
from rasm.render.delivery.mattes import ids_export, matte_layering
from rasm.render.execution.slots import RenderSlots
from rasm.render.files.routing import RoutingRow
from rasm.render.formats.presets import FORMATS
from rasm.render.paths.edits import output_replace, output_version
from rasm.render.paths.templates import ScenePaths
from rasm.render.resolution.overscan import camera_border, FrameSize, selection_border
from rasm.render.view_layers.controls import LayerControls
from rasm.review.history import HISTORY

from ..catalog import effect_chain
from ..effects.finish.dither import diffuse
from ..review.proof import destined
from ..views import of_views, on_screen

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

    def listed(names: tuple[str, ...]) -> Iterable[str | Line]:
        return (Line(text=f"{len(names)} layers in {path.name}", icon="RENDERLAYERS"), *reversed(names))

    return _layer_names(path, path.stat().st_mtime_ns).map(listed).default_with(lambda faults: tuple(Line(text=fault.message, icon="ERROR") for fault in faults))


# --- [COMPOSITION] ----------------------------------------------------------------------

passes: Final = RoutingRow()
layers: Final = LayerControls()
exports: Final = Export(selected=lambda addon, context: HISTORY[addon].selected(context).map(snd), layering=(effect_chain.stack_editor.layering, matte_layering))
slots: Final = RenderSlots(render=effect_chain.render)
delivery: Final = Delivery(
    shown=on_screen,
    latest=of_views,
    offered=MappingProxyType({
        "Print": {"format": "tiff", "depth": Depth.UINT16.name},
        "Web": {"format": "jpeg", "depth": Depth.UINT8.name, "display": "sRGB", "longest_side": 2560, "use_compression": True, "compression": Quality.__name__},
    }),
)
layered: Final = tuple(
    Button(command, text=text) for command, text in zip((*exports.layered, exports.linear), ("Export Layers as TIFF...", "Export Cryptomattes as TIFF...", "Export DNG..."), strict=True)
)
single: Final = Panel(
    key="export",
    items=(
        Layout(_still, prerequisites=(exports,)),
        *layered,
        Layout(Button(OperatorCall(bpy.ops.image.save_as, {"copy": True, "save_as_render": True}), text="Save a Copy...", icon="DUPLICATE"), active=image_shown("RENDER_RESULT")),
        Label(_tiff_layers),
    ),
    use_property_split=False,
    default_closed=True,
)
declarations: Final = (
    FrameSize(),
    ScenePaths(),
    passes,
    Finishing(rows=(rewrite, diffuse, ids_export)),
    exports,
    delivery,
    slots,
    Append(target=RENDER_PT_output, items=(Button(FORMATS.menu()),)),
    Append(target=IMAGE_MT_image, items=(Button(exports.still, text="Export Still..."), *layered)),
    Append(target=NODE_MT_node, items=(Button(output_replace), Button(output_version))),
    Append(target=VIEW3D_MT_object_context_menu, items=(Button(camera_border), Button(selection_border))),
    Append(target=CYCLES_RENDER_PT_bake, items=(Button(RenderSlots.bake_presets),)),
    ScenePaths.panel.placed(Subpanel(RENDER_PT_output)),
    passes.panel().placed(Subpanel(VIEWLAYER_PT_layer_passes), Subpanel(CYCLES_RENDER_PT_passes)),
    layers.panel.placed(Subpanel(VIEWLAYER_PT_layer), subpanels=(layers.overrides, layers.collections)),
    layers.freestyle.placed(Subpanel(VIEWLAYER_PT_freestyle)),
)
