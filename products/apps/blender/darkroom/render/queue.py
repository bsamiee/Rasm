"""Darkroom's render sets and queue, with the checks and the frame denoising a queued render can run."""

from typing import Final

from bl_ui.space_topbar import TOPBAR_MT_render
import bpy
from cycles.presets import AddPresetIntegrator, AddPresetPerformance, AddPresetSampling, AddPresetViewportSampling
from expression import Some

from rasm.addons.commands.placements import PopupKind, PopupTarget
from rasm.editors.elements.menus import Append
from rasm.editors.layout.buttons import Opens, OperatorButton
from rasm.editors.layout.sections import Section
from rasm.render_outputs.framing.regions import Framing
from rasm.render_sessions.execution.preflight import Preflight
from rasm.render_sessions.queues.dispatch import QueueRun
from rasm.render_sessions.setups.effects import EffectSetups
from rasm.render_sessions.setups.members import Category
from rasm.render_sessions.setups.sets import RenderSet

from ..catalog import effect_chain
from .temporal import temporal_denoise

# --- [COMPOSITION] ----------------------------------------------------------------------

_render_members: Final = bpy.types.RenderSettings.bl_rna.properties
sets: Final = RenderSet(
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
batch: Final = QueueRun(sets=sets, render=effect_chain.render, planning=Some(temporal_denoise.planned), temporal=Some(temporal_denoise.blended_frame))
sections: Final[tuple[Section, *tuple[Section, ...]]] = (batch.section, sets.section, Preflight().section, temporal_denoise.section)
rows: Final = (
    sets,
    batch,
    temporal_denoise,
    Append(
        target=TOPBAR_MT_render,
        rows=(Opens(target=PopupTarget(RenderSet.key, PopupKind.MENU)), OperatorButton(target=batch.dispatching), *(OperatorButton(target=command) for command in batch.controls)),
    ),
)
