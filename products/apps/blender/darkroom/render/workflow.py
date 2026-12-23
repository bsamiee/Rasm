"""Darkroom render sets, queue, result slots, and delivery panels."""

from typing import Final

from bl_ui.properties_freestyle import VIEWLAYER_PT_freestyle
from bl_ui.properties_output import RENDER_PT_output
from bl_ui.properties_render import RENDER_PT_color_management
from bl_ui.properties_view_layer import VIEWLAYER_PT_layer, VIEWLAYER_PT_layer_passes
from bl_ui.space_image import IMAGE_MT_image, IMAGE_PT_image_properties
from bl_ui.space_node import NODE_MT_node
from bl_ui.space_topbar import TOPBAR_MT_render
from bl_ui.space_view3d import VIEW3D_MT_object_context_menu
import bpy
from cycles.presets import AddPresetIntegrator, AddPresetPerformance, AddPresetSampling, AddPresetViewportSampling
from cycles.ui import CYCLES_RENDER_PT_bake, CYCLES_RENDER_PT_passes
from expression import snd, Some

from rasm.addons.commands.placements import Placement, PopupKind, PopupTarget
from rasm.compositing.render_layers.routing import RoutingRow
from rasm.editors.elements.menus import Append, PresetMenu
from rasm.editors.elements.panels import Beside, Child, Panel, PanelCopy
from rasm.editors.images.views import RESULT
from rasm.editors.layout.buttons import Opens, OperatorButton
from rasm.editors.layout.sections import Section
from rasm.render_outputs.formats.images import format_listing
from rasm.render_outputs.framing.overscan import camera_border, FrameSize, selection_border
from rasm.render_outputs.framing.regions import Framing
from rasm.render_outputs.paths.edits import output_replace, output_version
from rasm.render_outputs.paths.templates import ScenePaths
from rasm.render_outputs.view_layers.collections import COLLECTIONS
from rasm.render_outputs.view_layers.freestyle import FREESTYLE
from rasm.render_sessions.capture.results import Finishing, rewrite
from rasm.render_sessions.delivery.exports import Export
from rasm.render_sessions.delivery.mattes import ids_export, matte_layering
from rasm.render_sessions.editors.view_layers import LAYERS, OVERRIDES
from rasm.render_sessions.execution.preflight import Preflight
from rasm.render_sessions.execution.slots import RenderSlots
from rasm.render_sessions.queues.dispatch import QueueRun
from rasm.render_sessions.review.history import RenderHistory
from rasm.render_sessions.setups.effects import EffectSetups
from rasm.render_sessions.setups.members import Category
from rasm.render_sessions.setups.sets import RenderSet

from ..catalog import effect_chain
from ..effects.finish.dither import diffuse
from .temporal import temporal_denoise

# --- [COMPOSITION] ----------------------------------------------------------------------

