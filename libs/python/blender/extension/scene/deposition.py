"""Project coverage from moving meshes onto a receiving surface in Geometry Nodes."""

from typing import Annotated

import bpy

from ..nodes.groups import grouped
from ..nodes.matrices import inverted, transformed
from ..nodes.sampling import column, stored
from ..nodes.terms import Expr, math, mixed, Scalar, switched, Term, vector


@grouped(kind=bpy.types.GeometryNodeTree, members={"is_tool": True, "is_type_mesh": True, "is_mode_object": True, "node_tool_idname": "geometry.deposit"})
def deposition(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    source: Annotated[Term, bpy.types.NodeSocketObject],
    reach: Annotated[Term, bpy.types.NodeSocketVectorTranslation],
    attribute: Annotated[Term, bpy.types.NodeSocketString],
    *,
    blocker: Annotated[Term, bpy.types.NodeSocketObject] = None,
    source_mask: Annotated[Term, bpy.types.NodeSocketString] = "",
    amount: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 1.0,
    falloff: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 0.0,
) -> Expr:
    """Projects the source's mask along a world-space travel vector onto receiver points.

    Source faces emit uniformly unless a named float mask supplies coverage.
    A blocker interrupts only rays between a point and its nearest source.
    Falloff blends constant deposition with linear decay over the reach.
    Existing coverage survives on the receiving geometry, with each exposure
    filling a fraction of the uncovered area. A live modifier never feeds its
    result back into the next frame. Run as a node tool to retain an exposure.

    Returns:
        Receiver geometry with a float point attribute for the shader or bake.
    """
    receiving = Expr.of(bpy.types.GeometryNodeSelfObject, socket_type=bpy.types.NodeSocketObject)
    world = Expr.of(bpy.types.GeometryNodeObjectInfo, receiving, socket="Transform", socket_type=bpy.types.NodeSocketMatrix)
    local = transformed(reach, inverted(world), kind=bpy.types.FunctionNodeTransformDirection)
    extent = vector("LENGTH", local)
    upstream = vector("SCALE", local, -1.0)

    def ray(target: Term, distance: Expr, mask: Term) -> Expr:
        mesh = Expr.of(bpy.types.GeometryNodeObjectInfo, target, socket="Geometry", socket_type=bpy.types.NodeSocketGeometry, members={"transform_space": "RELATIVE"})
        return Expr(
            kind=bpy.types.GeometryNodeRaycast,
            inputs=(("Target Geometry", mesh), ("Attribute", mask), ("Ray Direction", upstream), ("Ray Length", distance)),
            members={"data_type": "FLOAT"},
            socket="Is Hit",
            socket_type=bpy.types.NodeSocketBool,
        )

    paint = column(source_mask)
    hit = ray(source, extent, switched(paint.at("Exists", bpy.types.NodeSocketBool), 1.0, paint))
    distance = hit.at("Hit Distance")
    shield = ray(blocker, distance, 0.0)
    intensity = math("MULTIPLY", amount, hit.at("Attribute"), clamp=True) * (1.0 - falloff * (distance / extent))
    received = switched(hit, 0.0, switched(shield, intensity, 0.0))
    return stored(geometry, attribute, mixed(received, column(attribute), 1.0))
