"""Camera fitting, linear projection, render-view camera lookup, and camera requirements."""

from bisect import bisect_left
from collections.abc import Iterable
from contextlib import ExitStack
from functools import partial
from itertools import groupby
import math
from typing import Literal, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Result, Some
from expression.extra.result import catch
from mathutils import Matrix, Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import accumulated, Fault, joined, Outcome, paired, Reason, typed

from ..data.ids.ownership import retained
from ..data.lifecycle.identity import Identity
from ..data.rna.conditions import Setting
from ..data.rna.descriptors import Descriptor, Value
from ..data.rna.paths import RnaPath
from ..data.rna.restoration import BeforeAfter
from ..data.rna.snapshots import Snapshot
from ..errors import HostReason
from ..settings.recovery import Recovery

# --- [MODELS] ---------------------------------------------------------------------------


class CameraProjection(msgspec.Struct, frozen=True, kw_only=True):
    """Linear projection and pose that outlive the evaluated camera."""

    world_from_camera: tuple[tuple[float, ...], ...]
    clip_from_camera: tuple[tuple[float, ...], ...]
    kind: Literal["PERSP", "ORTHO"]

    @classmethod
    def from_matrices(cls, world_from_camera: Matrix, clip_from_camera: Matrix, /, *, perspective: bool) -> Self:
        """Copies camera or viewport matrices into a linear projection."""
        return cls(world_from_camera=matrix_rows(world_from_camera), clip_from_camera=matrix_rows(clip_from_camera), kind="PERSP" if perspective else "ORTHO")

    @classmethod
    def of(
        cls, camera: bpy.types.Object, depsgraph: bpy.types.Depsgraph, /, *, size: tuple[int, int], pixel_aspect: tuple[float, float] = (1.0, 1.0), engine: bpy.types.RenderEngine | None = None
    ) -> Outcome[Self]:
        """Resolves a linear camera for a raster, using the active eye when a render engine is supplied."""
        width, height = size
        scale_x, scale_y = pixel_aspect
        original = camera.original
        source = original if isinstance(original, bpy.types.Object) else camera
        evaluated = source.evaluated_get(depsgraph)
        match evaluated.data:
            case bpy.types.Camera() if engine is not None and engine.use_spherical_stereo(evaluated):
                return Error(Fault.of(Reason.OUTSIDE, camera, member="linear render-view projection"))
            case bpy.types.Camera(type=("PERSP" | "ORTHO") as kind) as lens if min(size) > 0 and all(math.isfinite(value) and value > 0.0 for value in pixel_aspect):
                projected = catch(source.calc_matrix_camera, exception=RuntimeError)(depsgraph, x=width, y=height, scale_x=scale_x, scale_y=scale_y).map_error(
                    partial(Fault.of, HostReason.REFUSED, camera, member="calc_matrix_camera")
                )
            case bpy.types.Camera(type="PERSP" | "ORTHO"):
                return Error(Fault.of(Reason.OUTSIDE, camera, (size, pixel_aspect), member="positive raster size and pixel aspect"))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, camera, member="perspective or orthographic camera"))

        def posed(matrix: Matrix) -> tuple[Matrix, Matrix]:
            if engine is None:
                return evaluated.matrix_world.normalized(), matrix
            shift = engine.camera_shift_x(evaluated) - lens.shift_x
            aspect = height * scale_y / (width * scale_x)
            view_factor = aspect if lens.sensor_fit == "VERTICAL" or (lens.sensor_fit == "AUTO" and aspect > 1.0) else 1.0
            matrix[0] -= (2.0 * shift * view_factor) * matrix[3]
            return engine.camera_model_matrix(evaluated), matrix

        return projected.bind(lambda matrix: catch(posed, exception=RuntimeError)(matrix).map_error(partial(Fault.of, HostReason.REFUSED, camera))).map(
            lambda matrices: cls.from_matrices(*matrices, perspective=kind == "PERSP")
        )

    @classmethod
    def for_scene(cls, camera: bpy.types.Object, scene: bpy.types.Scene, depsgraph: bpy.types.Depsgraph, /, *, engine: bpy.types.RenderEngine | None = None) -> Outcome[Self]:
        """Resolves the camera projection at the full render aspect."""
        render = scene.render
        return cls.of(camera, depsgraph, size=(render.resolution_x, render.resolution_y), pixel_aspect=(render.pixel_aspect_x, render.pixel_aspect_y), engine=engine)

    @classmethod
    def for_render(cls, depsgraph: bpy.types.Depsgraph, engine: bpy.types.RenderEngine, /) -> Outcome[Self]:
        """Resolves the full-frame projection of the render engine's active view."""
        return joined(
            lambda camera, scene: cls.for_scene(camera, scene, depsgraph, engine=engine),
            option.of_optional(engine.camera_override).to_result_with(partial(Fault.of, Reason.ABSENT, engine, member="camera_override")),
            option.of_optional(depsgraph.scene_eval).to_result_with(partial(Fault.of, Reason.ABSENT, depsgraph, member="scene_eval")),
        )

    @property
    def pose(self) -> Matrix:
        """Camera-to-world transform."""
        return Matrix(self.world_from_camera)

    @property
    def matrix(self) -> Matrix:
        """Camera-to-clip transform."""
        return Matrix(self.clip_from_camera)

    @property
    def view(self) -> Outcome[Matrix]:
        """World-to-camera transform."""
        return catch(self.pose.inverted, exception=ValueError)().map_error(lambda error: Fault.of(HostReason.REFUSED, "camera pose", error))

    def footprint(self, depth: float, /) -> Outcome[tuple[Vector, ...]]:
        """Returns the world-space rectangle at axial depth, counterclockwise from the lower-left corner."""

        def projected(inverse: Matrix) -> tuple[Vector, ...]:
            near = (inverse @ Vector((x, y, -1.0, 1.0)) for x, y in ((-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)))
            pose = self.pose
            return tuple(pose @ Vector((corner.x * factor, corner.y * factor, -depth)) for corner in near for factor in (-depth / corner.z if self.kind == "PERSP" else 1.0 / corner.w,))

        return (
            Ok(depth)
            .filter(lambda value: math.isfinite(value) and value > 0.0, Fault.of(Reason.OUTSIDE, "Camera footprint", depth, member="positive camera depth"))
            .bind(lambda _: catch(self.matrix.inverted, exception=ValueError)().map_error(lambda error: Fault.of(HostReason.REFUSED, "camera projection", error)))
            .map(projected)
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FRAMING]


