"""One view for each camera: its own grade and renders over the scene all of them share."""

from functools import partial
from typing import Annotated, Final, override

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.image_editor.viewers import image_editors
from rasm.addons.keymaps import Chord, Keymap
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.data_paths import DataPath
from rasm.addons.layout.items import Layout
from rasm.addons.layout.properties import Property
from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.lists import UIList
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declarations
from rasm.addons.screens.areas import EditorArea
from rasm.compositing.shared_effects import EffectCopy, SharedEffects
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render.delivery.deliverables import FinishedPicture
from rasm.render.paths.templates import ScenePaths
from rasm.render.sets.cameras import camera_sets
from rasm.render.sets.contents import render_set_share_contents
from rasm.render.sets.copies import render_set_remove
from rasm.render.sets.members import Members
from rasm.render.sets.sets import RenderSet
from rasm.render_jobs.outputs import Fields, NumberKey, TextKey
from rasm.review.history import HISTORY
from rasm.review.stored_renders import StoredRender

from .catalog import effect_chain
from .render import queue

# --- [VALUES] ---------------------------------------------------------------------------

effects: Final = SharedEffects(editor=effect_chain.stack_editor)

# --- [TYPES] ----------------------------------------------------------------------------


class GradeCopy(bpy.types.PropertyGroup):
    """How a grade reaches views that were changed since the last copy."""

    keep_changes: Annotated[bool, bpy.props.BoolProperty(name="Keep Changes", description="Leave what was changed in a view since it last took a grade", default=True)]


class ViewStep(bpy.types.PropertyGroup):
    """Views to move by."""

    offset: Annotated[int, bpy.props.IntProperty(name="Offset", description="Views forward, or backward below zero", default=1)]


class HasViews(Condition, frozen=True, kw_only=True):
    """Holds once there is more than one view to choose from."""

    @override
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
        return len(bpy.data.scenes) > 1

    @property
    @override
    def message(self) -> str:
        return "a second view"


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

    def made(members: Members, source: bpy.types.Scene) -> Outcome[OperatorResult]:
        return camera_sets(members, call.context).bind(
            lambda taken: combined(accumulated(map(named, (source, *taken))), accumulated(effects.remembered(addon, source, scene) for scene in taken if scene != source)).map(
                lambda *_: Finished(reports=(("INFO", f"{len(taken)} cameras have a view of their own"),)) if taken else Cancelled(reason="Every camera has a view")
            )
        )

    return queue.sets.bound(addon).bind(lambda members: members.source(call.context).bind(partial(made, members)))


@Operator.of(GradeCopy, icon="COPYDOWN")
def copy_grade(call: Call[GradeCopy]) -> Outcome[OperatorResult]:
    """Give the other views this one's effects and look. What you changed in a view since its last copy stays."""

    def copied(members: Members, scenes: tuple[bpy.types.Scene, ...], source: bpy.types.Scene) -> Outcome[OperatorResult]:
        targets = tuple(scene for scene in members.unlocked(scenes) if scene != source)
        if not targets:
            return Ok(Cancelled(reason="There is no other unlocked view"))
        outcomes = effects.copied(call.addon, source, targets, keep_changes=call.properties.keep_changes)
        done = tuple((target.name, copy) for target, outcome in zip(targets, outcomes, strict=True) for copy in outcome.to_option().to_list())
        return Finished.of(outcomes, reports=(("INFO", f"Copied the grade to {sum(copy.changed for _, copy in done)} views"), *(("INFO", kept(name, copy)) for name, copy in done if copy.kept)))

    return combined(queue.sets.bound(call.addon), listed(call.addon, call.context), context_member(call.context, bpy.types.Scene)).bind(copied)


def kept(view: str, copy: EffectCopy) -> str:
    """Names the effects a view keeps values of its own in."""
    return f"{view} keeps its own {', '.join(copy.kept)}"


@Operator.of(ViewStep, options=frozenset())
def step_view(call: Call[ViewStep]) -> Outcome[OperatorResult]:
    """Go to the next view and its latest render."""

    def stepped(scenes: tuple[bpy.types.Scene, ...], scene: bpy.types.Scene, window: bpy.types.Window) -> Outcome[OperatorResult]:
        following = scenes[(scenes.index(scene) + call.properties.offset) % len(scenes)] if scene in scenes else scenes[0]
        return write(window, {"scene": following}).map(lambda moved: Finished(reports=(("INFO", following.name),)) if bool(moved) else Cancelled(reason="This file has one view"))

    return combined(listed(call.addon, call.context), context_member(call.context, bpy.types.Scene), context_member(call.context, bpy.types.Window)).bind(stepped)


# --- [RENDERS]


