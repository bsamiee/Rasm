"""Camera fitting, linear projection, render-view camera lookup, and camera requirements."""

from contextlib import ExitStack
from functools import partial
import math
from typing import Final, Literal, Self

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

# --- [CONSTANTS] ------------------------------------------------------------------------

PRIORS: Final = "camera_prior"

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
    def of(cls, camera: bpy.types.Object, depsgraph: bpy.types.Depsgraph, /, *, size: tuple[int, int], pixel_aspect: tuple[float, float] = (1.0, 1.0)) -> Outcome[Self]:
        """Resolves the evaluated base lens and pose for a full raster."""
        width, height = size
        scale_x, scale_y = pixel_aspect
        original = camera.original
        source = original if isinstance(original, bpy.types.Object) else camera
        match source.evaluated_get(depsgraph), min(size) > 0 and all(math.isfinite(value) and value > 0.0 for value in pixel_aspect):
            case bpy.types.Object(data=bpy.types.Camera(type=("PERSP" | "ORTHO") as kind)) as evaluated, True:
                return (
                    catch(source.calc_matrix_camera, exception=RuntimeError)(depsgraph, x=width, y=height, scale_x=scale_x, scale_y=scale_y)
                    .map_error(lambda error: Fault.of(HostReason.REFUSED, camera, error, member="calc_matrix_camera"))
                    .map(lambda matrix: cls.from_matrices(evaluated.matrix_world.normalized(), matrix, perspective=kind == "PERSP"))
                )
            case bpy.types.Object(data=bpy.types.Camera(type="PERSP" | "ORTHO")), False:
                return Error(Fault.of(Reason.OUTSIDE, camera, (size, pixel_aspect), member="positive raster size and pixel aspect"))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, camera, member="perspective or orthographic camera"))

    @classmethod
    def for_scene(cls, camera: bpy.types.Object, scene: bpy.types.Scene, depsgraph: bpy.types.Depsgraph, /) -> Outcome[Self]:
        """Resolves the base camera projection at the full render aspect."""
        render = scene.render
        return cls.of(camera, depsgraph, size=(render.resolution_x, render.resolution_y), pixel_aspect=(render.pixel_aspect_x, render.pixel_aspect_y))

    @classmethod
    def for_render(cls, camera: bpy.types.Object, depsgraph: bpy.types.Depsgraph, engine: bpy.types.RenderEngine, /) -> Outcome[Self]:
        """Resolves a full-frame projection from the render engine's active eye and its selected camera."""

        def resolved(scene: bpy.types.Scene) -> Outcome[Self]:
            render = scene.render
            width, height = (max(1, extent * render.resolution_percentage // 100) for extent in (render.resolution_x, render.resolution_y))
            scale_x, scale_y = render.pixel_aspect_x, render.pixel_aspect_y
            evaluated = camera.evaluated_get(depsgraph)

            def projected(base: Self, lens: bpy.types.Camera, /) -> Self:
                pose = engine.camera_model_matrix(evaluated)
                shift = engine.camera_shift_x(evaluated) - lens.shift_x
                aspect = height * scale_y / (width * scale_x)
                view_factor = aspect if lens.sensor_fit == "VERTICAL" or (lens.sensor_fit == "AUTO" and aspect > 1.0) else 1.0
                delta = 2.0 * shift * view_factor
                matrix = base.matrix
                match base.kind:
                    case "PERSP":
                        matrix[0][2] += delta
                    case "ORTHO":
                        matrix[0][3] -= delta
                return cls.from_matrices(pose, matrix, perspective=base.kind == "PERSP")

            match evaluated.data:
                case bpy.types.Camera() as lens if not engine.use_spherical_stereo(evaluated):
                    return cls.of(camera, depsgraph, size=(width, height), pixel_aspect=(scale_x, scale_y)).bind(
                        lambda base: catch(projected, exception=RuntimeError)(base, lens).map_error(partial(Fault.of, HostReason.REFUSED, camera))
                    )
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, camera, member="linear render-view projection"))

        return option.of_optional(depsgraph.scene_eval).to_result_with(lambda: Fault.of(Reason.ABSENT, depsgraph, member="scene_eval")).bind(resolved)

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


def render_views(render: bpy.types.RenderSettings) -> tuple[bpy.types.SceneRenderView, ...]:
    """Returns enabled native views in render order, stereo views alone in stereo mode, empty when multiview is off."""
    return tuple(view for view in (render.views if render.views_format == "MULTIVIEW" else render.stereo_views) if view.use) if render.use_multiview else ()


