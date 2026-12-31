"""Camera views with their own grades and renders, the settings they share and the queue that renders them."""

from typing import Annotated, Final

from bl_ui.properties_render import RENDER_PT_color_management
from bl_ui.space_topbar import TOPBAR_MT_render
import bpy
from expression import Ok

from rasm.addons.addon import Addon
from rasm.addons.keymaps import Chord, Keymap
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Label, Layout
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.lists import UIList
from rasm.addons.menus import Append
from rasm.addons.operators.calls import OperatorCall, PopupTarget
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import EditorRegion, Panel
from rasm.compositing.setups import EffectSetups
from rasm.compositing.shared_effects import SharedEffects
from rasm.datablocks.rna.conditions import Contains
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render.delivery.deliverables import FinishedPicture
from rasm.render.execution.preflight import PREFLIGHT_PANEL
from rasm.render.paths.templates import ScenePaths
from rasm.render.queues.commands import cancel_shutdown, open_queue_log, pack_blend, QueueRun, resume_queue, stop_queue
from rasm.render.queues.temporal import temporal_denoise
from rasm.render.sets.commands import camera_sets, waiting_cameras
from rasm.render.sets.controls import RenderSet
from rasm.review.history import HISTORY

from .catalog import effect_chain

# --- [VALUES] ---------------------------------------------------------------------------

HAS_VIEWS: Final = Contains(collection=Descriptor.of(bpy.types.BlendData, "scenes", bpy.types.CollectionProperty), least=2)

# --- [TYPES] ----------------------------------------------------------------------------


class GradeCopy(bpy.types.PropertyGroup):
    """How a grade reaches views that were changed since the last copy."""

    keep_changes: Annotated[bool, bpy.props.BoolProperty(name="Keep Changes", description="Leave what was changed in a view since it last took a grade", default=True)]


class ViewStep(bpy.types.PropertyGroup):
    """Views to move by."""

    offset: Annotated[int, bpy.props.IntProperty(name="Offset", description="Views forward, or backward below zero", default=1)]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [VIEWS]


def _copies(addon: Addon, context: bpy.types.Context, /, *, unlocked: bool = False) -> Outcome[tuple[bpy.types.Scene, ...]]:
    """Return views in source order, optionally leaving out locked views."""
    return sets.bound(addon).bind(lambda members: members.copies(context).map(lambda scenes: members.unlocked(scenes) if unlocked else scenes))


def _listed(scenes: tuple[bpy.types.Scene, ...], /) -> tuple[bpy.types.Scene, ...]:
    """Keep the order shown by Blender when stepping, copying or delivering views."""
    return tuple(filter(frozenset(scenes).__contains__, bpy.data.scenes))


@Operator.of(icon="CAMERA_DATA")
def set_up_views(call: Call) -> Outcome[OperatorResult]:
    """Give each camera a view with its own grade, starting from the one here. Model and lights stay shared."""
    addon = call.addon

    def named(scene: bpy.types.Scene) -> Outcome[object]:
        return ScenePaths.attachment.read(addon, scene).bind(
            lambda held: Ok(None) if held.is_property_set("template") else write(held, {"template": "{file}/v{version:3}/{camera}/{layer}/{pass}/{frame:4}"})
        )

    def finished(source: bpy.types.Scene, taken: tuple[bpy.types.Scene, ...]) -> OperatorResult:
        if not taken:
            return Cancelled(reason="Every camera has a view")
        copies = tuple(scene for scene in taken if scene != source)
        shared = effects.remembered(addon, source, copies)
        prepared = accumulated((*map(named, (source, *copies)), shared))
        return Finished(reports=(("INFO", f"New views: {', '.join(scene.name for scene in taken)}"),), skipped=prepared.swap().default_value(()))

    return sets.bound(addon).bind(lambda members: combined(members.source(call.context), camera_sets(members, call.context)).map(finished))


@Operator.of(GradeCopy, icon="COPYDOWN")
def copy_grade(call: Call[GradeCopy]) -> Outcome[OperatorResult]:
    """Give the other views this one's effects and look. What you changed in a view since its last copy stays."""

    def copied(scenes: tuple[bpy.types.Scene, ...], source: bpy.types.Scene) -> Outcome[OperatorResult]:
        targets = tuple(scene for scene in scenes if scene != source)
        if not targets:
            return Ok(Cancelled(reason="There is no other unlocked view"))
        outcomes = effects.copied(call.addon, source, targets, keep_changes=call.properties.keep_changes)
        done = tuple((target.name, copy) for target, outcome in zip(targets, outcomes, strict=True) for copy in outcome.to_option().to_list())
        own = tuple(f"{name} keeps its own {', '.join(copy.kept)}" for name, copy in done if copy.kept)
        changed = ", ".join(name for name, copy in done if copy.changed)
        if not changed and len(done) == len(targets):
            return Ok(Cancelled(reason=". ".join(("Every other unlocked view has this grade", *own))))
        reports = (f"Copied the grade to {changed}", *own) if changed else own
        return Finished.of(outcomes, reports=tuple(("INFO", text) for text in reports))

    return combined(_copies(call.addon, call.context, unlocked=True).map(_listed), context_member(call.context, bpy.types.Scene)).bind(copied)


