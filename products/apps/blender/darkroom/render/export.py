"""Files Darkroom writes from a finished render, and what it adds to Blender's output settings."""

from collections.abc import Iterable
from functools import lru_cache, partial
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
from expression import Ok, snd, Some

from rasm.addons.commands.placements import Placement, PopupKind, PopupTarget
from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.render_layers.routing import RoutingRow
from rasm.datablocks.rna.structs import BpyStruct
from rasm.editors.elements.menus import Append, PresetMenu
from rasm.editors.elements.panels import Child, Panel, PanelCopy
from rasm.editors.image_editor.viewers import RENDER_SHOWN
from rasm.editors.layout.buttons import Opens, operator_button, OperatorButton
from rasm.editors.layout.rows import Keywords, Layout
from rasm.editors.layout.text import Label
from rasm.rasters.files.documents import Document
from rasm.records.faults import Outcome
from rasm.render_outputs.formats.images import format_listing
from rasm.render_outputs.framing.overscan import camera_border, FrameSize, selection_border
from rasm.render_outputs.paths.edits import output_replace, output_version
from rasm.render_outputs.paths.templates import ScenePaths
from rasm.render_outputs.view_layers.collections import COLLECTIONS
from rasm.render_outputs.view_layers.freestyle import FREESTYLE
from rasm.render_sessions.capture.results import Finishing, rewrite
from rasm.render_sessions.delivery.exports import Export
from rasm.render_sessions.delivery.mattes import ids_export, matte_layering
from rasm.render_sessions.editors.view_layers import LAYERS, OVERRIDES
from rasm.render_sessions.execution.slots import RenderSlots
from rasm.render_sessions.review.history import RenderHistory

from ..catalog import effect_chain
from ..effects.finish.dither import diffuse
from ..review.proof import destined

# --- [OPERATIONS] -----------------------------------------------------------------------


def _still(identity: Identity, layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context) -> None:
    """Draws the still export with the destination the scene is proofed for."""
    values = {} if context.scene is None else destined(identity, context.scene)
    identity.telemetry.faulted(operator_button(layout, identity, Placement(exports.still, values), {"text": "Export Still...", "icon": "FILE_IMAGE"}))


@lru_cache(maxsize=16)
def _layer_names(path: Path, _modified: int, /) -> Outcome[tuple[str, ...]]:
    return Document.layer_names(path)


def _tiff_layers(_identity: Identity, context: bpy.types.Context) -> Iterable[str | Keywords]:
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
exports: Final = Export(selected=lambda identity, context: RenderHistory.selected(identity, context).map(snd), layering=(effect_chain.stack_editor.layering, matte_layering))
slots: Final = RenderSlots(render=effect_chain.render)
still: Final = Layout(builder=Some(lambda identity: Ok((partial(_still, identity),))), prerequisites=(exports,))
layered: Final = tuple(
    OperatorButton(target=command, keywords={"text": text})
    for command, text in zip((*exports.layered, exports.linear), ("Export Layers as TIFF...", "Export Cryptomattes as TIFF...", "Export DNG..."), strict=True)
)
copied: Final = OperatorButton(
    target=Placement(bpy.ops.image.save_as, {"copy": True, "save_as_render": True}), condition=Some(RENDER_SHOWN), keywords={"text": "Save a Copy..."}, icon=Some("DUPLICATE")
)
tiff_layers: Final = Layout(builder=Some(lambda identity: Ok((Label(text=partial(_tiff_layers, identity)),))))
rows: Final = (
    FrameSize(),
    ScenePaths(),
    passes,
    Finishing(rows=(rewrite, diffuse, ids_export), files=passes.written),
    exports,
    slots,
    PresetMenu(source=format_listing),
    Append(target=RENDER_PT_output, rows=(Opens(target=PopupTarget(format_listing.key, PopupKind.MENU)),)),
    Append(target=IMAGE_MT_image, rows=(OperatorButton(target=exports.still, keywords={"text": "Export Still..."}), *layered)),
    Append(target=NODE_MT_node, rows=(OperatorButton(target=output_replace), OperatorButton(target=output_version))),
    Append(target=VIEW3D_MT_object_context_menu, rows=(OperatorButton(target=camera_border), OperatorButton(target=selection_border))),
    Append(target=CYCLES_RENDER_PT_bake, rows=(RenderSlots.bake_presets,)),
    Panel(section=ScenePaths.section, at=Child(parent=RENDER_PT_output)),
    Panel(section=passes.section(), at=Child(parent=VIEWLAYER_PT_layer_passes), copies=(PanelCopy(at=Child(parent=CYCLES_RENDER_PT_passes)),)),
    Panel(section=LAYERS, at=Child(parent=VIEWLAYER_PT_layer), children=(OVERRIDES, COLLECTIONS)),
    Panel(section=FREESTYLE, at=Child(parent=VIEWLAYER_PT_freestyle)),
)
