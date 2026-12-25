"""Positions and charts of an unwrapped mesh, the domain a material bakes on."""

from contextlib import ExitStack
from itertools import chain

import bpy
from bpy_extras.mesh_utils import mesh_linked_uv_islands
from expression import Error, identity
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
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.textures.materials.listing import Plane

# --- [OPERATIONS] -----------------------------------------------------------------------


def surface_positions(context: bpy.types.Context, receiver: bpy.types.Object, shape: tuple[int, int], /, *, uv_map: str) -> Outcome[tuple[Plane, NDArray[numpy.uint32]]]:
    """Bakes where every texel of a UV map lies in the receiver's own axes, scaled to meters.

    Returns:
        Top-first `(rows, columns, 4)` positions in meters with coverage in the fourth lane and
        `(rows, columns)` chart numbers from 1, 0 outside the charts, or the fault of the bake.
    """
    mesh, scene = receiver.data, context.scene
    if scene is None or not isinstance(mesh, bpy.types.Mesh) or (layer := mesh.uv_layers.find(uv_map)) < 0:
        return Error(Fault.of(Reason.ABSENT, receiver, member=uv_map))
    rows, columns = shape
    object_position = Expr.of(bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector)
    metric = vector("MULTIPLY", object_position, (receiver.matrix_world.to_scale() * length_scale(scene.unit_settings))[:])

    def packed(positions: Plane, charts: Plane, /) -> tuple[Plane, NDArray[numpy.uint32]]:
        numbers = numpy.rint(charts[::-1, :, 0]).astype(numpy.uint32)
        return numpy.dstack((positions[::-1, :, :3], numbers > 0)).astype(numpy.float32), numbers

    def baked() -> Outcome[tuple[Plane, NDArray[numpy.uint32]]]:
        with ExitStack() as scope:
            temporary(scope, mesh.uv_layers, active_index=layer)
            islands = mesh_linked_uv_islands(mesh)
            attribute = mesh.attributes.new("chart", "FLOAT", "FACE")
            name = attribute.name
            scope.callback(lambda: mesh.attributes.remove(mesh.attributes[name]))
            numbers = numpy.empty(len(mesh.polygons), numpy.float32)
            numbers[list(chain.from_iterable(islands))] = numpy.repeat(numpy.arange(1, len(islands) + 1), tuple(map(len, islands)))

            def read(images: tuple[bpy.types.Image, ...], /) -> Outcome[tuple[Plane, NDArray[numpy.uint32]]]:
                scope.callback(bpy.data.batch_remove, ids=images)
                return combined(packed, *map(pixels, images))

            bakes = (Bake(image=(columns, rows), source=ShaderField(value=term), clear=True, margin=0) for term in (metric, geometry_attribute(name)))
            return (
                struct_at(attribute, ("data",), bpy.types.bpy_prop_collection)
                .to_result_with(lambda: Fault.of(Reason.ABSENT, attribute, member="data"))
                .map(lambda data: data.foreach_set("value", numbers))
                .bind(lambda _: bake_maps(context, receiver, bakes, uv_map=uv_map))
                .bind(read)
            )

    return attempt(receiver, baked).bind(identity)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["surface_positions"]