def matrix_rows(matrix: Matrix, /) -> tuple[tuple[float, ...], ...]:
    """Copies a matrix as immutable rows."""
    return tuple(row.to_tuple() for row in matrix[:])


def viewport_camera(scene: bpy.types.Scene, space: bpy.types.SpaceView3D, /) -> Option[bpy.types.Object]:
    """Returns the camera object supplying a 3D View's camera perspective without depending on `ui/`."""
    return option.of_optional(space.camera if space.use_local_camera else scene.camera).filter(lambda item: isinstance(item.data, bpy.types.Camera))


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
    capacity = Descriptor.of(bpy.types.SceneRenderView, ("camera_suffix",), bpy.types.StringProperty).prop.length_max - 1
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
            .map_error(partial(Fault.of, HostReason.REFUSED, item))
            .bind(lambda fit: place_camera(item, camera, depsgraph, points, *fit))
        )

    points = (
        catch(coordinates.reshape, exception=ValueError)(-1, 3)
        .map_error(partial(Fault.of, Reason.OUTSIDE, f"{item!r} framing", member="triples of world coordinates"))
        .filter_with(lambda points: len(points) > 1 and bool(numpy.isfinite(points).all()), lambda points: Fault.of(Reason.OUTSIDE, f"{item!r} framing", points, member="two or more finite points"))
    )
    return joined(fitted, typed(bpy.types.Camera, f"{item!r}.data", item.data), points)


def axial_depths(view: Matrix, points: NDArray[numpy.float32], /) -> NDArray[numpy.float64]:
    axis = numpy.asarray(view[2], dtype=numpy.float64)
    return numpy.asarray(-axis[3] - points @ axis[:3], dtype=numpy.float64)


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


