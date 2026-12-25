"""Deposit a directional field on an exposed surface."""

from typing import Annotated

import bpy

from rasm.nodes.expressions.choices import switched
from rasm.nodes.expressions.terms import boolean_math, clamped, Expr, mixed, Scalar, Term, vector
from rasm.nodes.geometry.fields import column, column_or, POSITION, stored
from rasm.nodes.geometry.matrices import composed, inverted, transform, transformed
from rasm.nodes.geometry.queries import located, raycast, receiver_transform
from rasm.nodes.graphs.groups import grouped

# --- [OPERATIONS] -----------------------------------------------------------------------


def layered(geometry: Expr, attribute: Term, coverage: Expr, /) -> Expr:
    """Covers part of what an attribute leaves bare."""
    return stored(geometry, attribute, mixed(clamped(coverage), column(attribute), 1.0))


@grouped(kind=bpy.types.GeometryNodeTree, members={"is_tool": True, "is_modifier": True, "is_type_mesh": True, "is_mode_object": True, "node_tool_idname": "geometry.deposit"})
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
    incidence: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 0.0,
) -> Expr:
    """Accumulate directional exposure with source masking, occlusion and optional receiving incidence."""
    receiver = receiver_transform()
    frame = transform(translation=-transformed((0.0, 0.0, 0.0), receiver))
    offset = vector("SCALE", reach, -1.0)
    position = transformed(POSITION, composed(frame, receiver))
    hit = raycast(located(source, frame), position, offset, column_or(source_mask, 1.0))
    shield = raycast(located(blocker, frame), position, offset, Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt))
    visible = boolean_math("AND", hit, boolean_math("OR", boolean_math("NOT", shield), shield.at("Hit Distance") > hit.at("Hit Distance") * (1.0 - 1e-5)))
    normal = Expr.of(bpy.types.GeometryNodeInputNormal, socket="Normal", socket_type=bpy.types.NodeSocketVector)
    normal_frame = Expr.of(bpy.types.FunctionNodeTransposeMatrix, inverted(receiver), socket_type=bpy.types.NodeSocketMatrix)
    facing = clamped(vector("DOT_PRODUCT", vector("NORMALIZE", transformed(normal, normal_frame, kind=bpy.types.FunctionNodeTransformDirection)), vector("NORMALIZE", offset)))
    received = clamped(amount) * clamped(hit.at("Attribute")) * (1.0 - clamped(falloff) * hit.at("Hit Distance") / vector("LENGTH", offset))
    return layered(geometry, attribute, switched(visible, 0.0, received * mixed(incidence, 1.0, facing)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["deposition", "layered"]