def view_cameras(scene: bpy.types.Scene, cameras: tuple[bpy.types.Object, ...]) -> Outcome[dict[tuple[bpy.types.Object, bpy.types.SceneRenderView], bpy.types.Object]]:
    """Returns native cameras keyed by supplied camera and active view without calling `layer.update()`."""
    views = render_views(scene.render) if cameras else ()
    match views:
        case (_, *_) if scene.render.views_format == "MULTIVIEW":
            capacity = Descriptor.of(bpy.types.SceneRenderView, ("camera_suffix",), bpy.types.StringProperty).prop.length_max
            suffixes = tuple(view.camera_suffix for view in scene.render.views)
            requests = tuple(
                (camera, view, prefix.map(lambda prefix: (prefix + view.camera_suffix).encode()[: capacity - 1]))
                for camera in cameras
                for name in (camera.name,)
                for prefix in (option.of_optional(max((suffix for suffix in suffixes if name.endswith(suffix)), key=len, default=None)).map(name.removesuffix),)
                for view in views
            )
            wanted = frozenset(key for _, _, request in requests for key in request.to_list() if key)
            matches = dict(reversed(tuple((key, item) for layer in scene.view_layers for item in layer.objects if (key := item.name.encode()) in wanted))) if wanted else {}
            return Ok({(camera, view): request.map(lambda key: matches.get(key, camera)).default_value(camera) for camera, view, request in requests})
        case _:
            return Ok({(camera, view): camera for camera in cameras for view in views})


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

    def fitted(camera: bpy.types.Camera, points: NDArray[numpy.float32]) -> Outcome[None]:
        vectors = tuple(Vector(point) for point in points)
        return (
            catch(item.camera_fit_coords, exception=RuntimeError)(depsgraph, points.ravel().tolist())
            .map_error(partial(Fault.of, HostReason.REFUSED, item))
            .bind(lambda fit: place_camera(item, camera, depsgraph, vectors, *fit))
        )

    points = (
        catch(coordinates.reshape, exception=ValueError)(-1, 3)
        .map_error(partial(Fault.of, Reason.OUTSIDE, f"{item!r} framing", member="triples of world coordinates"))
        .filter_with(lambda points: len(points) > 1 and bool(numpy.isfinite(points).all()), lambda points: Fault.of(Reason.OUTSIDE, f"{item!r} framing", points, member="two or more finite points"))
    )
    return joined(fitted, typed(bpy.types.Camera, f"{item!r}.data", item.data), points)


def fit_pose(matrix: Matrix, points: tuple[Vector, ...], location: Vector, nearest: float, /) -> Matrix:
    pose = matrix.copy()
    pose.translation = location
    frame = pose.normalized()
    view = frame.inverted()
    axis = numpy.asarray(view, numpy.float64)[2, :3]
    backward = numpy.asarray(frame, numpy.float64)[:3, 2]
    clearance = float(numpy.nextafter(numpy.float32(nearest), numpy.float32(numpy.inf)))
    distance = max(0.0, clearance - min(-(view @ point).z for point in points))
    match distance:
        case 0.0:
            return pose
        case _:
            translated = numpy.asarray(location, numpy.float64) + backward * (distance / float(axis @ backward))
            outward = numpy.nextafter(translated.astype(numpy.float32), numpy.copysign(numpy.float32(numpy.inf), axis).astype(numpy.float32))
            pose.translation = Vector(numpy.where(axis == 0.0, translated, outward).tolist())
            return pose


