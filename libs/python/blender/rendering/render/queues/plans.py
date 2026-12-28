"""What a queue renders: scenes, layers, cameras and frames chosen from the open file, and the version each output takes."""

from collections.abc import Callable, Mapping
import copy
import datetime
from enum import auto, Enum
from functools import partial, reduce
from itertools import chain, product, starmap, takewhile
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, Self

import bpy
from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Count
from rasm.records.files import RecordFile
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped
from rasm.render.cameras import camera_cuts
from rasm.render.dependencies import dependencies
from rasm.render.paths.templates import OutputPath, ScenePaths
from rasm.render.resolution.framing import Framing
from rasm.render.sets.members import Members
from rasm.render.view_layers.selection import rendered_layers
from rasm.render_jobs.outputs import NumberKey, OutputName, TextKey
from rasm.render_jobs.queues.files import Watched
from rasm.render_jobs.queues.jobs import Frames, JobCamera, Marker
from rasm.render_jobs.queues.progress import Status

# --- [VALUES] ---------------------------------------------------------------------------

SNAPSHOTS: Final = "snapshots"

# --- [TYPES] ----------------------------------------------------------------------------

type MadeFrom = tuple[str | None, Mapping[str, str | None]]
"""Hash of all the data-blocks a picture is made from, `None` where nobody can tell one, and the hash of each by its type and name."""


class RenderScope(Enum):
    """Part of the open file a queue renders."""

    SETS = auto()
    SET_LAYERS = auto()
    SCENE = auto()
    LAYER = auto()
    CAMERAS = auto()


class FrameChoice(Enum):
    """Frames each job renders."""

    CURRENT_FRAME = auto()
    FRAME_RANGE = auto()


class QueueScope(bpy.types.PropertyGroup):
    """Scenes, layers or cameras a queue renders, with their frames and tiles."""

    scope: Annotated[str, bpy.props.EnumProperty(name="Render", description="Part of the file the queue renders", items=enum_items(RenderScope))]
    frames: Annotated[
        str, bpy.props.EnumProperty(name="Frames", description="Render a still of each scene's current frame, or its frame range", items=enum_items(FrameChoice), default=FrameChoice.FRAME_RANGE.name)
    ]
    tile: Annotated[
        int,
        bpy.props.IntProperty(
            name="Tile Size", description="Side of the tiles each frame is rendered and shared in, so a stopped machine loses one tile. Whole frames at 0", subtype="PIXEL", min=0, soft_max=8192
        ),
    ]
    changed: Annotated[bool, bpy.props.BoolProperty(name="Changed Alone", description="Leave out what would come out as the last queue that finished it rendered it")]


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
        changed: Data-blocks that are others now than when a queue last wrote it, as `changed_scopes` found them.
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
    changed: tuple[str, ...] = ()

    @classmethod
    def of(cls, scene: bpy.types.Scene, /, *, layer: str | None = None, camera: str | None = None, frames: Frames | None = None, tile: int | None = None) -> Self:
        """Returns the job of a scene through its own camera and markers, or through one camera."""
        return cls(scene=scene.name, camera=scene_camera(scene) if camera is None else JobCamera(camera=camera), layer=layer, frames=frames, tile=tile)

    @property
    def title(self) -> str:
        """Names the scene and the layer."""
        return " ".join(filter(None, (self.scene, self.layer)))


class Plan(msgspec.Struct, frozen=True, kw_only=True):
    """Jobs of a queue in the order they are taken, when they were planned, and the file they are from, stated as the plan is sent."""

    moment: datetime.datetime
    scopes: tuple[JobScope, ...]
    source: str | None = None

    @property
    def title(self) -> str:
        """Names the scene and layer of the first job, with how many others there are."""
        first, *others = self.scopes
        return f"{first.title} and {len(others)} more" if others else first.title


class VersionReservations(msgspec.Struct, frozen=True, kw_only=True):
    """Next unclaimed takes by output name and fixed template fields."""

    next: Mapping[str, int] = MappingProxyType({})


