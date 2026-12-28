"""One view for each camera: its own grade and renders over the scene all of them share."""

from typing import Annotated, Final

import bpy
from expression import Ok

from rasm.addons.addon import Addon
from rasm.addons.keymaps import Chord, Keymap
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Layout
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.lists import UIList
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.compositing.shared_effects import SharedEffects
from rasm.datablocks.rna.conditions import Contains
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render.delivery.deliverables import FinishedPicture
from rasm.render.paths.templates import ScenePaths
from rasm.render.sets.commands import camera_sets, waiting_cameras
from rasm.render.sets.controls import RenderSet
from rasm.render.sets.members import Members
from rasm.review.history import HISTORY

from . import queue
from .catalog import effect_chain

# --- [VALUES] ---------------------------------------------------------------------------

HAS_VIEWS: Final = Contains(collection=Descriptor(root=bpy.types.BlendData, prop=bpy.types.BlendData.bl_rna.properties["scenes"]), least=2)
effects: Final = SharedEffects(editor=effect_chain.stack_editor)

# --- [TYPES] ----------------------------------------------------------------------------


class GradeCopy(bpy.types.PropertyGroup):
    """How a grade reaches views that were changed since the last copy."""

    keep_changes: Annotated[bool, bpy.props.BoolProperty(name="Keep Changes", description="Leave what was changed in a view since it last took a grade", default=True)]


class ViewStep(bpy.types.PropertyGroup):
    """Views to move by."""

    offset: Annotated[int, bpy.props.IntProperty(name="Offset", description="Views forward, or backward below zero", default=1)]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [VIEWS]


def listed(addon: Addon, context: bpy.types.Context) -> Outcome[tuple[bpy.types.Scene, ...]]:
    """Returns the views in the order the list shows them."""
    return queue.sets.bound(addon).bind(lambda members: members.copies(context)).map(lambda scenes: tuple(scene for scene in bpy.data.scenes if scene in scenes))


@Operator.of(icon="CAMERA_DATA")
def set_up_views(call: Call) -> Outcome[OperatorResult]:
    """Give each camera a view with its own grade, starting from the one here. Model and lights stay shared."""
    addon = call.addon

    def named(scene: bpy.types.Scene) -> Outcome[object]:
        files = {"template": "{file}/v{version:3}/{camera}/{layer}/{pass}/{frame:4}"}
        return ScenePaths.attachment.read(addon, scene).bind(lambda held: write(held, {} if held.is_property_set("template") else files))

    def finished(source: bpy.types.Scene, taken: tuple[bpy.types.Scene, ...]) -> OperatorResult:
        if not taken:
            return Cancelled(reason="Every camera has a view")
        prepared = accumulated((*map(named, (source, *taken)), *(effects.remembered(addon, source, scene) for scene in taken if scene != source)))
        return Finished(reports=(("INFO", f"New views: {', '.join(scene.name for scene in taken)}"),), skipped=prepared.swap().default_value(()))

    return queue.sets.bound(addon).bind(lambda members: combined(members.source(call.context), camera_sets(members, call.context)).map(finished))


@Operator.of(GradeCopy, icon="COPYDOWN")
def copy_grade(call: Call[GradeCopy]) -> Outcome[OperatorResult]:
    """Give the other views this one's effects and look. What you changed in a view since its last copy stays."""

    def copied(members: Members, scenes: tuple[bpy.types.Scene, ...], source: bpy.types.Scene) -> Outcome[OperatorResult]:
        targets = tuple(scene for scene in members.unlocked(scenes) if scene != source)
        if not targets:
            return Ok(Cancelled(reason="There is no other unlocked view"))
        outcomes = effects.copied(call.addon, source, targets, keep_changes=call.properties.keep_changes)
        done = tuple((target.name, copy) for target, outcome in zip(targets, outcomes, strict=True) for copy in outcome.to_option().to_list())
        own = tuple(f"{name} keeps its own {', '.join(copy.kept)}" for name, copy in done if copy.kept)
        if len(done) == len(targets) and not any(copy.changed for _, copy in done):
            return Ok(Cancelled(reason=". ".join(("Every other unlocked view has this grade", *own))))
        changed = ", ".join(name for name, copy in done if copy.changed)
        return Finished.of(outcomes, reports=tuple(("INFO", text) for text in (*((f"Copied the grade to {changed}",) if changed else ()), *own)))

    return combined(queue.sets.bound(call.addon), listed(call.addon, call.context), context_member(call.context, bpy.types.Scene)).bind(copied)


@Operator.of(ViewStep, options=frozenset())
def step_view(call: Call[ViewStep]) -> Outcome[OperatorResult]:
    """Go to the next view and its latest render."""

    def stepped(scenes: tuple[bpy.types.Scene, ...], scene: bpy.types.Scene, window: bpy.types.Window) -> Outcome[OperatorResult]:
        following = scenes[(scenes.index(scene) + call.properties.offset) % len(scenes)] if scene in scenes else scenes[0]
        return write(window, {"scene": following}).map(lambda moved: Finished(reports=(("INFO", following.name),)) if bool(moved) else Cancelled(reason="This file has one view"))

    return combined(listed(call.addon, call.context), context_member(call.context, bpy.types.Scene), context_member(call.context, bpy.types.Window)).bind(stepped)


# --- [RENDERS]


def rendered(addon: Addon, context: bpy.types.Context) -> Outcome[tuple[FinishedPicture, ...]]:
    """Returns the latest render of every view that has one."""
    history = HISTORY[addon]
    return (
        listed(addon, context)
        .map(lambda scenes: tuple(history.finished(render) for scene in scenes for render in history.latest(scene).to_list()))
        .filter_with(bool, lambda _: Fault.of(Reason.ABSENT, "Views", member="finished render"))
    )


# --- [DRAWING]


def draw_setup(layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
    """Offers views while the scene has cameras without one."""
    for scenes in addon.log.to_option(queue.sets.bound(addon).bind(lambda members: members.copies(context))).to_list():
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
    match view:
        case bpy.types.Scene():
            layout.label(text="", icon=queue.batch.icon(addon, view).default_with(lambda: "IMAGE_DATA" if HISTORY[addon].rendered(view) else "BLANK1"))
        case _:
            pass


# --- [COMPOSITION] ----------------------------------------------------------------------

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
                side=(Button(set_up_views, text="", icon="ADD"), Button(queue.sets.remove, text=""), Button(queue.sets.share_contents, text="")),
                where=lambda addon, context, _ui, scenes: listed(addon, context).map(lambda shown: map(frozenset(shown).__contains__, scenes)),
                rows=4,
            ),
            visible=HAS_VIEWS,
        ),
        *queue.items,
    ),
    use_property_split=False,
)
declarations: Final = (effects, Keymap("Image", tuple((Chord(type=key), OperatorCall(step_view, {"offset": offset})) for key, offset in (("PAGE_DOWN", 1), ("PAGE_UP", -1)))))
