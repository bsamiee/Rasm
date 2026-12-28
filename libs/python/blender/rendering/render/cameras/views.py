"""Cameras of a scene in the order it renders them, and settings held on every one while a scope lasts."""

from bisect import bisect_left
from collections.abc import Callable, Iterable
from contextlib import ExitStack
from itertools import groupby

import bpy
from expression import Ok
import numpy

from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import RevertibleEdit
from rasm.records.faults import accumulated, completed, Fault, Outcome, typed
from rasm.records.transactions import unwrap

# --- [OPERATIONS] -----------------------------------------------------------------------


def camera_cuts(scene: bpy.types.Scene, /) -> tuple[tuple[int, bpy.types.Object], ...]:
    """Returns continuous camera starts in the scene's integer render frame range after time remapping."""
    markers = {marker.frame: camera for marker in reversed(scene.timeline_markers[:]) if (camera := marker.camera) is not None and not camera.hide_render}
    frames = range(scene.frame_start, scene.frame_end + 1)
    render = scene.render
    scale = numpy.float32(render.frame_map_old) / numpy.float32(render.frame_map_new)

    def evaluated(frame: int) -> int:
        return int(numpy.float32(frame) * scale)

    starts = (next(run) for _, run in groupby(sorted(markers.items()), key=lambda marker: marker[1]))
    cuts = {frames[offset]: camera for index, (time, camera) in enumerate(starts) for offset in (bisect_left(frames, time, key=evaluated) if index else 0,) if offset < len(frames)}
    return tuple(cuts.items())


def render_views(render: bpy.types.RenderSettings) -> tuple[bpy.types.SceneRenderView, ...]:
    """Returns enabled native views in render order, stereo views alone in stereo mode, empty when multiview is off."""
    return tuple(view for view in (render.views if render.views_format == "MULTIVIEW" else render.stereo_views) if view.use) if render.use_multiview else ()


def view_cameras(scene: bpy.types.Scene, cameras: tuple[bpy.types.Object, ...]) -> Outcome[dict[tuple[bpy.types.Object, bpy.types.SceneRenderView], bpy.types.Object]]:
    """Returns native cameras keyed by supplied camera and active view without calling `layer.update()`."""
    render = scene.render
    views = render_views(render)
    selected = {(camera, view): camera for camera in cameras for view in views}
    if not selected or render.views_format != "MULTIVIEW":
        return Ok(selected)
    capacity = Descriptor.of(bpy.types.SceneRenderView, "camera_suffix", bpy.types.StringProperty).prop.length_max - 1
    suffixes = sorted((view.camera_suffix.encode() for view in render.views), key=len, reverse=True)
    outputs = tuple((view, view.camera_suffix.encode()) for view in views)
    requests = {
        (camera, view): name
        for camera in cameras
        for source in (camera.name.encode(),)
        for suffix in (next((part for part in suffixes if source.endswith(part)), None),)
        if suffix is not None
        for view, output in outputs
        if (name := (source.removesuffix(suffix) + output)[:capacity])
    }
    wanted = frozenset(requests.values())
    matches = dict(reversed(tuple((key, item) for layer in scene.view_layers for item in layer.objects if (key := item.name.encode()) in wanted))) if wanted else {}
    return Ok(selected | {eye: matches[name] for eye, name in requests.items() if name in matches})


def render_cameras(scene: bpy.types.Scene) -> Outcome[tuple[bpy.types.Camera, ...]]:
    """Returns scene and frame-ordered marker camera data, including active view cameras once each."""
    bases = tuple(dict.fromkeys(item for item in (scene.camera, *(marker.camera for marker in sorted(scene.timeline_markers, key=lambda marker: marker.frame))) if item is not None))

    def selected(views: dict[tuple[bpy.types.Object, bpy.types.SceneRenderView], bpy.types.Object]) -> Outcome[tuple[bpy.types.Camera, ...]]:
        cameras = (item.data for item in bases if isinstance(item.data, bpy.types.Camera))
        return accumulated(typed(bpy.types.Camera, (view.name, item.name), item.data) for (base, view), item in views.items() if item != base).map(
            lambda matched: tuple(dict.fromkeys((*cameras, *matched)))
        )

    return view_cameras(scene, bases).bind(selected)


def camera_type(*accepted: str) -> Equals:
    """Returns condition on scene camera type."""
    return Equals(descriptor=Descriptor(root=bpy.types.Scene, owner="camera.data", prop=bpy.types.Camera.bl_rna.properties["type"]), accepted=accepted)


def required(values: Snapshot, scene: bpy.types.Scene, namespace: str, *, scope: ExitStack | None = None, report: Callable[[Outcome[None]], None] = unwrap) -> Outcome[None]:
    """Writes values to every camera a scene renders through, keeping what each held before the first write.

    With a scope, the undo steps stay there and `report` receives those Blender refuses.

    Returns:
        Nothing, or the faults of a failed write with those of undoing it.
    """
    return render_cameras(scene).bind(lambda cameras: _recovered(cameras, namespace, scope, report, values)) if values.tree.rows else Ok(None)


def released(namespace: str, *, scope: ExitStack | None = None, report: Callable[[Outcome[None]], None] = unwrap) -> Outcome[None]:
    """Gives every camera its prior values back, apart from those edited since. `scope` and `report` work as in `required`."""
    return _recovered(bpy.data.cameras, namespace, scope, report)


def _recovered(cameras: Iterable[bpy.types.Camera], namespace: str, scope: ExitStack | None, report: Callable[[Outcome[None]], None], values: Snapshot | None = None) -> Outcome[None]:
    recovery = RevertibleEdit.of(namespace, "camera_prior")
    refused: list[Fault] = []

    def written(camera: bpy.types.Camera, held: ExitStack, reported: Callable[[Outcome[None]], None]) -> Outcome[None]:
        done = recovery.revert(camera, scope=held, report=reported) if values is None else recovery.apply(camera, ((camera, values),), scope=held, report=reported)
        return done.map(lambda _: None)

    with ExitStack() as rollback:
        held, reported = (rollback, lambda answer: refused.extend(answer.swap().default_value(()))) if scope is None else (scope, report)
        done = completed(written(camera, held, reported) for camera in cameras).map(lambda _: None)
        if done.is_ok():
            rollback.pop_all()
    return done.map_error(lambda faults: (faults[0], *faults[1:], *refused))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["camera_cuts", "camera_type", "released", "render_cameras", "required"]