def place_camera(item: bpy.types.Object, camera: bpy.types.Camera, depsgraph: bpy.types.Depsgraph, points: NDArray[numpy.float32], location: Vector, scale: float, /) -> Outcome[None]:
    near, far, ortho = (Descriptor.of(bpy.types.Camera, (name,), bpy.types.FloatProperty).prop for name in ("clip_start", "clip_end", "ortho_scale"))
    original = item.matrix_world.copy()
    basis = item.matrix_basis.copy()
    scaled = camera.type == "ORTHO"
    refused = partial(Fault.of, HostReason.REFUSED, item)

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
            paired(
                Ok((low, high)).filter_with(
                    lambda span: near.hard_min <= span[0] <= near.hard_max and far.hard_min <= span[1] <= far.hard_max,
                    lambda span: Fault.of(Reason.OUTSIDE, f"{item!r} clipping", span, member="native camera clip ranges"),
                ),
                Ok(scale).filter_with(lambda held: not scaled or held <= ortho.hard_max, lambda held: Fault.of(Reason.OUTSIDE, f"{item!r} framing", held, member=ortho.name)),
            )
            .bind(lambda _: Snapshot.capture(camera, Some(after.selection(camera)), inactive=True))
            .map(lambda before: rollback.callback(before.apply, camera))
            .bind(lambda _: after.apply(camera).outcome)
        )

    with ExitStack() as rollback:
        outcome = catch(fit_pose, exception=ValueError)(original, points, location, near.hard_min).bind(moved).map_error(refused).bind(clipped)
        return retained(outcome, rollback)


# --- [REQUIREMENTS]


def camera_type(*accepted: str) -> Setting:
    """Returns condition on scene camera type."""
    return Setting(descriptor=Descriptor(root=bpy.types.Scene, owner=("camera", "data"), prop=bpy.types.Camera.bl_rna.properties["type"]), accepted=accepted)


def required(values: Snapshot, scene: bpy.types.Scene, identity: Identity, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Applies requirements to render cameras, recording earliest prior and final values."""
    return render_cameras(scene).bind(lambda cameras: _recovered(cameras, identity, scope, values)) if values.tree.rows else Ok(None)


def released(identity: Identity, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Restores prior camera values unless later edits changed them."""
    return _recovered(bpy.data.cameras, identity, scope)


def _recovered(cameras: Iterable[bpy.types.Camera], identity: Identity, scope: Option[ExitStack], values: Snapshot | None = None) -> Outcome[None]:
    recovery = Recovery.before_after(identity, "camera_prior")
    with ExitStack() as rollback:

        def edited(camera: bpy.types.Camera, prior: Option[BeforeAfter]) -> Outcome[None]:
            def applied(previous: Snapshot) -> Outcome[None]:
                rollback.callback(lambda: identity.telemetry.faulted(previous.apply(camera).outcome))
                rollback.callback(restore_receipt)
                return change().map(lambda _: None)

            def restore_receipt() -> None:
                identity.telemetry.faulted(prior.map(partial(recovery.stored.write, camera)).default_with(lambda: recovery.stored.removed(camera).map(lambda _: None)))

            match values, prior:
                case Snapshot() as wanted, _:
                    selection = wanted.selection(camera)
                    change = partial(recovery.recorded, camera, ((camera, wanted),), lambda ends: ends)
                case None, Some(receipt):
                    selection = tuple(
                        descriptor
                        for _, owner in receipt.before.rows
                        for name, ((root, path), _) in owner.rows
                        if root == camera
                        for descriptor in Descriptor.resolve(camera, (*path, *name), bpy.types.Property).to_option().to_list()
                    )
                    change = partial(recovery.reverted, camera)
                case _:
                    return Ok(None)
            return Snapshot.capture(camera, Some(selection), inactive=True).bind(applied)

        return retained(accumulated(recovery.stored.read(camera).bind(lambda prior: edited(camera, prior)) for camera in cameras).map(lambda _: None), rollback, scope)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CameraProjection", "camera_cuts", "camera_type", "framed", "matrix_rows", "released", "render_cameras", "render_views", "required", "view_cameras", "viewport_camera", "widened"]
