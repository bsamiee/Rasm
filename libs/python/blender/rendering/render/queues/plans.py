"""Native scene and frame selection for queued Blender jobs."""

import datetime
from enum import auto, Enum
from functools import partial
from typing import Annotated, Final, Self

import bpy
from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count
from rasm.render.cameras.views import camera_cuts
from rasm.render.sets.members import Members
from rasm.render_jobs.queues.inventory import FixedCamera, Frames, JobCamera, MarkedCamera, Marker

# --- [TYPES] ----------------------------------------------------------------------------


class RenderScope(Enum):
    """Dispatch render scope."""

    SETS = auto()
    SCENE = auto()
    LAYER = auto()
    CAMERAS = auto()


class FrameChoice(Enum):
    """Frames each job renders."""

    CURRENT_FRAME = auto()
    FRAME_RANGE = auto()


class Dispatch(bpy.types.PropertyGroup):
    """Dispatch dialog options."""

    scope: Annotated[str, bpy.props.EnumProperty(name="Render", description="Scope queue renders", items=enum_items(RenderScope))]
    frames: Annotated[
        str, bpy.props.EnumProperty(name="Frames", description="Render a still of each scene's current frame, or its frame range", items=enum_items(FrameChoice), default=FrameChoice.FRAME_RANGE.name)
    ]
    tile: Annotated[
        int,
        bpy.props.IntProperty(
            name="Tile Size", description="Side of the tiles each frame is rendered and shared in, so a stopped machine loses one tile. Whole frames at 0", subtype="PIXEL", min=0, soft_max=8192
        ),
    ]


class JobScope(msgspec.Struct, frozen=True, kw_only=True):
    """What one job of a queue renders.

    Attributes:
        scene: Name of the scene.
        camera: Camera of each frame.
        layer: View layer rendered alone, `None` for those in use.
        frames: Frames of the job, `None` for the scene's own range.
        tile: Side of the tiles each frame is rendered in, in pixels, `None` for whole frames. A machine that stops loses one tile, and one with little memory takes part in a large frame.
        values: Values the scene takes first.
        prerequisites: Positions in the plan of the jobs done before this one.
        version: Number in its output path, given when the plan is sent.
        raw_frames: Frames whose passes stay on disk for another job.
        raw_source: Position in the plan of the job whose passes it reads.
    """

    scene: str
    camera: JobCamera
    layer: str | None = None
    frames: Frames | None = None
    tile: Count | None = None
    values: Snapshot | None = None
    prerequisites: tuple[int, ...] = ()
    version: int | None = None
    raw_frames: tuple[int, ...] = ()
    raw_source: int | None = None

    @classmethod
    def of(cls, scene: bpy.types.Scene, /, *, layer: str | None = None, camera: str | None = None, frames: Frames | None = None, tile: int | None = None) -> Self:
        """Returns the job of a scene through its own camera and markers, or through one camera."""
        return cls(scene=scene.name, camera=scene_camera(scene) if camera is None else FixedCamera(camera=camera), layer=layer, frames=frames, tile=tile)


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


def scene_camera(scene: bpy.types.Scene, /) -> MarkedCamera:
    """Returns the cameras a scene renders through as its markers switch them."""
    cuts = tuple(Marker(frame=frame, camera=camera.name) for frame, camera in camera_cuts(scene))
    return MarkedCamera(camera=None if cuts or scene.camera is None else scene.camera.name, markers=cuts)


def usual_frames(scene: bpy.types.Scene, /) -> FrameChoice:
    """Returns what a queue of the open file most likely renders: its range where something is animated or a marker cuts to another camera, else a still."""
    return FrameChoice.FRAME_RANGE if any(action.users for action in bpy.data.actions) or len(camera_cuts(scene)) > 1 else FrameChoice.CURRENT_FRAME


def plan_scenes(context: bpy.types.Context, dispatch: Dispatch, moment: datetime.datetime, members: Members, /) -> Outcome[Plan]:
    """Plans the selected scenes, layer, or cameras from the active Blender context."""
    still = FrameChoice[dispatch.frames] is FrameChoice.CURRENT_FRAME

    def job(scene: bpy.types.Scene, *, layer: str | None = None, camera: str | None = None) -> JobScope:
        now = scene.frame_current
        return JobScope.of(scene, layer=layer, camera=camera, frames=Frames(start=now, end=now, step=1) if still else None, tile=dispatch.tile or None)

    def reached(scene: bpy.types.Scene) -> Outcome[tuple[JobScope, ...]]:
        match RenderScope[dispatch.scope]:
            case RenderScope.SETS:
                return members.rendered(context).map(lambda rows: tuple(job(held, layer=layer.map(lambda value: value.name).to_optional()) for held, layer in rows))
            case RenderScope.SCENE:
                return Ok((job(scene),))
            case RenderScope.LAYER:
                return context_member(context, bpy.types.ViewLayer).map(lambda layer: (job(scene, layer=layer.name),))
            case RenderScope.CAMERAS:
                return Ok(tuple(job(scene, camera=camera.name) for camera in context.selected_objects if isinstance(camera.data, bpy.types.Camera)))

    return (
        context_member(context, bpy.types.Scene).bind(reached).bind(lambda scopes: Ok(Plan(moment=moment, scopes=scopes)) if scopes else Error(Fault.of(Reason.ABSENT, context, member=dispatch.scope)))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Dispatch", "JobScope", "Plan", "RenderScope", "plan_scenes", "ranged"]
