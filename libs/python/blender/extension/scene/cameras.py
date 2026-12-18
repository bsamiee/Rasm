"""Camera framing, read-only multi-view camera lookup, viewport camera resolution, and render camera requirements."""

from functools import partial
from typing import Final, Protocol, Self

import bpy
from bpy_extras.view3d_utils import location_3d_to_region_2d
from expression import Error, NOTHING, Ok, Option, option, Result, Some
from expression.extra.result import catch
from mathutils import Matrix, Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records import accumulated, Fault, joined, Outcome, paired, Reason, typed

from ..data.lifecycle.identity import Identity
from ..data.rna.conditions import Setting
from ..data.rna.descriptors import Descriptor, Value
from ..data.rna.paths import RnaPath
from ..data.rna.snapshots import Snapshot
from ..errors import HostReason
from ..settings.attachments import Recovery

# --- [TYPES] ----------------------------------------------------------------------------


class RegionBounds(Protocol):
    """Axis-aligned 2D rectangle supporting clipping inside `camera_frame` without depending on `ui/`."""

    @property
    def x(self) -> float:
        """Left origin coordinate."""

    @property
    def y(self) -> float:
        """Bottom origin coordinate."""

    @property
    def width(self) -> float:
        """Horizontal extent."""

    @property
    def height(self) -> float:
        """Vertical extent."""

    def intersection(self, other: Self, /) -> Self:
        """Returns the overlapping rectangle with `other`."""


# --- [CONSTANTS] ------------------------------------------------------------------------

_PRIORS: Final = "camera_prior"

# --- [MODELS] ---------------------------------------------------------------------------


class FrameBounds(msgspec.Struct, frozen=True, kw_only=True):
    """Axis-aligned 2D rectangle in region pixels."""

    x: float
    y: float
    width: float
    height: float

    def intersection(self, other: Self, /) -> Self:
        """Returns the clipped overlap with `other`."""
        x0 = max(self.x, other.x)
        y0 = max(self.y, other.y)
        x1 = min(self.x + self.width, other.x + other.width)
        y1 = min(self.y + self.height, other.y + other.height)
        return type(self)(x=x0, y=y0, width=max(0.0, x1 - x0), height=max(0.0, y1 - y0))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FRAMING]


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
            matches = (
                dict(reversed(tuple((key, item) for layer in scene.view_layers for item in layer.objects if (key := item.name.encode()) in wanted)))
                if wanted
                else {}
            )
            return Ok({(camera, view): request.map(lambda key: matches.get(key, camera)).default_value(camera) for camera, view, request in requests})
        case _:
            return Ok({(camera, view): camera for camera in cameras for view in views})


def render_cameras(scene: bpy.types.Scene) -> Outcome[tuple[bpy.types.Camera, ...]]:
    """Returns scene and frame-ordered marker camera data, including active view cameras once each."""
    bases = tuple(dict.fromkeys(item for item in (scene.camera, *(marker.camera for marker in sorted(scene.timeline_markers, key=lambda marker: marker.frame))) if item is not None))
    return view_cameras(scene, bases).map(lambda views: tuple(dict.fromkeys(camera for item in (*bases, *views.values()) for camera in (item.data,) if isinstance(camera, bpy.types.Camera))))


def widened(camera: bpy.types.Camera, factor: float) -> Option[Snapshot]:
    """Returns a wider camera snapshot preserving field center and stereo convergence, `Nothing` for panoramic cameras."""
    values: dict[RnaPath, Value]
    match camera.type:
        case "ORTHO":
            values = {("ortho_scale",): camera.ortho_scale * factor}
        case "PERSP":
            values = {("sensor_width",): camera.sensor_width * factor, **({("sensor_height",): camera.sensor_height * factor} if camera.sensor_fit == "VERTICAL" else {})}
        case _:
            return NOTHING
    return Some(Snapshot.of(bpy.types.Camera, {**values, ("shift_x",): camera.shift_x / factor, ("shift_y",): camera.shift_y / factor}))


