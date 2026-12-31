"""Deliverables and single exports of a finished render, and what Darkroom adds to Blender's output settings."""

from collections.abc import Iterable
from functools import lru_cache, partial
from pathlib import Path
from types import MappingProxyType
from typing import Final, TYPE_CHECKING

from bl_ui.properties_freestyle import VIEWLAYER_PT_freestyle
from bl_ui.properties_output import RENDER_PT_output
from bl_ui.properties_view_layer import VIEWLAYER_PT_layer, VIEWLAYER_PT_layer_passes
from bl_ui.space_image import IMAGE_MT_image
from bl_ui.space_node import NODE_MT_node
from bl_ui.space_view3d import VIEW3D_MT_object_context_menu
import bpy
from cycles.ui import CYCLES_RENDER_PT_bake, CYCLES_RENDER_PT_passes
from expression import identity, Option

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Label, Layout
from rasm.addons.menus import Append
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.panels import EditorRegion, Panel
from rasm.addons.screens.image_editor import shows_image_type
from rasm.compositing.effects.color.dither import diffuse
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.documents import Document
from rasm.rasters.files.formats import Quality
from rasm.records.faults import Outcome
from rasm.render.capture.results import rewrite
from rasm.render.delivery.deliverables import Delivery
from rasm.render.delivery.exports import Export
from rasm.render.delivery.mattes import ids_export, matte_layering
from rasm.render.execution.slots import RenderSlots
from rasm.render.files.controls import FileOutputs
from rasm.render.formats import FORMATS
from rasm.render.paths.edits import output_replace, output_version
from rasm.render.paths.templates import ScenePaths
from rasm.render.resolution.controls import camera_border, FrameSize, selection_border
from rasm.render.view_layers.controls import LayerControls
from rasm.review.history import HISTORY

from .catalog import effect_chain
from .queue import rendered

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [OPERATIONS] -----------------------------------------------------------------------


def destination(addon: Addon, scene: bpy.types.Scene, /) -> Outcome[Option[tuple[str, Depth]]]:
    """Read the selected file's display and depth for soft proofing and still exports."""
    return delivery.proofed(addon, scene).map(lambda held: held.map(lambda file: (file.display, file.storage.depth)))


def _still(layout: bpy.types.UILayout, context: bpy.types.Context, _holder: BpyStruct, addon: Addon) -> None:
    """Draws the still export, which starts from the display and depth of the file chosen in the list."""
    chosen = context_member(context, bpy.types.Scene).bind(partial(destination, addon)).to_option().bind(identity)
    values = chosen.map(lambda target: {"display": target[0], "depth": target[1].name}).default_value({})
    Button(OperatorCall(exports.still, values), icon="FILE_IMAGE").draw(layout, context, addon)


def _tiff_layers(_addon: Addon, context: bpy.types.Context) -> Iterable["str | tuple[str, rna_enums.IconItems]"]:
    """Lists the Photoshop layers of the TIFF an Image Editor shows, top layer first."""
    match context.space_data:
        case bpy.types.SpaceImageEditor(image=bpy.types.Image(source="FILE") as image, image_user=user):
            path = Path(bpy.path.abspath(image.filepath_from_user(image_user=user), library=image.library))
        case _:
            return ()
    if path.suffix.lower() not in {".tif", ".tiff"} or not path.is_file():
        return ()

    def listed(names: tuple[str, ...]) -> Iterable["str | tuple[str, rna_enums.IconItems]"]:
        return ((f"{len(names)} layers in {path.name}", "RENDERLAYERS"), *reversed(names)) if names else ()

    return _layer_names(path, path.stat().st_mtime_ns).map(listed).default_with(lambda faults: tuple((fault.message, "ERROR") for fault in faults))


@lru_cache(maxsize=16)
def _layer_names(path: Path, _modified: int, /) -> Outcome[tuple[str, ...]]:
    return Document.layer_names(path)


# --- [COMPOSITION] ----------------------------------------------------------------------

paths: Final = ScenePaths()
passes: Final = FileOutputs()
layers: Final = LayerControls()

exports: Final = Export(selected=lambda addon, context: HISTORY[addon].selected(context).bind(HISTORY[addon].completed), layering=(effect_chain.stack_editor.layering, matte_layering))
slots: Final = RenderSlots(render=effect_chain.render)

delivery: Final = Delivery(
    shown=lambda addon, context: HISTORY[addon].delivered(context),
    latest=rendered,
    offered=MappingProxyType({
        "Print": {"format": "tiff", "depth": Depth.UINT16.name},
        "Web": {"format": "jpeg", "depth": Depth.UINT8.name, "display": "sRGB", "longest_side": 2560, "use_compression": True, "compression": Quality.__name__},
    }),
)

layered: Final = (*(Button(command, text=text) for command, text in zip(exports.layered, ("Export Layers as TIFF...", "Export Cryptomattes as TIFF..."), strict=True)), Button(exports.linear))

single: Final = Panel(
    key="export",
    items=(
        Layout(_still, prerequisites=(exports,)),
        *layered,
        Layout(Button(OperatorCall(bpy.ops.image.save_as, {"copy": True, "save_as_render": True}), text="Save a Copy...", icon="DUPLICATE"), active=shows_image_type("RENDER_RESULT")),
        Label(_tiff_layers),
    ),
    use_property_split=False,
    default_closed=True,
)

declarations: Final = (
    FrameSize(),
    paths,
    passes,
    rewrite,
    diffuse,
    ids_export,
    exports,
    delivery,
    slots,
    Append(target=RENDER_PT_output, items=(Button(FORMATS.menu()),)),
    Append(target=IMAGE_MT_image, items=(Button(exports.still), *layered)),
    Append(target=NODE_MT_node, items=(Button(output_replace), Button(output_version))),
    Append(target=VIEW3D_MT_object_context_menu, items=(Button(camera_border), Button(selection_border))),
    Append(target=CYCLES_RENDER_PT_bake, items=(Button(RenderSlots.bake_presets),)),
    paths.panel.placed(EditorRegion.under(RENDER_PT_output)),
    passes.panel().placed(EditorRegion.under(VIEWLAYER_PT_layer_passes), EditorRegion.under(CYCLES_RENDER_PT_passes)),
    layers.panel.placed(EditorRegion.under(VIEWLAYER_PT_layer), subpanels=(layers.overrides, layers.collections, layers.line_art)),
    layers.freestyle.placed(EditorRegion.under(VIEWLAYER_PT_freestyle)),
)