_passes: Final = RoutingRow()
_export: Final = Export(selected=lambda identity, context: RenderHistory.selected(identity, context).map(snd), layering=(effect_chain.stack_editor.layering, matte_layering))
_render_members: Final = bpy.types.RenderSettings.bl_rna.properties
_render_sets: Final = RenderSet(
    capture=EffectSetups(effects=effect_chain.rows, tile=Some(effect_chain.tiles.icon)),
    categories=(
        Category(
            key="sampling",
            settings=(
                ("render", "engine"),
                ("cycles", "device"),
                *AddPresetSampling.preset_values,
                *AddPresetViewportSampling.preset_values,
                ("cycles", "denoising_use_gpu"),
                ("cycles", "preview_denoising_use_gpu"),
                ("eevee",),
            ),
        ),
        Category(key="light_paths", settings=(*AddPresetIntegrator.preset_values, ("cycles", "sample_clamp_direct"), ("cycles", "sample_clamp_indirect"))),
        Category(
            key="simplify",
            settings=(
                ("render", "use_simplify"),
                ("render", "simplify_subdivision_render"),
                ("render", "simplify_child_particles_render"),
                ("render", "simplify_volumes"),
                ("cycles", "dicing_rate"),
                ("cycles", "preview_dicing_rate"),
                ("cycles", "offscreen_dicing_scale"),
                ("cycles", "max_subdivisions"),
            ),
        ),
        Category(key="motion_blur", settings=tuple(("render", prop.identifier) for prop in _render_members if "motion_blur" in prop.identifier)),
        Category(
            key="film",
            settings=(
                ("render", "film_transparent"),
                ("render", "filter_size"),
                ("cycles", "film_exposure"),
                ("cycles", "film_transparent_glass"),
                ("cycles", "film_transparent_roughness"),
                ("cycles", "pixel_filter_type"),
                ("cycles", "filter_width"),
            ),
        ),
        Category(
            key="performance",
            settings=(
                *AddPresetPerformance.preset_values,
                ("cycles", "use_auto_tile"),
                *(("render", prop.identifier) for prop in _render_members if prop.identifier.startswith("compositor_") and not prop.identifier.startswith("compositor_proxy_")),
            ),
        ),
        Category(key="color_management", settings=(("display_settings",), ("view_settings",), ("sequencer_colorspace_settings",))),
        Category(key="resolution", settings=tuple(("render", member) for member in Framing.native)),
        Category(key="output_format", settings=(("render", "image_settings"),)),
    ),
)
_slots: Final = RenderSlots(render=effect_chain.render.rendered)
_batch: Final = QueueRun(sets=_render_sets, render=effect_chain.render, planning=Some(temporal_denoise.planned), temporal=Some(temporal_denoise.blended_frame))
_queue_sections: Final = (_batch.section, Preflight().section, temporal_denoise.section)
_exports: Final = tuple(OperatorButton(target=command) for command in (_export.still, _export.linear, *_export.layered))
render_picture: Final = OperatorButton(target=_slots.rendering, keywords={"text": "Render Picture"}, icon=Some("RENDER_STILL"))
production: Final = (_render_sets.section, *_queue_sections)
delivery: Final = Section(
    key="deliver_files",
    title=Some("Deliver"),
    rows=(
        OperatorButton(target=Placement(bpy.ops.image.save_as, {"copy": True, "save_as_render": True}), condition=Some(RESULT), keywords={"text": "Save Displayed Render"}, icon=Some("FILE_IMAGE")),
        *_exports,
        ScenePaths.section,
    ),
)
rows: Final = (
    FrameSize(),
    ScenePaths(),
    _passes,
    Finishing(rows=(rewrite, diffuse, ids_export), files=_passes.written),
    _export,
    PresetMenu(source=format_listing),
    _render_sets,
    _batch,
    temporal_denoise,
    _slots,
    Append(target=RENDER_PT_output, rows=(Opens(target=PopupTarget(format_listing.key, PopupKind.MENU)),)),
    Append(target=IMAGE_MT_image, rows=_exports),
    Append(target=NODE_MT_node, rows=(OperatorButton(target=output_replace), OperatorButton(target=output_version))),
    Append(target=VIEW3D_MT_object_context_menu, rows=(OperatorButton(target=camera_border), OperatorButton(target=selection_border))),
    Append(target=CYCLES_RENDER_PT_bake, rows=(RenderSlots.bake_presets,)),
    Append(
        target=TOPBAR_MT_render,
        rows=(Opens(target=PopupTarget(RenderSet.key, PopupKind.MENU)), OperatorButton(target=_batch.dispatching), *(OperatorButton(target=command) for command in _batch.controls)),
    ),
    Panel(section=ScenePaths.section, at=Child(parent=RENDER_PT_output)),
    Panel(section=_passes.section(), at=Child(parent=VIEWLAYER_PT_layer_passes), copies=(PanelCopy(at=Child(parent=CYCLES_RENDER_PT_passes)),)),
    Panel(section=LAYERS, at=Child(parent=VIEWLAYER_PT_layer), children=(OVERRIDES, COLLECTIONS)),
    Panel(section=FREESTYLE, at=Child(parent=VIEWLAYER_PT_freestyle)),
    Panel(section=production[0], at=Beside(RENDER_PT_color_management)),
    Panel(section=_queue_sections[0], at=Beside(RENDER_PT_color_management), children=_queue_sections[1:]),
    Panel(section=_slots.section, at=Beside(IMAGE_PT_image_properties)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["delivery", "production", "render_picture", "rows"]
