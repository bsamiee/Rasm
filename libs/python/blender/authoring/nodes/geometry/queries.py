"""Objects, rays, nearest points and statistics read from another geometry."""

from typing import Literal, TYPE_CHECKING

import bpy

from rasm.nodes.expressions.terms import Expr, Term, vector
from rasm.nodes.geometry.fields import STORED_ATTRIBUTES
from rasm.nodes.geometry.matrices import composed

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [OBJECTS]


def object_info(source: Term, /, *, instance: bool = False) -> Expr:
    """Reads an object's geometry, optionally as an instance, with its placement at output `Transform`."""
    return Expr.of(bpy.types.GeometryNodeObjectInfo, source, instance, socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def receiver_transform() -> Expr:
    """Reads the world transform of the object receiving the modifier."""
    return object_info(Expr.of(bpy.types.GeometryNodeSelfObject, socket_type=bpy.types.NodeSocketObject)).at("Transform", bpy.types.NodeSocketMatrix)


def placed(geometry: Term, frame: Term, /) -> Expr:
    """Transforms geometry by a matrix."""
    return Expr(kind=bpy.types.GeometryNodeTransform, inputs=(("Geometry", geometry), ("Mode", "Matrix"), ("Transform", frame)), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def located(source: Term, frame: Expr, /) -> Expr:
    """Realizes an object's geometry in the coordinates a world-space frame leads to."""
    info = object_info(source)
    realized = Expr.of(bpy.types.GeometryNodeRealizeInstances, info, socket_type=bpy.types.NodeSocketGeometry)
    return placed(realized, composed(frame, info.at("Transform", bpy.types.NodeSocketMatrix)))


# --- [SAMPLES]


def raycast(target: Term, origin: Term, offset: Expr, value: Expr, /) -> Expr:
    """Reports a hit along a finite ray, with the field at output `Attribute` and the hit's own outputs beside."""
    return Expr(
        kind=bpy.types.GeometryNodeRaycast,
        inputs=(
            ("Target Geometry", target),
            ("Attribute", value),
            ("Source Position", origin),
            ("Ray Direction", offset),
            ("Ray Length", vector("LENGTH", offset)),
            ("Interpolation", "Nearest" if value.socket_type is bpy.types.NodeSocketInt else "Interpolated"),
        ),
        members={"data_type": STORED_ATTRIBUTES[value.socket_type][0]},
        socket="Is Hit",
        socket_type=bpy.types.NodeSocketBool,
    )


def closest(target: Term, position: Term, /, *, group: Term = 0, sample_group: Term = 0, element: Literal["FACES", "EDGES", "POINTS"] = "FACES") -> Expr:
    """Finds the nearest point on the elements of one group, with outputs `Distance` and `Is Valid` beside."""
    return Expr(
        kind=bpy.types.GeometryNodeProximity,
        inputs=(("Target", target), ("Source Position", position), ("Group ID", group), ("Sample Group ID", sample_group)),
        members={"target_element": element},
        socket="Position",
        socket_type=bpy.types.NodeSocketVector,
    )


def surface_value(mesh: Term, position: Term, field: Expr, /) -> Expr:
    """Samples a field at the closest point of a surface."""
    return Expr(
        kind=bpy.types.GeometryNodeSampleNearestSurface,
        inputs=(("Mesh", mesh), ("Value", field), ("Sample Position", position)),
        members={"data_type": STORED_ATTRIBUTES[field.socket_type][0]},
        socket_type=field.socket_type,
    )


def sampled_index(geometry: Term, field: Expr, index: Term, /, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    """Samples a field on an element of another geometry."""
    return Expr.of(bpy.types.GeometryNodeSampleIndex, geometry, field, index, members={"data_type": STORED_ATTRIBUTES[field.socket_type][0], "domain": domain}, socket_type=field.socket_type)


def nearest_value(geometry: Term, field: Expr, position: Term, /, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    """Samples a field on the element whose center lies nearest to a position."""
    nearest = Expr.of(bpy.types.GeometryNodeSampleNearest, geometry, position, members={"domain": domain}, socket_type=bpy.types.NodeSocketInt)
    return sampled_index(geometry, field, nearest, domain=domain)


def statistic(
    geometry: Term,
    field: Term,
    output: Literal["Mean", "Median", "Sum", "Min", "Max", "Range", "Standard Deviation", "Variance"] = "Sum",
    /,
    *,
    selection: Term = True,
    domain: "rna_enums.AttributeDomainItems" = "POINT",
) -> Expr:
    """Computes one statistic of a scalar field over a geometry domain."""
    return Expr(
        kind=bpy.types.GeometryNodeAttributeStatistic, inputs=(("Geometry", geometry), ("Selection", selection), ("Attribute", field)), members={"data_type": "FLOAT", "domain": domain}, socket=output
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["closest", "located", "nearest_value", "object_info", "placed", "raycast", "receiver_transform", "sampled_index", "statistic", "surface_value"]
