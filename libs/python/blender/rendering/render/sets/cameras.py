"""Render sets that each render one camera of a scene."""

from contextlib import ExitStack
from functools import partial

import bpy
from expression import Ok, Some

from rasm.addons.operators.operator import Call
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import assigned, edited
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.transactions import commit
from rasm.render.sets.copies import added
from rasm.render.sets.members import Form, Members

# --- [OPERATIONS] -----------------------------------------------------------------------


def camera_sets(members: Members, context: bpy.types.Context, /) -> Outcome[tuple[bpy.types.Scene, ...]]:
    """Gives each camera of the source scene that no member renders a member of its own, a copy of the source named after the camera.

    Members share every object and light, and each has its own effects, render slots and output settings. A source without a camera takes the first itself.

    Returns:
        The members that took a camera, none of them left behind when one fails.
    """

    def rendering(camera: bpy.types.Object, scene: bpy.types.Scene) -> Outcome[bpy.types.Scene]:
        unbound = {("timeline_markers", index, "camera"): None for index in range(len(scene.timeline_markers))}
        return assigned(scene, {("camera",): IdName.of(camera), **unbound}).map(lambda _: scene)

    def divided(scenes: tuple[bpy.types.Scene, ...], manager: bpy.types.WindowManager) -> Outcome[tuple[bpy.types.Scene, ...]]:
        source, rendered = scenes[0], frozenset(scene.camera for scene in scenes)
        waiting = tuple(item for item in source.objects if isinstance(item.data, bpy.types.Camera) and not item.hide_render and item not in rendered)
        own, others = (waiting[:1], waiting[1:]) if source.camera is None else ((), waiting)
        with ExitStack() as rollback:
            return commit(
                combined(
                    accumulated(edited(rollback, source, {"camera": camera}).map(lambda _: source) for camera in own),
                    accumulated(added(members, source, camera.name, Some(rollback)).bind(partial(rendering, camera)) for camera in others),
                    edited(rollback, members.sets.struct(manager), {"form": Form.COPIES.name}) if waiting else Ok(None),
                ).map(lambda taken, copies, _: (*taken, *copies)),
                rollback,
            )

    return combined(members.copies(context), context_member(context, bpy.types.WindowManager)).bind(divided)


# --- [COMMANDS]


def render_set_cameras(members: Members, call: Call) -> Outcome[OperatorResult]:
    """Adds a render set for each camera of the scene."""
    return camera_sets(members, call.context).map(
        lambda taken: Finished(reports=(("INFO", f"{len(taken)} cameras have a render set of their own"),)) if taken else Cancelled(reason="Every camera has a render set")
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["camera_sets", "render_set_cameras"]
