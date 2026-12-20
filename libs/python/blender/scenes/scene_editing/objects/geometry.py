"""Read evaluated bounds and write vertex and face arrays to native meshes."""

from collections.abc import Iterable
from functools import partial
from itertools import chain
from typing import Final

import bpy
from expression import Ok
from expression.extra.result import catch
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import HostReason
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.records.faults import Fault, Outcome

VERTEX: Final = Descriptor.of(bpy.types.MeshVertex, ("co",), bpy.types.FloatProperty).prop


def bound_corners(items: Iterable[bpy.types.Object], depsgraph: bpy.types.Depsgraph, /, *, include_instances: bool = True) -> NDArray[numpy.float64]:
    """Copies evaluated world-space bounds of objects and, by default, instances they generate."""
    sources = dict.fromkeys(source for item in items for source in (item.original if item.is_evaluated else item,) if isinstance(source, bpy.types.Object))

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
            if parent is not None and parent.original in sources and item is not None
        )
        if sources and include_instances
        else ()
    )
    evaluated = tuple(
        (box, numpy.asarray(matrix, dtype=numpy.float64)) for item, matrix in chain(direct, instances) if (box := numpy.asarray(item.bound_box, dtype=numpy.float64)).any() or has_points(item)
    )
    boxes = numpy.asarray([box for box, _ in evaluated], dtype=numpy.float64).reshape(-1, 8, 3)
    matrices = numpy.asarray([matrix for _, matrix in evaluated], dtype=numpy.float64).reshape(-1, 4, 4)
    return (boxes @ matrices[:, :3, :3].transpose(0, 2, 1) + matrices[:, None, :3, 3]).reshape(-1, 3)


def shaped(mesh: bpy.types.Mesh, vertices: NDArray[numpy.float32], faces: NDArray[numpy.int64]) -> Outcome[None]:
    """Writes mesh vertices and faces when they differ from live geometry."""
    live, loops, starts = numpy.empty(len(mesh.vertices) * 3, numpy.float32), numpy.empty(len(mesh.loops), numpy.int32), numpy.empty(len(mesh.polygons), numpy.int32)
    mesh.vertices.foreach_get("co", live)
    mesh.loops.foreach_get("vertex_index", loops)
    mesh.polygons.foreach_get("loop_start", starts)
    offsets = numpy.arange(len(faces), dtype=numpy.int32) * faces.shape[1]
    current = numpy.array_equal(live.view(numpy.uint32), vertices.ravel().view(numpy.uint32)) and numpy.array_equal(loops, faces.ravel()) and numpy.array_equal(starts, offsets)

    @catch(exception=RuntimeError)
    def filled() -> None:
        mesh.clear_geometry()
        mesh.vertices.add(len(vertices))
        mesh.loops.add(faces.size)
        mesh.polygons.add(len(faces))
        mesh.vertices.foreach_set("co", vertices.ravel())
        mesh.polygons.foreach_set("loop_start", offsets)
        mesh.loops.foreach_set("vertex_index", faces.ravel().astype(numpy.int32))
        mesh.update(calc_edges=True)
        mesh.shade_flat()

    return Ok(None) if current else filled().map_error(partial(Fault.of, HostReason.REFUSED, mesh))


__all__ = ["VERTEX", "bound_corners", "shaped"]