def latest(addon: Addon, scene: bpy.types.Scene, /) -> Option[StoredRender]:
    """Returns the last render of a view's camera, by this session or the queue."""
    history = HISTORY[addon]
    origin = history.origin(scene)
    return option.of_optional(next((render for render in history.stored.latest(origin) if render.origin.camera_name == origin.camera_name), None))


def picture(addon: Addon, render: StoredRender, /) -> FinishedPicture:
    """Returns a stored render to deliver under the view, version and frame it was made with."""
    origin, sample = render.origin, render.sample
    return FinishedPicture(
        opened=lambda: HISTORY[addon].completed(render, PyOpenColorIO.GetCurrentConfig()),
        fields=Fields(
            texts={TextKey.SCENE: origin.scene_name, TextKey.CAMERA: origin.camera_name},
            numbers={**({} if origin.version is None else {NumberKey.VERSION: origin.version}), **({} if sample is None else {NumberKey.FRAME: sample.frame})},
        ),
    )


def on_screen(addon: Addon, context: bpy.types.Context) -> Outcome[tuple[FinishedPicture, ...]]:
    """Returns the render an Image Editor shows, or the view's latest from any other editor."""
    history = HISTORY[addon]
    shown = history.selected(context).bind(lambda _: history.shown(context).to_result_with(partial(Fault.of, Reason.ABSENT, context.space_data, member="stored render")))
    return shown.or_else_with(lambda faults: context_member(context, bpy.types.Scene).bind(lambda scene: latest(addon, scene).to_result_with(lambda: faults))).map(
        lambda render: (picture(addon, render),)
    )


def of_views(addon: Addon, context: bpy.types.Context) -> Outcome[tuple[FinishedPicture, ...]]:
    """Returns the latest render of every view that has one."""
    return (
        listed(addon, context)
        .map(lambda scenes: tuple(picture(addon, render) for scene in scenes for render in latest(addon, scene).to_list()))
        .filter_with(bool, lambda _: Fault.of(Reason.ABSENT, "Views", member="finished render"))
    )


def follow_views(addon: Addon) -> Outcome[None]:
    """Shows each editor of finished renders the latest one of its window's view, nothing while that view has none."""
    history = HISTORY[addon]

    def shows_render(image: bpy.types.Image) -> bool:
        return image.type == "RENDER_RESULT" or history.images.tag(addon.manifest.id, image).is_some()

    def followed(at: EditorArea, space: bpy.types.SpaceImageEditor) -> Outcome[None]:
        scene = at.window.scene
        with at.override:
            match latest(addon, scene):
                case Some(render) as found:
                    return Ok(None) if history.shown(bpy.context) == found else history.show(bpy.context, render).map(lambda _: None)
                case _:
                    return write(space, {"image": scene.render_image}).map(lambda _: None)

    held = ((at, at.area.spaces.active) for at in image_editors().areas())
    return accumulated(followed(at, space) for at, space in held if isinstance(space, bpy.types.SpaceImageEditor) and space.image is not None and shows_render(space.image)).map(lambda _: None)


class ViewFollower(msgspec.Struct, frozen=True):
    """Keeps editors on the view chosen in their window."""

    @staticmethod
    def declarations(addon: Addon, /) -> Declarations:
        """Watches the scene of every window."""
        return (Subscription(bpy.types.Window, ("scene",), partial(follow_views, addon)),)


# --- [DRAWING]


def draw_setup(layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
    """Offers views while the scene has cameras without one."""
    scenes = addon.log.to_option(listed(addon, context)).default_value(())
    covered = {scene.camera.data for scene in scenes if scene.camera is not None}
    waiting = sum(camera.users > 0 and camera not in covered for camera in bpy.data.cameras)
    if waiting:
        text = f"Give {waiting} More Cameras a View" if len(scenes) > 1 else f"Give {waiting + len(covered)} Cameras a View Each"
        Button(set_up_views, text=text).draw(layout, context, addon)


def draw_state(layout: bpy.types.UILayout, _context: bpy.types.Context, view: BpyStruct, addon: Addon) -> None:
    """Marks a view by its job in the queue, or by having a finished render."""
    match view:
        case bpy.types.Scene():
            layout.label(text="", icon=queue.view_icon(addon, view).default_with(lambda: "IMAGE_DATA" if latest(addon, view).is_some() else "BLANK1"))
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
                side=(Button(set_up_views, text="", icon="ADD"), Button(queue.sets.commands[render_set_remove], text=""), Button(queue.sets.commands[render_set_share_contents], text="")),
                where=lambda addon, context, _ui, scene: listed(addon, context).map(lambda scenes: scene in scenes),
                rows=4,
            ),
            visible=HasViews(),
        ),
        *queue.items,
    ),
    use_property_split=False,
)
declarations: Final = (ViewFollower(), effects, Keymap("Image", tuple((Chord(type=key), OperatorCall(step_view, {"offset": offset})) for key, offset in (("PAGE_DOWN", 1), ("PAGE_UP", -1)))))
