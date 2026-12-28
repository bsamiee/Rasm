"""Darkroom's render queue and what it did with each view, the settings views share, and the frame denoising a queued render can run."""

from collections.abc import Iterable, Iterator, Mapping
from types import MappingProxyType
from typing import Final, TYPE_CHECKING

from bl_ui.properties_render import RENDER_PT_color_management
from bl_ui.space_topbar import TOPBAR_MT_render
import bpy
from cycles.presets import AddPresetIntegrator, AddPresetPerformance, AddPresetSampling, AddPresetViewportSampling
from expression import Option, option, Some

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Layout
from rasm.addons.layout.text import Label
from rasm.addons.menus import Append
from rasm.addons.operators.calls import PopupTarget
from rasm.addons.panels import EditorRegion, Panel
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.render.execution.preflight import Preflight
from rasm.render.paths.templates import ScenePaths
from rasm.render.queues.commands import QueueRun
from rasm.render.queues.progress import QUEUES
from rasm.render.queues.temporal import temporal_denoise
from rasm.render.resolution.regions import Framing
from rasm.render.sets.controls import RenderSet
from rasm.render.sets.effects import EffectSetups
from rasm.render.sets.members import Category
from rasm.render_jobs.queues.files import Watched
from rasm.render_jobs.queues.progress import Ending, JobPhase

from ..catalog import effect_chain

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

PHASES: Final[Mapping[JobPhase, "rna_enums.IconItems"]] = MappingProxyType({
    JobPhase.FINISHED: "CHECKMARK",
    JobPhase.REFUSED: "ERROR",
    JobPhase.RENDERING: "RENDER_ANIMATION",
    JobPhase.WAITING: "TIME",
})

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READS]


def runs(addon: Addon) -> Iterator[Watched]:
    """Yields the last queue sent from this file, once its machines have written something."""
    return (run for held in QUEUES[addon].observed.to_list() for run in held.run.to_list())


def view_icon(addon: Addon, view: bpy.types.Scene) -> "Option[rna_enums.IconItems]":
    """Returns the icon of what the last queue did with a view."""
    phases = (run.progress.job(run.queue, key).phase for run in runs(addon) for key, job in run.queue.keyed.items() if job.scene == view.name)
    return option.of_optional(next(phases, None)).map(PHASES.__getitem__)


def output_status(addon: Addon, context: bpy.types.Context) -> Iterable[str]:
    """States the format, depth and file name a queued render writes."""
    for scene in context_member(context, bpy.types.Scene).to_option().to_list():
        settings = scene.render.image_settings
        template = ScenePaths.attachment.read(addon, scene).map(lambda held: held.template).default_value("")
        named = bpy.types.UILayout.enum_item_name(settings, "file_format", settings.file_format)
        yield " · ".join(filter(None, (named, f"{settings.color_depth}-bit", template)))


# --- [DRAWING]


def draw_run(layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
    """Draws the progress of the last queue, why a view failed, and the button that renders what is left."""
    batch.draw_progress(layout, context, data, addon)
    for run in runs(addon):
        for key, job in run.queue.keyed.items():
            state = run.progress.job(run.queue, key)
            if state.phase is JobPhase.REFUSED:
                layout.label_multiline(text=f"{job.scene}: {'. '.join(state.reasons)}", translate=False, icon=PHASES[state.phase])
        if run.progress.ending in {Ending.FAILED, Ending.CANCELLED}:
            Button(resume, text="Render What Is Left").draw(layout, context, addon)


# --- [COMPOSITION] ----------------------------------------------------------------------

_render_members: Final = bpy.types.RenderSettings.bl_rna.properties
sets: Final = RenderSet(
    capture=EffectSetups(effects=effect_chain.rows, tile=Some(effect_chain.tiles.icon)),
    categories=(
        Category(
            key="sampling",
            settings=(
                "render.engine",
                "cycles.device",
                *AddPresetSampling.preset_values,
                *AddPresetViewportSampling.preset_values,
                "cycles.denoising_use_gpu",
                "cycles.preview_denoising_use_gpu",
                "eevee",
            ),
        ),
        Category(key="light_paths", settings=(*AddPresetIntegrator.preset_values, "cycles.sample_clamp_direct", "cycles.sample_clamp_indirect")),
        Category(
            key="simplify",
            settings=(
                "render.use_simplify",
                "render.simplify_subdivision_render",
                "render.simplify_child_particles_render",
                "render.simplify_volumes",
                "cycles.dicing_rate",
                "cycles.preview_dicing_rate",
                "cycles.offscreen_dicing_scale",
                "cycles.max_subdivisions",
            ),
        ),
        Category(key="motion_blur", settings=tuple(f"render.{prop.identifier}" for prop in _render_members if "motion_blur" in prop.identifier)),
        Category(
            key="film",
            settings=(
                "render.film_transparent",
                "render.filter_size",
                "cycles.film_exposure",
                "cycles.film_transparent_glass",
                "cycles.film_transparent_roughness",
                "cycles.pixel_filter_type",
                "cycles.filter_width",
            ),
        ),
        Category(
            key="performance",
            settings=(
                *AddPresetPerformance.preset_values,
                "cycles.use_auto_tile",
                *(f"render.{prop.identifier}" for prop in _render_members if prop.identifier.startswith("compositor_") and not prop.identifier.startswith("compositor_proxy_")),
            ),
        ),
        Category(key="color_management", settings=("display_settings", "view_settings", "sequencer_colorspace_settings")),
        Category(key="resolution", settings=tuple(f"render.{member}" for member in Framing.native)),
        Category(key="output_format", settings=("render.image_settings",)),
    ),
)
batch: Final = QueueRun(sets=sets, render=effect_chain.render, planning=Some(temporal_denoise.planned), temporal=Some(temporal_denoise.blended_frame))
resume, stop, open_log, keep_on, pack = batch.controls
items: Final = (Button(batch.dispatching, text="Render in Background..."), Layout(draw_run, prerequisites=(batch,)))
queue: Final = Panel(
    key="queue",
    items=(Label(output_status), Layout.grid(Button(stop), Button(open_log), Button(keep_on), Button(pack), columns=2, align=True), Preflight().panel),
    use_property_split=False,
    default_closed=True,
)
declarations: Final = (
    sets,
    batch,
    temporal_denoise,
    Append(target=TOPBAR_MT_render, items=(Button(PopupTarget.menu(RenderSet.key)), Button(batch.dispatching), *map(Button, batch.controls))),
    *(panel.placed(EditorRegion.of(RENDER_PT_color_management)) for panel in (sets.panel, temporal_denoise.panel)),
)
