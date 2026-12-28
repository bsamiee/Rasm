"""Native scene and frame selection for queued Blender jobs."""

import datetime
from enum import auto, Enum
from functools import partial
from typing import Annotated, Final

import bpy
from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import Fault, Outcome, Reason
from rasm.render_jobs.queues.inventory import FixedCamera, Frames, JobCamera, MarkedCamera, Marker
from rasm.render_sessions.setups.members import Members
from rasm.scene_editing.cameras.views import camera_cuts

# --- [TYPES] ----------------------------------------------------------------------------


class RenderScope(Enum):
    """Dispatch render scope."""

    SETS = auto()
    SCENE = auto()
    LAYER = auto()
    CAMERAS = auto()


class Dispatch(bpy.types.PropertyGroup):
    """Dispatch dialog options."""

    scope: Annotated[str, bpy.props.EnumProperty(name="Render", description="Scope queue renders", items=enum_items(RenderScope))]


class JobScope(msgspec.Struct, frozen=True, kw_only=True):
    """Planned job render scope: the scene values its job file takes before writing, and the plan positions of scopes whose frames it reads."""

    scene: str
    camera: JobCamera
    layer: str | None = None
    values: Snapshot | None = None
    prerequisites: tuple[int, ...] = ()
    version: int | None = None
    raw_frames: tuple[int, ...] = ()
    raw_source: int | None = None


class Plan(msgspec.Struct, frozen=True, kw_only=True):
    """Ordered job scopes and dispatch time."""

    moment: datetime.datetime
    scopes: tuple[JobScope, ...]


PLAN_DECODER: Final = msgspec.json.Decoder(Plan)

# --- [OPERATIONS] -----------------------------------------------------------------------


def scene_of(name: str) -> Outcome[bpy.types.Scene]:
    """Returns the scene a planned scope or job names, absent fault once it is gone."""
    return catch(lambda: bpy.data.scenes[name], exception=KeyError)().map_error(partial(Fault.of, Reason.ABSENT, bpy.data.scenes, member=name))


def ranged(scene: bpy.types.Scene) -> Frames:
    """Returns inclusive frame range and step of scene."""
    return Frames(start=scene.frame_start, end=scene.frame_end, step=scene.frame_step)


def cameras_of(bound: JobCamera) -> tuple[str, ...]:
    """Camera names the planned render can evaluate in any frame."""
    match bound:
        case FixedCamera(camera=name) | MarkedCamera(camera=str(name), markers=()):
            return (name,)
        case MarkedCamera(markers=markers):
            return tuple(dict.fromkeys(marker.camera for marker in markers))


def plan_scenes(context: bpy.types.Context, dispatch: Dispatch, moment: datetime.datetime, members: Members, /) -> Outcome[Plan]:
    """Plans the selected scenes, layer, or cameras from the active Blender context."""

    def marked(scene: bpy.types.Scene) -> MarkedCamera:
        cuts = tuple(Marker(frame=frame, camera=camera.name) for frame, camera in camera_cuts(scene))
        return MarkedCamera(camera=None if cuts or scene.camera is None else scene.camera.name, markers=cuts)

    def reached(scene: bpy.types.Scene) -> Outcome[tuple[JobScope, ...]]:
        match RenderScope[dispatch.scope]:
            case RenderScope.SETS:
                return members.rendered(context).map(
                    lambda members: tuple(JobScope(scene=held.name, layer=layer.map(lambda value: value.name).to_optional(), camera=marked(held)) for held, layer in members)
                )
            case RenderScope.SCENE:
                return Ok((JobScope(scene=scene.name, camera=marked(scene)),))
            case RenderScope.LAYER:
                return context_member(context, bpy.types.ViewLayer).map(lambda layer: (JobScope(scene=scene.name, layer=layer.name, camera=marked(scene)),))
            case RenderScope.CAMERAS:
                return Ok(tuple(JobScope(scene=scene.name, camera=FixedCamera(camera=camera.name)) for camera in context.selected_objects if isinstance(camera.data, bpy.types.Camera)))

    return (
        context_member(context, bpy.types.Scene).bind(reached).bind(lambda scopes: Ok(Plan(moment=moment, scopes=scopes)) if scopes else Error(Fault.of(Reason.ABSENT, context, member=dispatch.scope)))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Dispatch", "JobScope", "Plan", "RenderScope", "plan_scenes", "ranged"]
