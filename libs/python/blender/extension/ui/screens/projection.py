"""Projection between 3D View world coordinates and region pixels."""

from collections.abc import Sequence
from typing import Protocol, Self

import bpy
from bpy_extras.view3d_utils import location_3d_to_region_2d, region_2d_to_location_3d
from expression import NOTHING, Option, option, Some
from mathutils import Vector

from ...scene.cameras import viewport_camera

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


def project(context: bpy.types.Context, point: Vector, /) -> Option[Vector]:
    """Projects a world point to region pixels, returning Nothing behind a perspective view."""
    match context.region, context.region_data:
        case bpy.types.Region() as region, bpy.types.RegionView3D() as view:
            hit = location_3d_to_region_2d(region, view, point)
            return option.of_optional(hit if isinstance(hit, Vector) else None)
        case _:
            return NOTHING


def unproject(context: bpy.types.Context, point: Sequence[float], depth: Vector, /) -> Option[Vector]:
    """Maps a region point to the view plane through a world-space depth reference."""
    match context.region, context.region_data:
        case bpy.types.Region() as region, bpy.types.RegionView3D() as view:
            return Some(region_2d_to_location_3d(region, view, point, depth))
        case _:
            return NOTHING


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
                corners = tuple(point for corner in frame if isinstance(point := location_3d_to_region_2d(region, view, pose @ corner), Vector))
                match corners:
                    case (_, *_) if len(corners) == len(frame):
                        x, y = zip(*(point[:2] for point in corners), strict=True)
                        left, bottom = max(bounds.x, min(x)), max(bounds.y, min(y))
                        width, height = min(bounds.x + bounds.width, max(x)) - left, min(bounds.y + bounds.height, max(y)) - bottom
                        return Some((left, bottom, width, height)).filter(lambda rect: min(rect[2:]) > 0.0).map(lambda rect: bounds.located(*rect))
                    case _:
                        return NOTHING
            case _:
                return NOTHING

    return camera.bind(projected)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RegionBounds", "camera_frame", "project", "unproject"]
