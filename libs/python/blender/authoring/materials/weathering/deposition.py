"""Deposit a directional field on an exposed surface."""

from typing import Annotated

import bpy
from rasm.nodes.expressions.conditions import switch
from rasm.nodes.expressions.matrices import combine_transform, invert_matrix, multiply_matrices, transform_direction, transform_point
from rasm.nodes.expressions.values import boolean_math, clamp, Expr, Input, mix, vector_math
from rasm.nodes.geometry.attributes import named_attribute, POSITION, store_named_attribute
from rasm.nodes.groups.functions import node_group

from rasm.nodes.geometry.queries import object_geometry, raycast, self_object_transform

# --- [OPERATIONS] -----------------------------------------------------------------------


def accumulated(geometry: Expr, attribute: Input, coverage: Expr, /) -> Expr:
    """Covers part of what an attribute leaves bare."""
    return store_named_attribute(geometry, attribute, mix(clamp(coverage), named_attribute(attribute), 1.0))


@node_group(bpy.types.GeometryNodeTree, members={"is_tool": True, "is_modifier": True, "is_type_mesh": True, "is_mode_object": True, "node_tool_idname": "geometry.deposit"})
def deposition(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    source: Annotated[Input, bpy.types.NodeSocketObject],
    reach: Annotated[Input, bpy.types.NodeSocketVectorTranslation],
    attribute: Annotated[Input, bpy.types.NodeSocketString],
    *,
    blocker: Annotated[Input, bpy.types.NodeSocketObject] = None,
    source_mask: Annotated[Input, bpy.types.NodeSocketString] = "",
    amount: Annotated[Input[float], bpy.types.NodeSocketFloatFactor] = 1.0,
    falloff: Annotated[Input[float], bpy.types.NodeSocketFloatFactor] = 0.0,
    incidence: Annotated[Input[float], bpy.types.NodeSocketFloatFactor] = 0.0,
) -> Expr:
    """Accumulate directional exposure with source masking, occlusion and optional receiving incidence."""
    receiver = self_object_transform()
    frame = combine_transform(translation=-transform_point((0.0, 0.0, 0.0), receiver))
    offset = vector_math("SCALE", reach, -1.0)
    position = transform_point(POSITION, multiply_matrices(frame, receiver))
    hit = raycast(object_geometry(source, frame), position, offset, named_attribute(source_mask, default=1.0))
    shield = raycast(object_geometry(blocker, frame), position, offset, Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt))
    visible = boolean_math("AND", hit, boolean_math("OR", boolean_math("NOT", shield), shield.at("Hit Distance") > hit.at("Hit Distance") * (1.0 - 1e-5)))
    normal = Expr.of(bpy.types.GeometryNodeInputNormal, socket="Normal", socket_type=bpy.types.NodeSocketVector)
    normal_frame = Expr.of(bpy.types.FunctionNodeTransposeMatrix, invert_matrix(receiver), socket_type=bpy.types.NodeSocketMatrix)
    facing = clamp(vector_math("DOT_PRODUCT", vector_math("NORMALIZE", transform_direction(normal, normal_frame)), vector_math("NORMALIZE", offset)))
    received = clamp(amount) * clamp(hit.at("Attribute")) * (1.0 - clamp(falloff) * hit.at("Hit Distance") / vector_math("LENGTH", offset))
    return accumulated(geometry, attribute, switch(visible, 0.0, received * mix(incidence, 1.0, facing)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["deposition"]