class _Claim(msgspec.Struct, frozen=True, kw_only=True):
    """What a scope needs of the versions under its output folder: names its paths take without number and date, and the first number free on disk."""

    index: int
    template: tuple[Path, OutputName]
    keys: tuple[str, ...]
    step: int
    free: int

    @classmethod
    def of(cls, index: int, scope: JobScope, scene: bpy.types.Scene, path: OutputPath, /) -> Self:
        """Reads the paths a scope writes, one for each camera and layer its template tells apart."""
        keys, fixed = path.name.keys, path.name.keys - {TextKey.DATE}
        layers = tuple(layer.name for layer in rendered_layers(scene)) if scope.layer is None else (scope.layer,)
        varied = (tuple((key, name) for name in names) for key, names in ((TextKey.CAMERA, scope.camera.names), (TextKey.LAYER, layers)) if names and key in keys)
        selections = tuple(copy.replace(path.fields, texts={**path.fields.texts, **dict(row)}) for row in product(*varied))
        return cls(
            index=index,
            template=(path.base.resolve(), path.name),
            keys=tuple(content_hash(OutputName, path.name, tuple(sorted((key, value) for key, value in fields.texts.items() if key in fixed))).hex() for fields in selections),
            step=1 + bool(scope.raw_frames),
            free=max(path.version if scope.version is None else scope.version, path.next_version(scene, selections=selections)),
        )

    def needed(self, held: VersionReservations, /) -> int:
        """Returns the first number nobody took."""
        return max(self.free, *(held.next.get(key, 1) for key in self.keys))


# --- [OPERATIONS] -----------------------------------------------------------------------


def scene_of(name: str) -> Outcome[bpy.types.Scene]:
    """Returns the scene a planned scope or job names, absent fault once it is gone."""
    return catch(lambda: bpy.data.scenes[name], exception=KeyError)().map_error(partial(Fault.of, Reason.ABSENT, bpy.data.scenes, member=name))


def ranged(scene: bpy.types.Scene) -> Frames:
    """Returns inclusive frame range and step of scene."""
    return Frames(start=scene.frame_start, end=scene.frame_end, step=scene.frame_step)


def scene_camera(scene: bpy.types.Scene, /) -> JobCamera:
    """Returns the cameras a scene renders through as its markers switch them."""
    cuts = tuple(Marker(frame=frame, camera=camera.name) for frame, camera in camera_cuts(scene))
    return JobCamera(camera=None if cuts or scene.camera is None else scene.camera.name, markers=cuts)


def usual_frames(scene: bpy.types.Scene, /) -> FrameChoice:
    """Returns what a queue of the open file most likely renders: its range where something is animated or a marker cuts to another camera, else a still."""
    return FrameChoice.FRAME_RANGE if any(action.users for action in bpy.data.actions) or len(camera_cuts(scene)) > 1 else FrameChoice.CURRENT_FRAME


def plan_scenes(context: bpy.types.Context, chosen: QueueScope, members: Members, /) -> Outcome[Plan]:
    """Plans the sets, scene, layer or selected cameras of a context, as it is now."""
    still = FrameChoice[chosen.frames] is FrameChoice.CURRENT_FRAME

    def job(scene: bpy.types.Scene, *, layer: str | None = None, camera: str | None = None) -> JobScope:
        now = scene.frame_current
        return JobScope.of(scene, layer=layer, camera=camera, frames=Frames(start=now, end=now, step=1) if still else None, tile=chosen.tile or None)

    def reached(scene: bpy.types.Scene) -> Outcome[tuple[JobScope, ...]]:
        match RenderScope[chosen.scope]:
            case RenderScope.SETS:
                return members.rendered(context).map(lambda rows: tuple(job(held, layer=layer.map(lambda value: value.name).to_optional()) for held, layer in rows))
            case RenderScope.SET_LAYERS:
                return members.rendered(context).map(lambda rows: tuple(job(held, layer=layer.name) for held in dict.fromkeys(scene for scene, _ in rows) for layer in rendered_layers(held)))
            case RenderScope.SCENE:
                return Ok((job(scene),))
            case RenderScope.LAYER:
                return context_member(context, bpy.types.ViewLayer).map(lambda layer: (job(scene, layer=layer.name),))
            case RenderScope.CAMERAS:
                return Ok(tuple(job(scene, camera=camera.name) for camera in context.selected_objects if isinstance(camera.data, bpy.types.Camera)))

    scopes = context_member(context, bpy.types.Scene).bind(reached).filter_with(bool, lambda _: Fault.of(Reason.ABSENT, context, member=chosen.scope))
    return scopes.map(lambda held: Plan(moment=datetime.datetime.now(datetime.UTC), scopes=held))


