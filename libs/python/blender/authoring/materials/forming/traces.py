"""Distances from a mesh to drawn curves, for a process to follow by hand."""

from typing import Annotated

import bpy
import msgspec

from rasm.nodes.expressions.conditions import switch
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math
from rasm.nodes.geometry.attributes import POSITION, store_named_attribute
from rasm.nodes.groups.functions import node_group

# --- [OPERATIONS] -----------------------------------------------------------------------


@node_group(bpy.types.GeometryNodeTree, members={"is_modifier": True})
def trace_distances(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    /,
    *,
    primary: Annotated[Input, bpy.types.NodeSocketGeometry] = None,
    secondary: Annotated[Input, bpy.types.NodeSocketGeometry] = None,
    tertiary: Annotated[Input, bpy.types.NodeSocketGeometry] = None,
    meters_per_unit: Input[float] = 1.0,
    sheet: Annotated[int | Expr, bpy.types.NodeSocketInt] = 0,
    trace_sheet: Annotated[int | Expr, bpy.types.NodeSocketInt] = 0,
    reach: Annotated[Input[float], msgspec.Meta(ge=0.0, description="Farthest distance measured", extra={"unit": "m"})] = 0.01,
    attribute: Annotated[str | Expr, bpy.types.NodeSocketString] = "trace_distance",
) -> Expr:
    """Stores the distance in meters from every point of a mesh to three sets of curves, as one vector attribute.

    Link the attribute to Traces of a Fractures process and the drawn curves open as cracks. Supply
    curves and mesh in the same frame, and give nearby folds different sheet IDs.

    Returns:
        The mesh with the attribute, Reach standing for a set without curves.
    """
    farthest = math("MAXIMUM", reach, 0.0)

    def distance(curves: Input, /) -> Expr:
        wire = Expr.of(bpy.types.GeometryNodeCurveToMesh, curves, socket="Mesh", socket_type=bpy.types.NodeSocketGeometry)
        nearest = Expr(
            kind=bpy.types.GeometryNodeProximity,
            inputs=(("Target", wire), ("Group ID", trace_sheet), ("Source Position", POSITION), ("Sample Group ID", sheet)),
            members={"target_element": "EDGES"},
            socket="Distance",
        )
        return switch(nearest.at("Is Valid", bpy.types.NodeSocketBool), farthest, math("MINIMUM", farthest, nearest * meters_per_unit))

    return store_named_attribute(geometry, attribute, combine_xyz(*map(distance, (primary, secondary, tertiary))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["trace_distances"]
