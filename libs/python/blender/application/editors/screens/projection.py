"""Project world points to region pixels and back to a reference depth."""

from collections.abc import Sequence

import bpy
from bpy_extras.view3d_utils import location_3d_to_region_2d, region_2d_to_location_3d, region_2d_to_origin_3d, region_2d_to_vector_3d
from expression import NOTHING, Option, option, Some, try_downcast
from mathutils import Vector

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
    return _region_view(context).map(lambda target: region_2d_to_location_3d(*target, point, depth))


def ray(context: bpy.types.Context, point: Sequence[float], /, *, clamp: float | None = None) -> Option[tuple[Vector, Vector]]:
    """Returns the world-space ray origin and unit direction through a 3D View region pixel."""
    return _region_view(context).map(lambda target: (region_2d_to_origin_3d(target[0], target[1], point, clamp=clamp), region_2d_to_vector_3d(*target, point)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["project", "ray", "unproject"]