def place_camera(item: bpy.types.Object, camera: bpy.types.Camera, depsgraph: bpy.types.Depsgraph, points: tuple[Vector, ...], location: Vector, scale: float, /) -> Outcome[None]:
    near, far, ortho = (Descriptor.of(bpy.types.Camera, (name,), bpy.types.FloatProperty).prop for name in ("clip_start", "clip_end", "ortho_scale"))
    original = item.matrix_world.copy()
    scaled = camera.type == "ORTHO"
    refused = partial(Fault.of, HostReason.REFUSED, item)

    def moved(pose: Matrix) -> Result[Matrix, RuntimeError | ValueError]:
        try:
            item.matrix_world = pose
            depsgraph.update()
            return Ok(item.evaluated_get(depsgraph).matrix_world.normalized().inverted())
        except (RuntimeError, ValueError) as error:
            return Error(error)

    def clipped(view: Matrix) -> Outcome[None]:
        depths = tuple(-(view @ point).z for point in points)
        low, high = min(depths), max(depths)
        values: dict[RnaPath, Value] = {
            (near.identifier,): float(numpy.nextafter(numpy.float32(low), numpy.float32(near.hard_min))),
            (far.identifier,): float(numpy.nextafter(numpy.float32(high), numpy.float32(far.hard_max))),
            **({(ortho.identifier,): scale} if scaled else {}),
        }
        return paired(
            Ok((low, high)).filter_with(
                lambda span: near.hard_min <= span[0] <= near.hard_max and far.hard_min <= span[1] <= far.hard_max,
                lambda span: Fault.of(Reason.OUTSIDE, f"{item!r} clipping", span, member="native camera clip ranges"),
            ),
            Ok(scale).filter_with(lambda held: not scaled or held <= ortho.hard_max, lambda held: Fault.of(Reason.OUTSIDE, f"{item!r} framing", held, member=ortho.name)),
        ).bind(lambda _: Snapshot.of(bpy.types.Camera, values).apply(camera).outcome.map(lambda _: None))

    def restored() -> None:
        item.matrix_world = original
        depsgraph.update()

    def applied(pose: Matrix) -> Outcome[None]:
        with ExitStack() as rollback:
            rollback.callback(restored)
            return retained(moved(pose).map_error(refused).bind(clipped), rollback)

    return catch(fit_pose, exception=ValueError)(original, points, location, near.hard_min).map_error(refused).bind(applied)


# --- [REQUIREMENTS]


def camera_type(*accepted: str) -> Setting:
    """Returns condition on scene camera type."""
    return Setting(descriptor=Descriptor(root=bpy.types.Scene, owner=("camera", "data"), prop=bpy.types.Camera.bl_rna.properties["type"]), accepted=accepted)


def required(values: Snapshot, scene: bpy.types.Scene, identity: Identity, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Applies requirements to render cameras, recording earliest prior and final values."""
    recovery = Recovery.before_after(identity, PRIORS)

    def required_on(cameras: tuple[bpy.types.Camera, ...]) -> Outcome[None]:
        with ExitStack() as rollback:

            def applied(camera: bpy.types.Camera) -> Outcome[None]:
                def written(previous: Snapshot, receipt: Option[BeforeAfter]) -> Outcome[None]:
                    rollback.callback(lambda: identity.telemetry.faulted(previous.apply(camera).outcome))
                    rollback.callback(
                        lambda: identity.telemetry.faulted(receipt.map(lambda record: recovery.stored.write(camera, record)).default_with(lambda: recovery.stored.removed(camera).map(lambda _: None)))
                    )
                    return recovery.recorded(camera, ((camera, values),), lambda ends: ends).map(lambda _: None)

                return joined(written, Snapshot.capture(camera, Some(values.selection(camera)), inactive=True), recovery.stored.read(camera))

            return retained(accumulated(map(applied, cameras)).map(lambda _: None), rollback, scope)

    return render_cameras(scene).bind(required_on) if values.tree.rows else Ok(None)


def released(identity: Identity, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Restores prior camera values unless later edits changed them."""
    recovery = Recovery.before_after(identity, PRIORS)
    with ExitStack() as rollback:

        def restore(camera: bpy.types.Camera) -> Outcome[None]:
            def backed(receipt: BeforeAfter) -> Outcome[None]:
                selection = tuple(
                    descriptor
                    for _, owner in receipt.before.rows
                    for name, ((root, path), _) in owner.rows
                    if root == camera
                    for descriptor in Descriptor.resolve(camera, (*path, *name), bpy.types.Property).to_option().to_list()
                )

                def reverted(previous: Snapshot) -> Outcome[None]:
                    rollback.callback(lambda: identity.telemetry.faulted(previous.apply(camera).outcome))
                    rollback.callback(lambda: identity.telemetry.faulted(recovery.stored.write(camera, receipt)))
                    return receipt.restored().bind(lambda _: recovery.stored.removed(camera)).map(lambda _: None)

                return Snapshot.capture(camera, Some(selection), inactive=True).bind(reverted)

            return recovery.stored.read(camera).bind(lambda held: held.map(backed).default_value(Ok(None)))

        return retained(accumulated(map(restore, bpy.data.cameras)).map(lambda _: None), rollback, scope)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CameraProjection", "camera_type", "framed", "matrix_rows", "released", "render_cameras", "render_views", "required", "view_cameras", "viewport_camera", "widened"]
