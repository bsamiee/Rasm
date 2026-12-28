"""Darkroom's render queue, the settings views share, and the frame denoising a queued render can run."""

from typing import Final

from bl_ui.properties_render import RENDER_PT_color_management
from bl_ui.space_topbar import TOPBAR_MT_render

from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Label, Layout
from rasm.addons.menus import Append
from rasm.addons.operators.calls import PopupTarget
from rasm.addons.panels import EditorRegion, Panel
from rasm.compositing.setups import EffectSetups
from rasm.render.execution.preflight import Preflight
from rasm.render.queues.commands import cancel_shutdown, open_queue_log, pack_blend, QueueRun, resume_queue, stop_queue
from rasm.render.queues.temporal import temporal_denoise
from rasm.render.sets.controls import RenderSet

from .catalog import effect_chain

# --- [COMPOSITION] ----------------------------------------------------------------------

sets: Final = RenderSet(capture=EffectSetups(catalog=effect_chain.catalog, tile=effect_chain.tiles.icon))
batch: Final = QueueRun(sets=sets, render=effect_chain.render, temporal=temporal_denoise)
items: Final = (Button(batch.send, text="Render in Background..."), Layout(batch.draw_progress, prerequisites=(batch,)))
queue: Final = Panel(
    key="queue",
    items=(Label(batch.output_status), Layout.grid(*map(Button, (stop_queue, open_queue_log, cancel_shutdown, pack_blend)), columns=2, align=True), Preflight().panel),
    use_property_split=False,
    default_closed=True,
)
declarations: Final = (
    sets,
    batch,
    temporal_denoise,
    Append(target=TOPBAR_MT_render, items=(Button(PopupTarget(key=RenderSet.key)), *map(Button, (batch.send, resume_queue, stop_queue, open_queue_log, cancel_shutdown, pack_blend)))),
    *(panel.placed(EditorRegion.of(RENDER_PT_color_management)) for panel in (sets.panel, temporal_denoise.panel)),
)
