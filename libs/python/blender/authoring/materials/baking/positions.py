"""Domain and surroundings of an unwrapped mesh, on which a material bakes."""

from contextlib import ExitStack
from enum import StrEnum
from itertools import starmap
from typing import Literal

import bpy
from expression import Error, identity
import msgspec
import numpy
from numpy.typing import NDArray
from rasm.image_data.pixels.arrays import pixels
from scipy.sparse import coo_array
from scipy.sparse.csgraph import connected_components

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.units import length_scale
from rasm.datablocks.snapshots.restoration import temporary
from rasm.materials.baking.cycles import bake_maps
from rasm.materials.baking.passes import Bake, ShaderField
from rasm.materials.weathering.attributes import geometry_attribute
from rasm.nodes.expressions.terms import Expr, positive, rgba
from rasm.nodes.expressions.textures import AmbientOcclusion
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.textures.geometry import principal_curvatures
from rasm.textures.materials.library import texel_pitch
from rasm.textures.materials.listing import Plane

# --- [TYPES] ----------------------------------------------------------------------------


class SurfaceSpace(StrEnum):
    """Axes in which the material is patterned over a mesh."""

    OBJECT = "Object"
    WORLD = "World"


class SurfaceDomain(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Top-first planes of a UV map.

    - `uv_map`: Layer on the evaluated geometry
    - `positions`: Points in the chosen frame in meters, coverage in the fourth lane
    - `charts`: Chart numbers from 1, 0 outside the charts
    - `mesh`: Principal curvatures in 1/m and scene openness when a reach was supplied
    """

    uv_map: str
    positions: Plane
    charts: NDArray[numpy.uint32]
    mesh: Plane | None = None

    @property
    def pitch(self) -> float:
        """Typical metric spacing across both directions within charts."""
        return texel_pitch(self.positions, self.charts)


# --- [OPERATIONS] -----------------------------------------------------------------------


def surface_domain(
    context: bpy.types.Context,
    receiver: bpy.types.Object,
    shape: tuple[int, int],
    /,
    *,
    uv_map: str = "",
    space: SurfaceSpace = SurfaceSpace.OBJECT,
    material_index: int | None = None,
    reach: float | None = None,
    samples: int = 16,
) -> Outcome[SurfaceDomain]:
    """Bakes where every texel of a UV map lies and, with a `reach` in meters, what the object's own form and the scene around it hide.

    Returns:
        Planes of `shape` rows and columns, or the fault of the bake.
    """
    scene = context.scene
    if scene is None:
        return Error(Fault.of(Reason.ABSENT, context, member="scene"))
    rows, columns = shape
    unit = length_scale(scene.unit_settings)
    target = Bake(image=(columns, rows), clear=True, margin=0)

    def baked() -> Outcome[SurfaceDomain]:
        graph = context.evaluated_depsgraph_get()
        evaluated = receiver.evaluated_get(graph)
        matrix = evaluated.matrix_world.copy()
        with ExitStack() as scope:
            mesh = bpy.data.meshes.new_from_object(evaluated, preserve_all_data_layers=True, depsgraph=graph)
            scope.callback(bpy.data.meshes.remove, mesh)
            mesh.transform(matrix.to_3x3().to_4x4())
            if matrix.is_negative:
                mesh.flip_normals()
            layer = mesh.uv_layers.get(uv_map) if uv_map else mesh.uv_layers.active
            if not isinstance(layer, bpy.types.MeshUVLoopLayer):
                return Error(Fault.of(Reason.ABSENT, receiver, member=uv_map or "active UV map"))
            chart = layer.name
            charts = _charts(mesh, layer, material_index)
            if not charts.any():
                return Error(Fault.of(Reason.ABSENT, receiver, material_index, member="faces in the active material slot"))
            mesh.materials.clear()
            mesh.materials.append(None)
            surface = bpy.data.objects.new(receiver.name, mesh)
            scope.callback(bpy.data.objects.remove, surface)
            scene.collection.objects.link(surface)
            if space is SurfaceSpace.WORLD or reach is not None:
                surface.location = matrix.translation
            if reach is not None:
                temporary(scope, receiver, hide_render=True)

            def stored(name: str, domain: Literal["FACE", "POINT"], values: NDArray[numpy.float32], /) -> Expr:
                attribute = mesh.attributes.new(name, "FLOAT", domain)
                if not isinstance(attribute, bpy.types.FloatAttribute):
                    raise TypeError(attribute)
                attribute.data.foreach_set("value", numpy.ascontiguousarray(values))
                return geometry_attribute(attribute.name)

            def measured() -> tuple[Bake, ...]:
                labels = stored("chart", "FACE", charts)
                if reach is None:
                    return (msgspec.structs.replace(target, source=ShaderField(value=labels)),)
                openness = AmbientOcclusion(distance=reach / unit, samples=samples).node()

                def paired(field: Expr, values: NDArray[numpy.float32], /) -> Bake:
                    bend = stored("convexity", "POINT", values)
                    return msgspec.structs.replace(target, source=ShaderField(value=rgba(field, positive(bend), positive(-bend))))

                return tuple(starmap(paired, zip((labels, openness), _convexity(mesh, unit).T, strict=True)))

            def arranged(images: tuple[Plane, ...], /) -> SurfaceDomain:
                positions, labels, *sky = (image[::-1] for image in images)
                numbers = numpy.rint(labels[..., 0]).astype(numpy.uint32)
                points = positions[..., :3]
                if space is SurfaceSpace.OBJECT:
                    points = (points - numpy.asarray(surface.location, numpy.float32)) @ numpy.asarray(matrix.to_quaternion().to_matrix(), numpy.float32)
                covered = numbers > 0
                locations = numpy.concatenate((points * unit, covered[..., None]), axis=-1, dtype=numpy.float32)
                surroundings = numpy.stack((labels[..., 1] - labels[..., 2], sky[0][..., 1] - sky[0][..., 2], sky[0][..., 0], covered), axis=-1, dtype=numpy.float32) if sky else None
                return SurfaceDomain(uv_map=chart, positions=locations, charts=numbers, mesh=surroundings)

            def read(images: tuple[bpy.types.Image, ...], /) -> Outcome[SurfaceDomain]:
                scope.callback(bpy.data.batch_remove, ids=images)
                return completed(map(pixels, images)).map(arranged)

            return bake_maps(context, surface, (msgspec.structs.replace(target, source="POSITION"), *measured()), uv_map=chart).bind(read)

    return bpy_call(receiver, baked).bind(identity)


def _charts(mesh: bpy.types.Mesh, uv_map: bpy.types.MeshUVLoopLayer, material_index: int | None, /) -> NDArray[numpy.float32]:
    """Restricts the bake copy to the selected slot and connects faces only across UV-continuous edges."""
    count, corners = len(mesh.polygons), len(mesh.loops)
    starts, sizes, slots = numpy.empty((3, count), numpy.int32)
    for name, held in (("loop_start", starts), ("loop_total", sizes), ("material_index", slots)):
        mesh.polygons.foreach_get(name, held)
    vertices, edges = numpy.empty((2, corners), numpy.int32)
    mesh.loops.foreach_get("vertex_index", vertices)
    mesh.loops.foreach_get("edge_index", edges)
    coordinates = numpy.empty((corners, 2), numpy.float32)
    uv_map.uv.foreach_get("vector", coordinates.ravel())
    kept = numpy.ones(count, dtype=numpy.bool_) if material_index is None else slots == material_index
    active = numpy.repeat(kept, sizes)
    if not kept.all():
        coordinates[~active] = -1.0
        uv_map.uv.foreach_set("vector", coordinates.ravel())
    indices = numpy.arange(corners)
    following = indices + 1
    following[starts + sizes - 1] = starts
    forward = vertices <= vertices[following]
    first = numpy.where(forward, indices, following)[active]
    last = numpy.where(forward, following, indices)[active]
    boundaries, links = numpy.unique(numpy.column_stack((edges[active], coordinates[first], coordinates[last])), axis=0, return_inverse=True)
    faces = numpy.repeat(numpy.arange(count), sizes)[active]
    graph = coo_array((numpy.ones(len(faces), dtype=numpy.bool_), (faces, links + count)), shape=(count + len(boundaries),) * 2)
    _, labels = connected_components(graph, directed=False)
    return numpy.where(kept, labels[:count] + 1, 0).astype(numpy.float32)


def _convexity(mesh: bpy.types.Mesh, unit: float, /) -> NDArray[numpy.float32]:
    """Reads evaluated vertices, normals and edges in the physical frame of the mesh."""
    points, normals = numpy.empty((2, len(mesh.vertices), 3), numpy.float32)
    ends = numpy.empty((len(mesh.edges), 2), numpy.int32)
    for held, member, lanes in ((mesh.vertices, "co", points), (mesh.vertex_normals, "vector", normals), (mesh.edges, "vertices", ends)):
        held.foreach_get(member, lanes.ravel())
    return principal_curvatures(points * unit, normals, ends.view(numpy.uint32))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SurfaceDomain", "SurfaceSpace", "surface_domain"]
