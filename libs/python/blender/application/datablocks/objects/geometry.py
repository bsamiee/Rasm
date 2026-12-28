"""World-space bounds of evaluated objects, and meshes written from arrays."""

from collections.abc import Iterable, Sequence
from itertools import chain

import bpy
from expression import Error, Ok
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.arrays import member_values
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.limits import storable_floats
from rasm.records.faults import combined, Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [BOUNDS]


def bound_corners(items: Iterable[bpy.types.Object], depsgraph: bpy.types.Depsgraph, /, *, include_instances: bool = True) -> NDArray[numpy.float64]:
    """Copies the eight corners of each object's evaluated bounds in world space, and by default of every instance the object makes.

    Returns:
        A row of three for each corner, none for an object without geometry.
    """
    sources = frozenset(item.original or item for item in items)
    boxes: dict[tuple[int, int], tuple[tuple[float, float, float], ...]] = {}

    def box(item: bpy.types.Object, /) -> tuple[tuple[float, float, float], ...]:
        corners = tuple(tuple(corner) for corner in item.bound_box)
        return corners if (any(map(any, corners)) and any(value != -1.0 for corner in corners for value in corner)) or _has_points(item) else ()

    def shared(item: bpy.types.Object, /) -> tuple[tuple[float, float, float], ...]:
        data = item.data
        key = (item.original or item).as_pointer(), 0 if data is None else data.as_pointer()
        return boxes[key] if key in boxes else boxes.setdefault(key, box(item))

    alone = tuple((box(item), item.matrix_world) for source in sources for item in (source.evaluated_get(depsgraph),))
    made = (
        tuple(
            shared(item) if item is not None and instance.is_instance and instance.show_self and parent is not None and (parent.original or parent) in sources else ()
            for instance in depsgraph.object_instances
            for item, parent in ((instance.object, instance.parent),)
        )
        if sources and include_instances
        else ()
    )
    drawn = numpy.fromiter(map(bool, made), dtype=numpy.bool_, count=len(made))
    corners = numpy.asarray([held for held in (*(held for held, _ in alone), *made) if held], dtype=numpy.float64).reshape(-1, 8, 3)
    placed = numpy.asarray([matrix for held, matrix in alone if held], dtype=numpy.float64).reshape(-1, 4, 4)
    matrices = numpy.concatenate((placed, member_values(depsgraph, "object_instances", "matrix_world", numpy.float64)[drawn])) if drawn.any() else placed
    return (corners @ matrices[:, :3, :3].transpose(0, 2, 1) + matrices[:, None, :3, 3]).reshape(-1, 3)


def _has_points(item: bpy.types.Object, /) -> bool:
    match item.data:
        case bpy.types.Mesh(vertices=points) | bpy.types.PointCloud(points=points) | bpy.types.Curves(points=points) | bpy.types.Lattice(points=points) | bpy.types.Armature(bones=points):
            return bool(len(points))
        case bpy.types.Curve(splines=splines):
            return any(len(spline.points) or len(spline.bezier_points) for spline in splines)
        case _:
            return False


# --- [MESHES]