# --- [CHANGES]


def made_from(scopes: tuple[JobScope, ...], /) -> Outcome[tuple[MadeFrom, ...]]:
    """Returns the data-blocks that the pictures of each scope are made from, under a hash of all of them that is `None` where nobody can tell one."""

    def hashed(scope: JobScope, blocks: Mapping[str, str | None]) -> MadeFrom:
        return None if None in blocks.values() else content_hash(JobScope, scope.values, blocks).hex(), blocks

    def part(scope: JobScope) -> Outcome[tuple[bpy.types.Scene, str | None, *tuple[bpy.types.Object, ...]]]:
        cameras = (camera for name in scope.camera.names if (camera := bpy.data.objects.get(name)) is not None)
        return scene_of(scope.scene).map(lambda scene: (scene, scope.layer, *cameras))

    parts = accumulated(map(part, scopes))
    return parts.bind(lambda held: dependencies(*held)).map(lambda found: tuple(map(hashed, scopes, found)))


def changed_scopes(
    scopes: tuple[JobScope, ...], runs: tuple[Watched, ...], /, *, framing: Callable[[bpy.types.Scene], Outcome[Framing]] = lambda scene: Ok(Framing.of(scene.render))
) -> Outcome[tuple[JobScope, ...]]:
    """Leaves out each scope whose pictures would come out as the queues that last wrote its frames rendered them, by the data as it stands, `dependencies` says how.

    Args:
        scopes: What a queue would render.
        runs: Queues sent before, the last one first.
        framing: Framing a scene renders with.

    Returns:
        The other scopes, each with the data-blocks that changed since, or with none where some of these frames were never finished at this size, or the faults of a scene.
    """

    def compared(scope: JobScope, made: MadeFrom, scene: bpy.types.Scene, frame: Framing) -> JobScope | None:
        key, blocks = made
        wanted, frames = (scope.scene, scope.layer, scope.camera, frame.pixels()), frozenset((scope.frames or ranged(scene)).numbers)
        wrote = tuple(
            (run.queue, job, state.status)
            for run in runs
            for name, job in run.queue.keyed.items()
            if (job.scene, job.layer, job.camera, job.pixels) == wanted and not frames.isdisjoint(job.frames.numbers) and (state := run.progress.job(run.queue, name)).frames
        )
        same = tuple(takewhile(lambda row: key is not None and row[1].made_from == key and row[2] is Status.SUCCEEDED, wrote))
        if frames.issubset(chain.from_iterable(job.frames.numbers for _, job, _ in same)):
            return None
        before = next((queue.data_blocks for queue, _, _ in wrote[len(same) :]), blocks)
        return copy.replace(scope, changed=tuple(sorted(name for name, digest in blocks.items() if digest is None or before.get(name) != digest)) if wrote else ())

    def told(scope: JobScope, made: MadeFrom) -> Outcome[JobScope | None]:
        return scene_of(scope.scene).bind(lambda scene: framing(scene).map(partial(compared, scope, made, scene)))

    return made_from(scopes).bind(lambda held: accumulated(map(told, scopes, held))).map(lambda found: tuple(scope for scope in found if scope is not None))


