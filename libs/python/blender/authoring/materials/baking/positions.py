"""Domain and surroundings of an unwrapped mesh, on which a material bakes."""

from contextlib import ExitStack
from functools import partial
from itertools import chain, product
from typing import Literal

import bpy
from bpy_extras.mesh_utils import mesh_linked_uv_islands
from expression import Error, identity, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import attempt
from rasm.datablocks.rna.paths import struct_at
from rasm.datablocks.rna.units import length_scale
from rasm.datablocks.snapshots.restoration import temporary
from rasm.image_data.pixels.arrays import pixels
from rasm.materials.baking.cycles import bake_maps
from rasm.materials.baking.passes import Bake, ShaderField
from rasm.materials.weathering.attributes import geometry_attribute
from rasm.nodes.expressions.terms import Expr, vector
from rasm.nodes.expressions.textures import AmbientOcclusion
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.textures.materials.listing import Plane

# --- [TYPES] ----------------------------------------------------------------------------


class Surroundings(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """What the object and the scene around it add to a relief: the share of the sky they leave open, and the largest and smallest convexity of the mesh in 1/m."""

    openness: Plane
    convexity: Plane


class SurfaceDomain(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Top-first planes of a UV map.

    - `positions`: Points in the receiver's own axes in meters, coverage in the fourth lane
    - `charts`: Chart numbers from 1, 0 outside the charts
    """

    positions: Plane
    charts: NDArray[numpy.uint32]
    around: Surroundings | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------


def surface_domain(context: bpy.types.Context, receiver: bpy.types.Object, shape: tuple[int, int], /, *, uv_map: str, reach: float | None = None, samples: int = 16) -> Outcome[SurfaceDomain]:
    """Bakes where every texel of a UV map lies and, with a `reach` in meters, what the object's own form and the scene around it hide.

    Returns:
        Planes of `shape` rows and columns, or the fault of the bake.
    """
    mesh, scene = receiver.data, context.scene
    if scene is None or not isinstance(mesh, bpy.types.Mesh) or (layer := mesh.uv_layers.find(uv_map)) < 0:
        return Error(Fault.of(Reason.ABSENT, receiver, member=uv_map))
    rows, columns = shape
    unit = length_scale(scene.unit_settings)
    scale = receiver.matrix_world.to_scale() * unit
    metric = vector("MULTIPLY", Expr.of(bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector), scale[:])

    def arranged(images: tuple[Plane, ...], /) -> SurfaceDomain:
        positions, charts, *planes = (image[::-1] for image in images)
        numbers = numpy.rint(charts[..., 0]).astype(numpy.uint32)
        around = Surroundings(openness=planes[0][..., :1], convexity=numpy.dstack([lane[..., 0] for lane in planes[1:]])) if planes else None
        return SurfaceDomain(positions=numpy.dstack((positions[..., :3], numbers > 0)).astype(numpy.float32), charts=numbers, around=around)

    def baked() -> Outcome[SurfaceDomain]:
        with ExitStack() as scope:
            temporary(scope, mesh.uv_layers, active_index=layer)

            def stored(name: str, domain: Literal["FACE", "POINT"], values: NDArray[numpy.float32], /) -> Outcome[ShaderField]:
                attribute = mesh.attributes.new(name, "FLOAT", domain)
                held = attribute.name
                scope.callback(lambda: mesh.attributes.remove(mesh.attributes[held]))
                return (
                    struct_at(attribute, ("data",), bpy.types.bpy_prop_collection)
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, attribute, member="data"))
                    .map(lambda data: data.foreach_set("value", values))
                    .map(lambda _: ShaderField(value=geometry_attribute(held)))
                )

            def planned(count: int, source: ShaderField, /) -> Bake:
                return Bake(image=(columns, rows), source=source, clear=True, margin=0, field_samples=count)

            def read(images: tuple[bpy.types.Image, ...], /) -> Outcome[SurfaceDomain]:
                scope.callback(bpy.data.batch_remove, ids=images)
                return completed(map(pixels, images)).map(arranged)

            islands = mesh_linked_uv_islands(mesh)
            charts = numpy.empty(len(mesh.polygons), numpy.float32)
            charts[list(chain.from_iterable(islands))] = numpy.repeat(numpy.arange(1, len(islands) + 1), tuple(map(len, islands)))
            around = () if reach is None else (stored("convexity", "POINT", lane) for lane in _convexity(mesh, numpy.array(scale, numpy.float32)).T)
            hidden = () if reach is None else (Ok(ShaderField(value=AmbientOcclusion(distance=reach / unit).node())),)
            fields = (*product((Ok(ShaderField(value=metric)), stored("chart", "FACE", charts)), (1,)), *product(hidden, (samples,)), *product(around, (1,)))
            bakes = completed(field.map(partial(planned, count)) for field, count in fields)
            return bakes.bind(lambda passes: bake_maps(context, receiver, passes, uv_map=uv_map)).bind(read)

    return attempt(receiver, baked).bind(identity)


def _convexity(mesh: bpy.types.Mesh, scale: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    """Measures how far normals turn apart along the edges of each vertex, the most and the least per meter."""
    points, normals = numpy.empty((2, len(mesh.vertices), 3), numpy.float32)
    ends = numpy.empty((len(mesh.edges), 2), numpy.int32)
    for held, member, lanes in ((mesh.vertices, "co", points), (mesh.vertex_normals, "vector", normals), (mesh.edges, "vertices", ends)):
        held.foreach_get(member, lanes.ravel())
    points *= scale
    normals /= scale
    normals /= numpy.maximum(numpy.linalg.norm(normals, axis=-1, keepdims=True), numpy.finfo(numpy.float32).tiny)
    across, turned = points[ends[:, 1]] - points[ends[:, 0]], normals[ends[:, 1]] - normals[ends[:, 0]]
    bends = numpy.einsum("ij,ij->i", across, turned) / numpy.maximum(numpy.einsum("ij,ij->i", across, across), numpy.finfo(numpy.float32).tiny)
    largest, smallest = numpy.full(len(points), -numpy.inf, numpy.float32), numpy.full(len(points), numpy.inf, numpy.float32)
    numpy.maximum.at(largest, ends.ravel(), numpy.repeat(bends, 2))
    numpy.minimum.at(smallest, ends.ravel(), numpy.repeat(bends, 2))
    return numpy.nan_to_num(numpy.column_stack((largest, smallest)), posinf=0.0, neginf=0.0)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SurfaceDomain", "Surroundings", "surface_domain"]
