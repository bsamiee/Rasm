"""Cameras of a scene in the order it renders them, and a camera fitted to what it should show."""

from bisect import bisect_left
from contextlib import ExitStack
from functools import partial
from itertools import groupby

import bpy
from expression import Error, Ok, Result
from expression.extra.result import catch
from mathutils import Matrix, Vector
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.transactions import commit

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


def framed(item: bpy.types.Object, coordinates: NDArray[numpy.float32], depsgraph: bpy.types.Depsgraph) -> Outcome[None]:
    """Fits a camera and its clip planes to at least two finite world points."""
    item = original if isinstance(original := item.original, bpy.types.Object) else item

    def fitted(camera: bpy.types.Camera, points: NDArray[numpy.float32]) -> Outcome[None]:
        return (
            catch(item.camera_fit_coords, exception=RuntimeError)(depsgraph, points.ravel().tolist())
            .map_error(partial(Fault.of, BlenderReason.REFUSED, item))
            .bind(lambda fit: place_camera(item, camera, depsgraph, points, *fit))
        )

    points = (
        catch(coordinates.reshape, exception=ValueError)(-1, 3)
        .map_error(partial(Fault.of, Reason.OUTSIDE, f"{item!r} framing", member="triples of world coordinates"))
        .filter_with(lambda points: len(points) > 1 and bool(numpy.isfinite(points).all()), lambda points: Fault.of(Reason.OUTSIDE, f"{item!r} framing", points, member="two or more finite points"))
    )
    return combined(typed(bpy.types.Camera, f"{item!r}.data", item.data), points).bind(fitted)


def axial_depths(view: Matrix, points: NDArray[numpy.float32], /) -> NDArray[numpy.float64]:
    axis = numpy.asarray(view[2], dtype=numpy.float64)
    return numpy.asarray(-axis[3] - points @ axis[:3], dtype=numpy.float64)


def place_camera(item: bpy.types.Object, camera: bpy.types.Camera, depsgraph: bpy.types.Depsgraph, points: NDArray[numpy.float32], location: Vector, scale: float, /) -> Outcome[None]:
    near, far, ortho = (Descriptor.of(bpy.types.Camera, name, bpy.types.FloatProperty).prop for name in ("clip_start", "clip_end", "ortho_scale"))
    original = item.matrix_world.copy()
    basis = item.matrix_basis.copy()
    scaled = camera.type == "ORTHO"
    refused = partial(Fault.of, BlenderReason.REFUSED, item)

    def restored() -> None:
        item.matrix_basis = basis
        depsgraph.update()

    def moved(pose: Matrix) -> Result[Matrix, RuntimeError | ValueError]:
        rollback.callback(restored)
        try:
            item.matrix_world = pose
            depsgraph.update()
            return Ok(item.evaluated_get(depsgraph).matrix_world.normalized().inverted())
        except (RuntimeError, ValueError) as error:
            return Error(error)

    def clipped(view: Matrix) -> Outcome[None]:
        depths = axial_depths(view, points)
        low, high = float(depths.min()), float(depths.max())
        values: dict[str, Value] = {
            near.identifier: float(numpy.nextafter(numpy.float32(low), numpy.float32(near.hard_min))),
            far.identifier: float(numpy.nextafter(numpy.float32(high), numpy.float32(far.hard_max))),
            **({ortho.identifier: scale} if scaled else {}),
        }
        after = Snapshot.of(bpy.types.Camera, values)
        return combined(
            Ok((low, high)).filter_with(
                lambda span: near.hard_min <= span[0] <= near.hard_max and far.hard_min <= span[1] <= far.hard_max,
                lambda span: Fault.of(Reason.OUTSIDE, f"{item!r} clipping", span, member="native camera clip ranges"),
            ),
            Ok(scale).filter_with(lambda held: not scaled or held <= ortho.hard_max, lambda held: Fault.of(Reason.OUTSIDE, f"{item!r} framing", held, member=ortho.name)),
        ).bind(lambda *_: after.apply(camera, scope=rollback).outcome)

    with ExitStack() as rollback:
        outcome = catch(fit_pose, exception=ValueError)(original, points, location, near.hard_min).bind(moved).map_error(refused).bind(clipped)
        return commit(outcome, rollback)


def fit_pose(matrix: Matrix, points: NDArray[numpy.float32], location: Vector, nearest: float, /) -> Matrix:
    pose = matrix.copy()
    pose.translation = location
    frame = pose.normalized()
    view = frame.inverted()
    axis = numpy.asarray(view[2].xyz, dtype=numpy.float64)
    backward = numpy.asarray(frame.transposed()[2].xyz, dtype=numpy.float64)
    clearance = float(numpy.nextafter(numpy.float32(nearest), numpy.float32(numpy.inf)))
    distance = max(0.0, clearance - float(axial_depths(view, points).min()))
    match distance:
        case 0.0:
            return pose
        case _:
            translated = numpy.asarray(location, numpy.float64) + backward * (distance / float(axis @ backward))
            outward = numpy.nextafter(translated.astype(numpy.float32), numpy.copysign(numpy.float32(numpy.inf), axis).astype(numpy.float32))
            pose.translation = Vector(numpy.where(axis == 0.0, translated, outward).tolist())
            return pose


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["camera_cuts", "camera_type", "framed", "render_cameras"]