# --- [VERSIONS]


def reserved(plan: Plan, addon: Addon, *, source: Path | None = None) -> Outcome[Plan]:
    """Gives every scope of a plan its version before any file is written, one number for all that share a template.

    That is the highest one any of them needs, so views rendered together are delivered together. Scopes whose paths would be the same take numbers after it, and a job
    that reads the frames of another takes the one after that job's.

    Returns:
        The plan with its versions, or the faults of a scene, a template or the record of taken numbers.
    """
    day = plan.moment.astimezone().date()

    def claimed(index: int, scope: JobScope) -> Outcome[tuple[_Claim, ...]]:
        def read(scene: bpy.types.Scene, path: OutputPath) -> Outcome[tuple[_Claim, ...]]:
            match NumberKey.VERSION in path.name.keys, scope.raw_frames:
                case True, _:
                    return Ok((_Claim.of(index, scope, scene, path),))
                case _, ():
                    return Ok(())
                case _:
                    return Error(Fault.of(Reason.ABSENT, scene, member="version field in temporal output template"))

        return scene_of(scope.scene).bind(lambda scene: ScenePaths.path(addon, scene, day=day, file=source).bind(partial(read, scene))) if scope.raw_source is None else Ok(())

    def numbered(claims: tuple[tuple[_Claim, ...], ...]) -> Outcome[Plan]:
        shared = grouped((claim.template, claim) for held in claims for claim in held)
        return accumulated(_reserve(base, held) for (base, _), held in shared.items()).map(lambda found: _with_versions(plan, dict(chain.from_iterable(found))))

    return (
        Ok(plan.scopes)
        .filter_with(
            lambda scopes: {scope.raw_source for scope in scopes} <= {None, *(index for index, scope in enumerate(scopes) if scope.raw_frames)},
            lambda _: Fault.of(Reason.INVALID, plan, member="temporal producer position"),
        )
        .bind(lambda scopes: accumulated(starmap(claimed, enumerate(scopes))))
        .bind(numbered)
    )


def _reserve(base: Path, claims: tuple[_Claim, ...], /) -> Outcome[tuple[tuple[int, int], ...]]:
    taken = RecordFile(path=base / SNAPSHOTS / ".versions.json", decoder=msgspec.json.Decoder(VersionReservations))

    def placed(earlier: tuple[Mapping[str, int], tuple[int, ...]], claim: _Claim) -> tuple[Mapping[str, int], tuple[int, ...]]:
        """Puts a claim after the ones before it that would write the same paths."""
        ends, offsets = earlier
        offset = max((ends.get(key, 0) for key in claim.keys), default=0)
        return {**ends, **dict.fromkeys(claim.keys, offset + claim.step)}, (*offsets, offset)

    initial: tuple[Mapping[str, int], tuple[int, ...]] = ({}, ())
    ends, offsets = reduce(placed, claims, initial)

    def reserve(held: VersionReservations) -> Outcome[VersionReservations]:
        first = max(claim.needed(held) for claim in claims)
        return Ok(VersionReservations(next={**held.next, **{key: first + end for key, end in ends.items()}}))

    key, end = next(iter(ends.items()))
    return taken.update(reserve, initial=VersionReservations()).map(lambda update: tuple((claim.index, update.after.next[key] - end + offset) for claim, offset in zip(claims, offsets, strict=True)))


def _with_versions(plan: Plan, versions: Mapping[int, int], /) -> Plan:
    def numbered(index: int, scope: JobScope) -> JobScope:
        source = index if scope.raw_source is None else scope.raw_source
        return copy.replace(scope, version=versions[source] + (source != index)) if source in versions else scope

    return copy.replace(plan, scopes=tuple(starmap(numbered, enumerate(plan.scopes))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["JobScope", "Plan", "RenderScope", "changed_scopes"]