@Operator.of(ViewStep, options=frozenset())
def step_view(call: Call[ViewStep]) -> Outcome[OperatorResult]:
    """Go to the next view and its latest render."""

    def stepped(scenes: tuple[bpy.types.Scene, ...], scene: bpy.types.Scene, window: bpy.types.Window) -> Outcome[OperatorResult]:
        following = scenes[(scenes.index(scene) + call.properties.offset) % len(scenes)] if scene in scenes else scenes[0]
        return write(window, {"scene": following}).map(lambda moved: Finished(reports=(("INFO", following.name),)) if moved else Cancelled(reason="This file has one view"))

    return combined(_copies(call.addon, call.context).map(_listed), context_member(call.context, bpy.types.Scene), context_member(call.context, bpy.types.Window)).bind(stepped)


# --- [RENDERS]


def rendered(addon: Addon, context: bpy.types.Context) -> Outcome[tuple[FinishedPicture, ...]]:
    """Returns the latest render of every view that has one."""
    history = HISTORY[addon]
    return (
        _copies(addon, context)
        .map(_listed)
        .map(lambda scenes: tuple(history.finished(render) for scene in scenes for render in history.latest(scene).to_list()))
        .filter_with(bool, lambda _: Fault.of(Reason.ABSENT, "Views", member="finished render"))
    )


# --- [DRAWING]


def draw_setup(layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
    """Offers views while the scene has cameras without one."""
    for scenes in addon.log.to_option(_copies(addon, context)).to_list():
        match waiting_cameras(scenes):
            case ():
                pass
            case (camera,):
                Button(set_up_views, text=f"Give {camera.name} a View", translate=False).draw(layout, context, addon)
            case cameras:
                text = f"Give {len(cameras)} More Cameras a View" if len(scenes) > 1 else f"Give {len(cameras) + (scenes[0].camera is not None)} Cameras a View Each"
                Button(set_up_views, text=text).draw(layout, context, addon)


def draw_state(layout: bpy.types.UILayout, _context: bpy.types.Context, view: BpyStruct, addon: Addon) -> None:
    """Marks a view by its job in the queue, or by having a finished render."""
    if isinstance(view, bpy.types.Scene):
        layout.label(text="", icon=batch.icon(addon, view).default_with(lambda: "IMAGE_DATA" if HISTORY[addon].rendered(view) else "BLANK1"))


# --- [COMPOSITION] ----------------------------------------------------------------------

sets: Final = RenderSet(capture=EffectSetups(catalog=effect_chain.catalog, tile=effect_chain.tiles.icon))
batch: Final = QueueRun(sets=sets, render=effect_chain.render, temporal=temporal_denoise)
effects: Final = SharedEffects(editor=effect_chain.stack_editor)

_controls: Final = tuple(map(Button, (stop_queue, open_queue_log, cancel_shutdown, pack_blend)))

views: Final = Panel(
    key="views",
    items=(
        Layout(draw_setup, prerequisites=(set_up_views,)),
        Layout(
            UIList(
                key="views",
                collection=DataPath(bpy.types.BlendData, "scenes"),
                active=DataPath(bpy.types.Window, "scene"),
                cells=(draw_state, Property(DataPath(RenderSet.scenes, "rendered"), text="")),
                side=(Button(set_up_views, text="", icon="ADD"), Button(sets.remove, text=""), Button(sets.share_contents, text="")),
                where=lambda addon, context, _ui, scenes: _copies(addon, context).map(lambda shown: map(frozenset(shown).__contains__, scenes)),
                rows=4,
            ),
            visible=HAS_VIEWS,
        ),
        Button(batch.send, text="Render in Background..."),
        Layout(batch.draw_progress, prerequisites=(batch,)),
    ),
    use_property_split=False,
    subpanels=(Panel(key="queue", items=(Label(batch.output_status), Layout.grid(*_controls, columns=2, align=True), PREFLIGHT_PANEL), use_property_split=False, default_closed=True),),
)

declarations: Final = (
    sets,
    batch,
    temporal_denoise,
    Append(target=TOPBAR_MT_render, items=(Button(PopupTarget(key=RenderSet.key)), Button(batch.send), Button(resume_queue), *_controls)),
    *(panel.placed(EditorRegion.of(RENDER_PT_color_management)) for panel in (sets.panel, temporal_denoise.panel)),
)

navigation: Final = Keymap("Image", tuple((Chord(type=key), OperatorCall(step_view, {"offset": offset})) for key, offset in (("PAGE_DOWN", 1), ("PAGE_UP", -1))))
