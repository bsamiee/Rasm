"""Darkroom render sets, queue, result slots, and delivery panels."""

from typing import Final

from bl_ui.properties_freestyle import VIEWLAYER_PT_freestyle
from bl_ui.properties_output import RENDER_PT_output
from bl_ui.properties_render import RENDER_PT_color_management
from bl_ui.properties_view_layer import VIEWLAYER_PT_layer, VIEWLAYER_PT_layer_passes
from bl_ui.space_image import IMAGE_MT_image, IMAGE_PT_render_slots
from bl_ui.space_node import NODE_MT_node
from bl_ui.space_topbar import TOPBAR_MT_render
from bl_ui.space_view3d import VIEW3D_MT_object_context_menu
import bpy
from cycles.presets import AddPresetIntegrator, AddPresetPerformance, AddPresetSampling, AddPresetViewportSampling
from cycles.ui import CYCLES_RENDER_PT_bake, CYCLES_RENDER_PT_passes
from expression import snd, Some

from rasm.blender.commands.placements import Placement, PopupKind, PopupTarget
from rasm.blender.render.layers.freestyle import FREESTYLE
from rasm.blender.render.layers.mattes import ids_export
from rasm.blender.render.layers.routing import RoutingRow
from rasm.blender.render.layers.view_layers import COLLECTIONS, LAYERS, OVERRIDES
from rasm.blender.render.outputs.exports import Export
from rasm.blender.render.outputs.formats import format_listing
from rasm.blender.render.outputs.framing import camera_border, FrameSize, Framing, selection_border
from rasm.blender.render.outputs.paths import output_replace, output_version, ScenePaths
from rasm.blender.render.outputs.results import Finishing, rewrite
from rasm.blender.render.review.history import RenderHistory
from rasm.blender.render.sessions.dispatch import QueueRun
from rasm.blender.render.sessions.execution import RenderSlots
from rasm.blender.render.sessions.members import Category
from rasm.blender.render.sessions.preflight import Preflight
from rasm.blender.render.sessions.sets import RenderSet
from rasm.blender.render.sessions.setups import EffectSetups
from rasm.blender.ui.elements.menus import Append, PresetMenu
from rasm.blender.ui.elements.panels import Beside, Child, Panel, PanelCopy
from rasm.blender.ui.images.views import RESULT
from rasm.blender.ui.layout.rows import Opens, OperatorButton
from rasm.blender.ui.layout.sections import Section

from ..catalog import effect_chain
from ..effects.finish.dither import diffuse
from .temporal import temporal_denoise

# --- [COMPOSITION] ----------------------------------------------------------------------

_passes: Final = RoutingRow()
_export: Final = Export(selected=lambda identity, context: RenderHistory.selected(identity, context).map(snd), layering=(effect_chain.stacks.layering, _passes.layering))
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
        Category(key="motion_blur", settings=(("render", "use_motion_blur"), ("render", "motion_blur_shutter"), ("render", "motion_blur_position"), ("render", "motion_blur_shutter_curve"))),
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
                ("render", "compositor_device"),
                ("render", "compositor_precision"),
                ("render", "compositor_denoise_device"),
                ("render", "compositor_denoise_preview_quality"),
                ("render", "compositor_denoise_final_quality"),
            ),
        ),
        Category(key="color_management", settings=(("display_settings",), ("view_settings",), ("sequencer_colorspace_settings",))),
        Category(key="resolution", settings=tuple(("render", member) for member in Framing.native)),
        Category(key="output_format", settings=(("render", "image_settings"),)),
    ),
)
_slots: Final = RenderSlots(render=effect_chain.render.rendered)
_batch: Final = QueueRun(sets=_render_sets, render=effect_chain.render, planning=Some(temporal_denoise.planned), temporal=Some(temporal_denoise.blended_frame))
_production_panels: Final = (
    Panel(section=_render_sets.section, at=Beside(RENDER_PT_color_management)),
    Panel(section=_batch.section, at=Beside(RENDER_PT_color_management), children=(Preflight().section, temporal_denoise.section)),
)
_exports: Final = tuple(OperatorButton(target=command) for command in (_export.still, _export.linear, *_export.layered))
render_picture: Final = OperatorButton(target=_slots.rendering, keywords={"text": "Render Picture"}, icon=Some("RENDER_STILL"))
production: Final = tuple(section for panel in _production_panels for section in (panel.section, *panel.children))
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
    *_production_panels,
    Panel(section=_slots.section, at=Beside(IMAGE_PT_render_slots)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["delivery", "production", "render_picture", "rows"]
