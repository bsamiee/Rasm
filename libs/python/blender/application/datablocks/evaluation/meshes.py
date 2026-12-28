"""Scoped evaluated meshes and object-space surface queries."""

from collections.abc import Generator
from contextlib import contextmanager
from functools import partial

import bpy
from expression import NOTHING, Option, option, Some
from expression.extra.result import catch
from mathutils import Vector
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class SurfaceHit(msgspec.Struct, frozen=True, kw_only=True):
    """Object-space surface hit with location and normal coordinate tuples."""

    location: tuple[float, ...]
    normal: tuple[float, ...]
    face: int


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def evaluated_mesh(source: bpy.types.Object, depsgraph: bpy.types.Depsgraph, *, preserve_all_data_layers: bool = False) -> Generator[Outcome[bpy.types.Mesh]]:
    """Yields evaluated mesh, cleared at scope exit."""
    copy = source.evaluated_get(depsgraph)
    try:
        yield (
            catch(copy.to_mesh, exception=RuntimeError)(preserve_all_data_layers=preserve_all_data_layers, depsgraph=depsgraph)
            .map_error(partial(Fault.of, BlenderReason.REFUSED, source))
            .bind(lambda mesh: option.of_optional(mesh).to_result_with(partial(Fault.of, Reason.ABSENT, source, member="to_mesh")))
        )
    finally:
        copy.to_mesh_clear()


def surface_hit(source: bpy.types.Object, depsgraph: bpy.types.Depsgraph, origin: Vector, distance: float, direction: Vector | None = None) -> Outcome[Option[SurfaceHit]]:
    """Finds the first evaluated surface along a direction, or the nearest one without it, in object space, Nothing within the distance."""

    def surface(found: tuple[bool, Vector, Vector, int], /) -> Option[SurfaceHit]:
        struck, location, normal, face = found
        return Some(SurfaceHit(location=location[:], normal=normal[:], face=face)) if struck else NOTHING

    query = partial(source.ray_cast, origin, direction) if direction is not None else partial(source.closest_point_on_mesh, origin)
    return catch(query, exception=RuntimeError)(distance=distance, depsgraph=depsgraph).map(surface).map_error(partial(Fault.of, BlenderReason.REFUSED, source))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SurfaceHit", "evaluated_mesh", "surface_hit"]
