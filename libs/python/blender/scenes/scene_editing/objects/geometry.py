"""Read evaluated bounds and write vertex and face arrays to native meshes."""

from collections.abc import Iterable, Sequence
from itertools import chain
from typing import Final

import bpy
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import attempt
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.records.faults import Outcome

# --- [VALUES] ---------------------------------------------------------------------------

VERTEX: Final = Descriptor.of(bpy.types.MeshVertex, ("co",), bpy.types.FloatProperty).prop

# --- [OPERATIONS] -----------------------------------------------------------------------


def bound_corners(items: Iterable[bpy.types.Object], depsgraph: bpy.types.Depsgraph, /, *, include_instances: bool = True) -> NDArray[numpy.float64]:
    """Copies evaluated world-space bounds of objects and, by default, instances they generate."""
    sources = dict.fromkeys(source for item in items if isinstance(source := item.original or item, bpy.types.Object))

    def has_points(item: bpy.types.Object, /) -> bool:
        match item.data:
            case bpy.types.Mesh(vertices=points) | bpy.types.PointCloud(points=points) | bpy.types.Curves(points=points) | bpy.types.Lattice(points=points) | bpy.types.Armature(bones=points):
                return bool(len(points))
            case bpy.types.Curve(splines=splines):
                return any(len(spline.points) or len(spline.bezier_points) for spline in splines)
            case _:
                return False

    direct = ((item, item.matrix_world) for item in (source.evaluated_get(depsgraph) for source in sources))
    instances = (
        (
            (item, instance.matrix_world)
            for instance in depsgraph.object_instances
            if instance.is_instance and instance.show_self
            for parent, item in ((instance.parent, instance.object),)
            if parent is not None and (parent.original or parent) in sources and item is not None
        )
        if sources and include_instances
        else ()
    )
    evaluated = tuple(
        (box, numpy.asarray(matrix, dtype=numpy.float64))
        for item, matrix in chain(direct, instances)
        if ((box := numpy.asarray(item.bound_box, dtype=numpy.float64)).any() and (box != -1.0).any()) or has_points(item)
    )
    boxes = numpy.asarray([box for box, _ in evaluated], dtype=numpy.float64).reshape(-1, 8, 3)
    matrices = numpy.asarray([matrix for _, matrix in evaluated], dtype=numpy.float64).reshape(-1, 4, 4)
    return (boxes @ matrices[:, :3, :3].transpose(0, 2, 1) + matrices[:, None, :3, 3]).reshape(-1, 3)


def shaped(mesh: bpy.types.Mesh, vertices: NDArray[numpy.float32], faces: Iterable[Sequence[int]] | NDArray[numpy.int64], *, edges: Iterable[Sequence[int]] = ()) -> Outcome[None]:
    """Reconciles coordinates, polygon loops, and explicit edges, keeping attributes when topology is unchanged."""

    def matches[T: numpy.float32 | numpy.int32, V](elements: "bpy.types.bpy_prop_collection[V]", member: str, values: NDArray[T], /, *, stride: int = 1) -> bool:
        if len(elements) * stride != values.size:
            return False
        live = numpy.empty_like(values)
        elements.foreach_get(member, live)
        return numpy.array_equal(live.view(numpy.uint32), values.view(numpy.uint32))

    def edge_topology(explicit: tuple[Sequence[int], ...]) -> bool:
        loose = numpy.empty(len(mesh.edges), dtype=numpy.bool_)
        mesh.edges.foreach_get("is_loose", loose)
        if not explicit:
            return not loose.any()
        live = mesh.edge_keys
        wanted = {tuple(sorted(edge)) for edge in explicit}
        return {edge for edge, is_loose in zip(live, loose, strict=True) if is_loose} <= wanted <= set(live)

    def applied() -> None:
        polygons = faces if isinstance(faces, numpy.ndarray) else tuple(faces)
        explicit = tuple(edges)
        coordinates = vertices.ravel()
        if isinstance(polygons, numpy.ndarray) and polygons.ndim == 2:
            starts = numpy.arange(len(polygons), dtype=numpy.int32) * polygons.shape[1]
            corners = numpy.asarray(polygons, dtype=numpy.int32).ravel()
        else:
            offsets = numpy.cumsum((0, *map(len, polygons)), dtype=numpy.int32)
            starts = offsets[:-1]
            corners = numpy.fromiter(chain.from_iterable(polygons), dtype=numpy.int32, count=int(offsets[-1]))
        if len(mesh.vertices) == len(vertices) and matches(mesh.polygons, "loop_start", starts) and matches(mesh.loops, "vertex_index", corners) and edge_topology(explicit):
            if not matches(mesh.vertices, VERTEX.identifier, coordinates, stride=3):
                mesh.vertices.foreach_set(VERTEX.identifier, coordinates)
                mesh.update()
            return

        mesh.clear_geometry()
        mesh.from_pydata(vertices.tolist(), explicit, polygons.tolist() if isinstance(polygons, numpy.ndarray) else polygons)
        if not len(polygons) and not explicit:
            mesh.update()

    return attempt(mesh, applied)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["bound_corners", "shaped"]