def framed(item: bpy.types.Object, coordinates: NDArray[numpy.float32], depsgraph: bpy.types.Depsgraph) -> Outcome[None]:
    """Fits camera and clip planes to at least two finite world points under a single `try/except (RuntimeError, ValueError)` boundary."""
    matrix = item.matrix_world.copy()
    frame = matrix.normalized()
    clips = tuple(Descriptor.of(bpy.types.Camera, (name,), bpy.types.FloatProperty).prop for name in ("clip_start", "clip_end"))

    def applied() -> Result[Matrix, RuntimeError | ValueError]:
        try:
            item.matrix_world = matrix
            depsgraph.update()
            return Ok(item.evaluated_get(depsgraph).matrix_world.normalized().inverted())
        except (RuntimeError, ValueError) as error:
            return Error(error)

    def clipped(camera: bpy.types.Camera, points: tuple[Vector, ...], scale: float, view: Matrix) -> Outcome[None]:
        depths = tuple(-(view @ point).z for point in points)
        span = min(depths), max(depths)
        ortho = Descriptor.of(bpy.types.Camera, ("ortho_scale",), bpy.types.FloatProperty).prop
        scaled = camera.type == "ORTHO"

        def wrote() -> None:
            camera.clip_start, camera.clip_end = (
                float(numpy.nextafter(numpy.float32(span[0]), numpy.float32(clips[0].hard_min))),
                float(numpy.nextafter(numpy.float32(span[1]), numpy.float32(clips[1].hard_max))),
            )
            if scaled:
                camera.ortho_scale = scale

        return paired(
            Ok(span).filter_with(
                lambda values: all(clip.hard_min <= value <= clip.hard_max for clip, value in zip(clips, values)),
                lambda values: Fault.of(Reason.OUTSIDE, f"{item!r} clipping", values, member="native camera clip ranges"),
            ),
            Ok(scale).filter_with(lambda value: not scaled or value <= ortho.hard_max, lambda value: Fault.of(Reason.OUTSIDE, f"{item!r} framing", value, member=ortho.name)),
        ).bind(lambda _: catch(wrote, exception=RuntimeError)().map_error(partial(Fault.of, HostReason.REFUSED, item)))

    def shifted(camera: bpy.types.Camera, points: tuple[Vector, ...], scale: float, view: Matrix) -> Outcome[None]:
        axis = numpy.asarray(view, numpy.float64)[2, :3]
        backward = numpy.asarray(frame)[:3, 2].astype(numpy.float64)
        clearance = float(numpy.nextafter(numpy.float32(clips[0].hard_min), numpy.float32(numpy.inf)))
        match max(0.0, clearance - min(-(view @ point).z for point in points)) / float(axis @ backward):
            case 0.0:
                pass
            case displacement:
                translated = numpy.asarray(matrix.translation, numpy.float64) + backward * displacement
                matrix.translation = Vector(
                    numpy.where(axis == 0.0, translated, numpy.nextafter(translated.astype(numpy.float32), numpy.copysign(numpy.float32(numpy.inf), axis).astype(numpy.float32))).tolist()
                )
        return applied().map_error(partial(Fault.of, HostReason.REFUSED, item)).bind(lambda evaluated: clipped(camera, points, scale, evaluated))

    def fitted(camera: bpy.types.Camera, points: NDArray[numpy.float32], fit: tuple[Vector, float]) -> Outcome[None]:
        location, scale = fit
        matrix.translation = location
        return (
            catch(matrix.normalized().inverted, exception=ValueError)()
            .map_error(partial(Fault.of, HostReason.REFUSED, item))
            .bind(lambda view: shifted(camera, tuple(Vector(point) for point in points), scale, view))
        )

    points = (
        catch(coordinates.reshape, exception=ValueError)(-1, 3)
        .map_error(partial(Fault.of, Reason.OUTSIDE, f"{item!r} framing", member="triples of world coordinates"))
        .filter_with(lambda points: len(points) > 1 and bool(numpy.isfinite(points).all()), lambda points: Fault.of(Reason.OUTSIDE, f"{item!r} framing", points, member="two or more finite points"))
    )
    return joined(
        lambda camera, points: (
            catch(item.camera_fit_coords, exception=RuntimeError)(depsgraph, points.ravel().tolist()).map_error(partial(Fault.of, HostReason.REFUSED, item)).bind(lambda fit: fitted(camera, points, fit))
        ),
        typed(bpy.types.Camera, f"{item!r}.data", item.data),
        points,
    )


def camera_frame[R: RegionBounds](
    scene: bpy.types.Scene,
    region: bpy.types.Region,
    view: bpy.types.RegionView3D,
    bounds: R,
    /,
    *,
    space: bpy.types.SpaceView3D | None = None,
    depsgraph: bpy.types.Depsgraph | None = None,
) -> Option[R]:
    """Returns the region pixels the camera's frame covers inside `bounds`, preserving the caller's rectangle type."""
    camera = viewport_camera(scene, space) if space is not None else option.of_optional(scene.camera)

    def projected(item: bpy.types.Object) -> Option[R]:
        evaluated = item.evaluated_get(depsgraph) if depsgraph is not None else item
        match evaluated.data:
            case bpy.types.Camera() as lens:
                pose = evaluated.matrix_world.normalized()
                corners = tuple(location_3d_to_region_2d(region, view, pose @ corner) for corner in lens.view_frame(scene=scene))
                points = tuple(corner for corner in corners if corner is not None)
                if not points or len(points) != len(corners):
                    return NOTHING
                x0 = max(min(point.x for point in points), bounds.x)
                y0 = max(min(point.y for point in points), bounds.y)
                x1 = min(max(point.x for point in points), bounds.x + bounds.width)
                y1 = min(max(point.y for point in points), bounds.y + bounds.height)
                width, height = x1 - x0, y1 - y0
                if width <= 0.0 or height <= 0.0:
                    return NOTHING
                clipped: R = msgspec.structs.replace(bounds, x=x0, y=y0, width=width, height=height) if isinstance(bounds, msgspec.Struct) else bounds.intersection(type(bounds)(x=x0, y=y0, width=width, height=height))  # ty: ignore[invalid-argument-type]
                return Some(clipped)
            case _:
                return NOTHING

    return camera.bind(projected)


# --- [REQUIREMENTS]


def camera_type(*accepted: str) -> Setting:
    """Returns condition on scene camera type."""
    return Setting(descriptor=Descriptor(root=bpy.types.Scene, owner=("camera", "data"), prop=bpy.types.Camera.bl_rna.properties["type"]), accepted=accepted)


def required(values: Snapshot, scene: bpy.types.Scene, identity: Identity) -> Outcome[None]:
    """Applies requirements to render cameras, recording earliest prior and final values."""
    recovery = Recovery.before_after(identity, _PRIORS)
    return render_cameras(scene).bind(lambda cameras: accumulated(recovery.recorded(camera, ((camera, values),), lambda ends: ends) for camera in cameras)).map(lambda _: None)


def released(identity: Identity) -> Outcome[None]:
    """Restores prior camera values unless later edits changed them."""
    return accumulated(map(Recovery.before_after(identity, _PRIORS).reverted, bpy.data.cameras)).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FrameBounds", "RegionBounds", "camera_frame", "camera_type", "framed", "released", "render_cameras", "render_views", "required", "view_cameras", "viewport_camera", "widened"]
