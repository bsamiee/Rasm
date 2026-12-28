"""Fit native camera optics and clipping to world geometry."""

from contextlib import ExitStack
from functools import partial
import math

import bpy
from expression import Error, NOTHING, Ok, Option, Result, Some
from expression.extra.result import catch
from mathutils import Matrix, Vector
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import combined, Fault, Outcome, Reason, typed
from rasm.records.transactions import commit

# --- [OPERATIONS] -----------------------------------------------------------------------


def widened(camera: bpy.types.Camera, factor: float) -> Option[Snapshot]:
    """Returns a wider camera snapshot preserving field center and stereo convergence, `Nothing` for panoramic cameras."""
    match camera.type, camera.sensor_fit:
        case "ORTHO", _:
            optic = (("ortho_scale", camera.ortho_scale),)
        case "PERSP", "VERTICAL":
            optic = (("sensor_width", camera.sensor_width), ("sensor_height", camera.sensor_height))
        case "PERSP", _:
            optic = (("sensor_width", camera.sensor_width),)
        case _:
            return NOTHING
    return (
        Some(factor)
        .filter(lambda scale: scale > 0.0 and math.isfinite(scale))
        .map(lambda scale: Snapshot.of(bpy.types.Camera, {**{(path,): size * scale for path, size in optic}, ("shift_x",): camera.shift_x / scale, ("shift_y",): camera.shift_y / scale}))
    )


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
    near, far, ortho = (Descriptor.of(bpy.types.Camera, (name,), bpy.types.FloatProperty).prop for name in ("clip_start", "clip_end", "ortho_scale"))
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
        values: dict[RnaPath, Value] = {
            (near.identifier,): float(numpy.nextafter(numpy.float32(low), numpy.float32(near.hard_min))),
            (far.identifier,): float(numpy.nextafter(numpy.float32(high), numpy.float32(far.hard_max))),
            **({(ortho.identifier,): scale} if scaled else {}),
        }
        after = Snapshot.of(bpy.types.Camera, values)
        return (
            combined(
                Ok((low, high)).filter_with(
                    lambda span: near.hard_min <= span[0] <= near.hard_max and far.hard_min <= span[1] <= far.hard_max,
                    lambda span: Fault.of(Reason.OUTSIDE, f"{item!r} clipping", span, member="native camera clip ranges"),
                ),
                Ok(scale).filter_with(lambda held: not scaled or held <= ortho.hard_max, lambda held: Fault.of(Reason.OUTSIDE, f"{item!r} framing", held, member=ortho.name)),
            )
            .bind(lambda *_: Snapshot.capture(camera, Some(after.selection(camera)), inactive=True))
            .map(lambda before: rollback.callback(before.apply, camera))
            .bind(lambda _: after.apply(camera).outcome)
        )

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

__all__ = ["framed", "widened"]