def write_mesh(
    mesh: bpy.types.Mesh,
    vertices: Sequence[Sequence[float]] | NDArray[numpy.float32 | numpy.float64],
    faces: Iterable[Sequence[int]] | NDArray[numpy.int32 | numpy.int64],
    /,
    *,
    edges: Iterable[Sequence[int]] | NDArray[numpy.int32 | numpy.int64] = (),
) -> Outcome[bool]:
    """Gives a mesh these vertices, faces and loose edges, keeping its attributes and shading when only coordinates differ.

    New faces are shaded flat. A mesh in Edit Mode, a coordinate Blender cannot store, a face of fewer than three corners and an index past the vertices are faults before the first write,
    as Blender empties the first and crashes on the last.

    Returns:
        Whether the mesh changed.
    """
    corners, sizes = _face_corners(faces)
    loose = numpy.asarray(edges if isinstance(edges, numpy.ndarray) else tuple(edges), dtype=numpy.int32).reshape(-1, 2)
    count = len(vertices)

    def same(collection: str, member: str, wanted: NDArray[numpy.int32], /) -> bool:
        return len(getattr(mesh, collection)) == len(wanted) and numpy.array_equal(member_values(mesh, collection, member, numpy.int32), wanted)

    def same_edges() -> bool:
        is_loose = member_values(mesh, "edges", "is_loose", numpy.bool_)
        if not len(loose):
            return not is_loose.any()
        held, wanted = (numpy.sort(pairs, axis=1).astype(numpy.int64) @ (count, 1) for pairs in (member_values(mesh, "edges", "vertices", numpy.int32), loose))
        return bool(numpy.isin(held[is_loose], wanted).all() and numpy.isin(wanted, held).all())

    def written(coordinates: NDArray[numpy.float32]) -> bool:
        starts = numpy.cumsum(numpy.append(0, sizes), dtype=numpy.int32)[:-1]
        if len(mesh.vertices) == count and same("polygons", "loop_start", starts) and same("loops", "vertex_index", corners) and same_edges():
            if changed := not numpy.array_equal(member_values(mesh, "vertices", "co", numpy.float32), coordinates):
                mesh.vertices.foreach_set("co", coordinates.reshape(-1))
                mesh.update()
            return changed

        mesh.clear_geometry()
        for held, size in ((mesh.vertices, count), (mesh.edges, len(loose)), (mesh.loops, len(corners)), (mesh.polygons, len(sizes))):
            held.add(size)
        mesh.vertices.foreach_set("co", coordinates.reshape(-1))
        mesh.edges.foreach_set("vertices", loose.reshape(-1).view(numpy.uint32))
        mesh.polygons.foreach_set("loop_start", starts.view(numpy.uint32))
        mesh.loops.foreach_set("vertex_index", corners.view(numpy.uint32))
        mesh.shade_flat()
        mesh.update(calc_edges=bool(len(sizes)), calc_edges_loose=bool(len(loose)))
        return True

    indices = numpy.concatenate((corners, loose.reshape(-1)))
    return (
        combined(
            storable_floats(Descriptor.of(bpy.types.MeshVertex, "co", bpy.types.FloatProperty).prop, numpy.asarray(vertices, dtype=numpy.float64).reshape(-1, 3)),
            Error(Fault.of(Reason.UNMET, mesh, member="Object Mode")) if mesh.is_editmode else Ok(None),
            Ok(None) if (sizes >= 3).all() else Error(Fault.of(Reason.OUTSIDE, mesh, int(sizes.min()), member="faces of three or more corners")),
            Ok(None) if ((indices >= 0) & (indices < count)).all() else Error(Fault.of(Reason.OUTSIDE, mesh, (int(indices.min()), int(indices.max())), member=f"vertex indices below {count}")),
        )
        .map(lambda coordinates, *_: coordinates)
        .bind(lambda coordinates: bpy_call(mesh, written, coordinates))
    )


def _face_corners(faces: Iterable[Sequence[int]] | NDArray[numpy.int32 | numpy.int64], /) -> tuple[NDArray[numpy.int32], NDArray[numpy.int32]]:
    """Returns the vertex of every corner, face after face, and the corner count of each face."""
    if isinstance(faces, numpy.ndarray) and faces.ndim == 2:
        return faces.astype(numpy.int32).reshape(-1), numpy.full(len(faces), faces.shape[1], dtype=numpy.int32)
    held = tuple(faces)
    sizes = numpy.fromiter(map(len, held), dtype=numpy.int32, count=len(held))
    return numpy.fromiter(chain.from_iterable(held), dtype=numpy.int32, count=int(sizes.sum())), sizes


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["bound_corners", "write_mesh"]
