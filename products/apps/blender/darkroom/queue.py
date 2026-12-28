"""Darkroom's render queue and what it did with each view, the settings views share, and the frame denoising a queued render can run."""

from collections.abc import Iterable, Mapping
from types import MappingProxyType
from typing import Final, TYPE_CHECKING

from bl_ui.properties_render import RENDER_PT_color_management
from bl_ui.space_topbar import TOPBAR_MT_render
import bpy
from expression import Option, option

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Label, Layout
from rasm.addons.menus import Append
from rasm.addons.operators.calls import PopupTarget
from rasm.addons.panels import EditorRegion, Panel
from rasm.compositing.setups import EffectSetups
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.render.execution.preflight import Preflight
from rasm.render.paths.templates import ScenePaths
from rasm.render.queues.commands import QueueRun
from rasm.render.queues.temporal import temporal_denoise
from rasm.render.sets.categories import CATEGORIES
from rasm.render.sets.controls import RenderSet
from rasm.render_jobs.queues.progress import Ending, JobPhase

from .catalog import effect_chain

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


def view_icon(addon: Addon, view: bpy.types.Scene) -> "Option[rna_enums.IconItems]":
    """Returns the icon of what the last queue did with a view."""
    phases = (run.progress.job(run.queue, key).phase for run in batch.runs(addon) for key, job in run.queue.keyed.items() if job.scene == view.name)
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
    for run in batch.runs(addon):
        for key, job in run.queue.keyed.items():
            state = run.progress.job(run.queue, key)
            if state.phase is JobPhase.REFUSED:
                layout.label_multiline(text=f"{job.scene}: {'. '.join(state.reasons)}", translate=False, icon=PHASES[state.phase])
        if run.progress.ending in {Ending.FAILED, Ending.CANCELLED}:
            Button(batch.resume, text="Render What Is Left").draw(layout, context, addon)


# --- [COMPOSITION] ----------------------------------------------------------------------

sets: Final = RenderSet(capture=EffectSetups(catalog=effect_chain.catalog, tile=effect_chain.tiles.icon), categories=CATEGORIES)
batch: Final = QueueRun(sets=sets, render=effect_chain.render, temporal=temporal_denoise)
items: Final = (Button(batch.send, text="Render in Background..."), Layout(draw_run, prerequisites=(batch,)))
queue: Final = Panel(
    key="queue",
    items=(Label(output_status), Layout.grid(Button(batch.stop), Button(batch.open_log), Button(batch.keep_on), Button(batch.pack), columns=2, align=True), Preflight().panel),
    use_property_split=False,
    default_closed=True,
)
declarations: Final = (
    sets,
    batch,
    temporal_denoise,
    Append(target=TOPBAR_MT_render, items=(Button(PopupTarget.menu(RenderSet.key)), *map(Button, (batch.send, batch.resume, batch.stop, batch.open_log, batch.keep_on, batch.pack)))),
    *(panel.placed(EditorRegion.of(RENDER_PT_color_management)) for panel in (sets.panel, temporal_denoise.panel)),
)
