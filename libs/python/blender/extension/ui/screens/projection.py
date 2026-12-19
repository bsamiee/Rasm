"""Projection between 3D View world coordinates and region pixels."""

from collections.abc import Sequence
from functools import partial
from typing import Protocol, Self, TYPE_CHECKING

import bpy
from bpy_extras.view3d_utils import location_3d_to_region_2d, region_2d_to_location_3d
from expression import NOTHING, Option, option, Some, try_downcast
from expression.extra.result import catch
from mathutils import Matrix, Vector
import msgspec

from rasm.records.faults import Fault, Outcome

from ...errors import HostReason
from ...scene.cameras import CameraProjection, matrix_rows, viewport_camera

if TYPE_CHECKING:
    from rasm.imaging.geometry.frames import Region

# --- [TYPES] ----------------------------------------------------------------------------


class RegionBounds(Protocol):
    """Rectangle in region pixels with an operation preserving its concrete type."""

    @property
    def x(self) -> float:
        """Left coordinate."""

    @property
    def y(self) -> float:
        """Bottom coordinate."""

    @property
    def width(self) -> float:
        """Horizontal extent."""

    @property
    def height(self) -> float:
        """Vertical extent."""

    def located(self, x: float, y: float, width: float, height: float, /) -> Self:
        """Constructs a rectangle of the concrete type from an origin and extent."""


# --- [OPERATIONS] -----------------------------------------------------------------------


def _region_view(context: bpy.types.Context) -> Option[tuple[bpy.types.Region, bpy.types.RegionView3D]]:
    match context.region, context.region_data:
        case bpy.types.Region() as region, bpy.types.RegionView3D() as view:
            return Some((region, view))
        case _:
            return NOTHING


def project(context: bpy.types.Context, point: Vector, /) -> Option[Vector]:
    """Projects a world point to region pixels, returning Nothing behind a perspective view."""
    return _region_view(context).bind(lambda target: option.of_optional(try_downcast(Vector, location_3d_to_region_2d(*target, point))))


def unproject(context: bpy.types.Context, point: Sequence[float], depth: Vector, /) -> Option[Vector]:
    """Maps a region point to the view plane through a world-space depth reference."""
    return _region_view(context).bind(lambda target: option.of_optional(region_2d_to_location_3d(*target, point, depth)))


def camera_frame[R: RegionBounds](
    scene: bpy.types.Scene, region: bpy.types.Region, view: bpy.types.RegionView3D, bounds: R, /, *, space: bpy.types.SpaceView3D | None = None, depsgraph: bpy.types.Depsgraph | None = None
) -> Option[R]:
    """Returns the camera's frame clipped to the supplied region bounds."""
    camera = viewport_camera(scene, space) if space is not None else option.of_optional(scene.camera)

    def projected(item: bpy.types.Object) -> Option[R]:
        evaluated = item.evaluated_get(depsgraph) if depsgraph is not None else item
        match evaluated.data:
            case bpy.types.Camera() as lens:
                pose = evaluated.matrix_world.normalized()
                frame = lens.view_frame(scene=scene)
            case _:
                return NOTHING
        corners = tuple(point for corner in frame if isinstance(point := location_3d_to_region_2d(region, view, pose @ corner), Vector))
        if len(corners) != len(frame):
            return NOTHING
        x, y = zip(*(point[:2] for point in corners), strict=True)
        left, bottom = max(bounds.x, min(x)), max(bounds.y, min(y))
        width, height = min(bounds.x + bounds.width, max(x)) - left, min(bounds.y + bounds.height, max(y)) - bottom
        return Some(bounds.located(left, bottom, width, height)) if min(width, height) > 0.0 else NOTHING

    return camera.bind(projected)


def capture_projection(
    scene: bpy.types.Scene, space: bpy.types.SpaceView3D, view: bpy.types.RegionView3D, depsgraph: bpy.types.Depsgraph, size: tuple[int, int], /, *, region: "Region | None" = None
) -> Outcome[CameraProjection]:
    """Projects the viewport's camera frame or live view, optionally filling the output with a normalized subregion."""

    def live() -> Outcome[CameraProjection]:
        return (
            catch(view.view_matrix.inverted, exception=ValueError)()
            .map_error(partial(Fault.of, HostReason.REFUSED, view, member="view matrix"))
            .map(lambda pose: CameraProjection.from_matrices(pose, view.window_matrix, perspective=view.is_perspective))
        )

    camera = viewport_camera(scene, space) if view.view_perspective == "CAMERA" else NOTHING
    rendered = camera.map(lambda held: CameraProjection.of(held, depsgraph, size=size, pixel_aspect=(scene.render.pixel_aspect_x, scene.render.pixel_aspect_y))).default_with(live)
    return rendered.map(partial(_cropped, region)) if region is not None and (max(region.left, region.bottom) > 0.0 or min(region.right, region.top) < 1.0) else rendered


def _cropped(region: "Region", projection: CameraProjection) -> CameraProjection:
    left, bottom, right, top = region.left, region.bottom, region.right, region.top
    sx, sy = 1.0 / max(right - left, 1e-4), 1.0 / max(top - bottom, 1e-4)
    viewport = Matrix(((sx, 0.0, 0.0, sx * (1.0 - left - right)), (0.0, sy, 0.0, sy * (1.0 - bottom - top)), (0.0, 0.0, 1.0, 0.0), (0.0, 0.0, 0.0, 1.0)))
    return msgspec.structs.replace(projection, clip_from_camera=matrix_rows(viewport @ projection.matrix))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RegionBounds", "camera_frame", "capture_projection", "project", "unproject"]
